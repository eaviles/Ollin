@testable import Ollin
import Testing
import CoreGraphics
import Foundation
import simd
import COllinShaders

/// A dash, a width or opacity profile, and a brush on a line drawn through the
/// 3D camera (`drawLine`/`drawPolyline` over `Vector3`).
///
/// What a sketch is being promised: seen through any camera, a dashed line is
/// the 2D dash laid on the projection of its points, and each end of a dash
/// stands at the point of the line in space it cuts, so a solid hides exactly
/// the dashes behind it; a dash given in world units keeps its place on the
/// line whatever the camera does; a profile reads its place along the line in
/// space; a brush lays its stamps along the line, each at the depth of its own
/// point of it, the nearer over the farther; and a line with none of these on
/// records what it always did.
@Suite
@MainActor
struct Lines3DStrokeTests {

    private let canvas = SIMD2<Float>(400, 300)
    private let tilted = Camera3D.perspective(eye: Vector3(1.5, 2, 6), target: .zero)
    private let path = [Vector3(-2, 0, 0), Vector3(-0.5, 1.2, -1), Vector3(0.6, -0.4, 0.8),
                        Vector3(1.8, 0.9, -0.3), Vector3(2.2, -1, 1.5)]

    private func drawer(_ camera: Camera3D) -> Drawer {
        let d = Drawer()
        d.beginFrame()
        d.camera(camera)
        return d
    }

    /// Where the camera puts a world point on the canvas, and its clip w.
    private func projected(_ p: SIMD3<Double>, _ camera: Camera3D) -> (screen: SIMD2<Double>, w: Double) {
        let vp = camera.viewProjectionMatrix(aspect: Double(canvas.x / canvas.y))
        let c = vp * SIMD4<Float>(Float(p.x), Float(p.y), Float(p.z), 1)
        return (SIMD2((Double(c.x / c.w) + 1) / 2 * Double(canvas.x),
                      (1 - Double(c.y / c.w)) / 2 * Double(canvas.y)), Double(c.w))
    }

    /// The canvas position of a recorded vertex: its world point through the
    /// camera, plus its offset.
    private func canvasPosition(_ v: OllinLineVertex, _ camera: Camera3D) -> SIMD2<Double> {
        let p = projected(SIMD3(Double(v.position.x), Double(v.position.y), Double(v.position.z)), camera)
        return SIMD2(p.screen.x + Double(v.offset.x), p.screen.y + Double(v.offset.y))
    }

    private func world(_ v: OllinLineVertex) -> SIMD3<Double> {
        SIMD3(Double(v.position.x), Double(v.position.y), Double(v.position.z))
    }

    /// The distinct world points the recorded vertices were laid out around, in
    /// the order they first appear.
    private func anchors(_ d: Drawer) -> [SIMD3<Double>] {
        var seen: [SIMD3<Double>] = []
        for v in d.lineCoreVertices + d.lineFringeVertices {
            let p = world(v)
            if !seen.contains(where: { simd_distance($0, p) < 1e-5 }) { seen.append(p) }
        }
        return seen
    }

    // MARK: A dash

    /// The dash on a 3D line, through any camera, is the 2D dash on the points
    /// the camera puts the line at: every vertex of every dash, cap, and join.
    @Test(arguments: [StrokeCap.butt, .square, .round], [false, true])
    func aDashedLineIsTheTwoDimensionalDashOnItsProjection(cap: StrokeCap, closed: Bool) throws {
        for camera in [tilted, .orthographic(eye: Vector3(0, 0, 10), target: .zero, height: 4)] {
            let flat = drawer(camera)
            let onCanvas = path.map { flat.project($0, viewport: Vector2(Double(canvas.x), Double(canvas.y)))! }
            // Slide the pattern so the path both starts and ends inside a dash:
            // on the loop that dash crosses the seam and has to come back as one.
            let around = Contour(onCanvas, closed: true).length.truncatingRemainder(dividingBy: 27)
            let dash = StrokeDash([18, 9], phase: -(around < 16 ? 1 : 29 - around))
            if closed {
                let pieces = try #require(dash.cut(onCanvas, closed: true))
                #expect(pieces.contains { piece in zip(piece.fractions, piece.fractions.dropFirst()).contains { $0 > $1 } },
                        "a dash crosses the seam")
            }

            let d = drawer(camera)
            d.strokeWidth = 5
            d.strokeCapStyle = cap
            d.strokeJoinStyle = .round
            d.strokeDash(dash)
            d.drawPolyline3D(path, closed: closed, canvas: canvas)

            flat.strokeWidth = 5
            flat.strokeCapStyle = cap
            flat.strokeJoinStyle = .round
            flat.strokeDash(dash)
            flat.drawPolyline(onCanvas, closed: closed)

            var core: [OllinVertex] = [], fringe: [OllinVertex] = []
            for t in stride(from: 0, to: flat.vertices.count, by: 3) {
                let tri = Array(flat.vertices[t ..< t + 3])
                if tri.allSatisfy({ $0.aa.x >= 1 }) { core += tri } else { fringe += tri }
            }
            #expect(core.count > 100)
            #expect(core.count == d.lineCoreVertices.count, "\(cap) closed \(closed) core")
            #expect(fringe.count == d.lineFringeVertices.count, "\(cap) closed \(closed) fringe")
            var worst = 0.0
            for (a, b) in Array(zip(core, d.lineCoreVertices)) + Array(zip(fringe, d.lineFringeVertices)) {
                let p = canvasPosition(b, camera)
                worst = max(worst, abs(p.x - Double(a.position.x)), abs(p.y - Double(a.position.y)))
                #expect(abs(a.aa.x - b.coverage) < 1e-4)
            }
            #expect(worst < 0.02, "\(cap) closed \(closed): a vertex lands \(worst) points from the 2D dash's")
        }
    }

    /// One segment running away from the camera. Each end of a dash is laid out
    /// around a point of the segment in space, and that point is the one the
    /// camera puts at the dash's end on the canvas: a fraction of the way across
    /// the projection is another fraction of the way along the segment, by the
    /// two ends' clip w.
    @Test func aDashEndStandsAtThePointOfTheLineItCuts() throws {
        let camera = Camera3D.perspective(eye: Vector3(0, 1, 3), target: Vector3(0, 0, -10))
        let a = SIMD3<Double>(-1, 0, 2), b = SIMD3<Double>(1.5, 0.5, -30)
        let d = drawer(camera)
        d.strokeWidth = 4
        d.strokeDash(StrokeDash([20, 10]))
        d.drawPolyline3D([Vector3(a.x, a.y, a.z), Vector3(b.x, b.y, b.z)], closed: false, canvas: canvas)

        let pa = projected(a, camera), pb = projected(b, camera)
        let length = simd_distance(pa.screen, pb.screen)
        let found = anchors(d)
        #expect(found.count >= 6, "the segment is \(length) points long on the canvas")
        var checkedPerspective = false
        for p in found {
            // On the segment in space.
            let t = simd_dot(p - a, b - a) / simd_length_squared(b - a)
            #expect(simd_distance(a + (b - a) * t, p) < 1e-4)
            // At a boundary of the pattern on the canvas (or the segment's end).
            let s = simd_distance(projected(p, camera).screen, pa.screen)
            let inPeriod = s.truncatingRemainder(dividingBy: 30)
            let atBoundary = min(inPeriod, abs(inPeriod - 20), abs(inPeriod - 30)) < 0.02
            #expect(atBoundary || abs(s - length) < 0.02, "an end sits \(s) points along the projection")
            // And the fraction along the segment in space is the one the two
            // ends' clip w gives, not the fraction across the projection.
            let u = s / length
            let expected = u * pa.w / (u * pa.w + (1 - u) * pb.w)
            #expect(abs(t - expected) < 1e-3)
            if u > 0.2 && u < 0.8 {
                #expect(abs(t - u) > 0.05, "the camera's foreshortening is in the test")
                checkedPerspective = true
            }
        }
        #expect(checkedPerspective)
    }

    /// A dash given in world units is cut along the line in space: its ends are
    /// the same points of the line under any camera, the lengths are world
    /// lengths the model matrix scales, and a dash given in canvas points moves
    /// along the line when the camera does.
    @Test func aDashMeasuredInSpaceHoldsItsPlaceWhateverTheCameraDoes() throws {
        let a = SIMD3<Double>(-2, 0, 0), b = SIMD3<Double>(2, 1, -3)
        let line = [Vector3(a.x, a.y, a.z), Vector3(b.x, b.y, b.z)]
        let other = Camera3D.perspective(eye: Vector3(-3, 1, 5), target: Vector3(0, 0.5, -1))
        func ends(_ camera: Camera3D, units: StrokeUnits, scale: Double = 1) -> [Double] {
            let d = drawer(camera)
            d.strokeWidth = 3
            if scale != 1 { d.scale(scale, scale, scale) }
            d.strokeDash(StrokeDash(units == .world ? [0.5, 0.25] : [40, 20]), in: units)
            d.drawPolyline3D(line, closed: false, canvas: canvas)
            return anchors(d).map { simd_distance($0, a * scale) }.sorted()
        }
        let here = ends(tilted, units: .world), there = ends(other, units: .world)
        #expect(here.count == there.count && here.count >= 12)
        for (x, y) in zip(here, there) { #expect(abs(x - y) < 1e-4) }
        let length = simd_distance(a, b)
        for s in here {
            let inPeriod = s.truncatingRemainder(dividingBy: 0.75)
            #expect(min(inPeriod, abs(inPeriod - 0.5), abs(inPeriod - 0.75)) < 1e-4 || abs(s - length) < 1e-4)
        }
        // Under a model scale of two the line is twice as long and so are its dashes.
        let scaled = ends(tilted, units: .world, scale: 2)
        #expect(scaled.count == here.count)
        for (x, y) in zip(here, scaled) { #expect(abs(2 * x - y) < 1e-3) }
        // The same line dashed in canvas points is cut elsewhere under the second camera.
        let onScreen = ends(tilted, units: .screen), onScreenThere = ends(other, units: .screen)
        let moved = zip(onScreen, onScreenThere).contains { abs($0 - $1) > 0.05 }
        #expect(moved || onScreen.count != onScreenThere.count)
    }

    /// The pattern of a dash in world units starts at the line's first point,
    /// even when that point is behind the camera and the near plane cuts the
    /// line: the dashes that are seen are where they would be on the whole line.
    @Test func aDashInSpaceStartsAtTheLinesFirstPointEvenBehindTheCamera() throws {
        let camera = Camera3D.perspective(eye: Vector3(0, 0, 0), target: Vector3(0, 0, -1), near: 0.1)
        let d = drawer(camera)
        d.strokeWidth = 3
        d.strokeDash(StrokeDash([1, 1]), in: .world)
        d.drawPolyline3D([Vector3(0.2, -0.3, 3), Vector3(0.2, -0.3, -12)], closed: false, canvas: canvas)
        let depths = anchors(d).map(\.z).sorted()
        // From z = 3: dashes cover 3...2, 1...0, -1...-2, and so on to -11...-12.
        // The near plane, at -0.1, falls in a gap, so the first dash seen starts at -1.
        #expect(depths.count == 12, "\(depths)")
        for (k, z) in depths.reversed().enumerated() { #expect(abs(z - Double(-1 - k)) < 1e-4, "\(depths)") }
    }

    /// The dash's unit is set with the pattern, saved by `withState`, and gone
    /// with the pattern.
    @Test func theDashUnitIsSetWithThePattern() throws {
        let d = drawer(tilted)
        #expect(d.strokeDashUnitsMode == .screen)
        d.strokeDash(StrokeDash([0.2, 0.1]), in: .world)
        #expect(d.strokeDashUnitsMode == .world)
        d.pushState()
        d.strokeDash(StrokeDash([12, 8]))
        #expect(d.strokeDashUnitsMode == .screen, "a pattern set without a unit is in canvas points")
        d.popState()
        #expect(d.strokeDashUnitsMode == .world && d.strokeDashPattern == StrokeDash([0.2, 0.1]))
        d.noStrokeDash()
        #expect(d.strokeDashUnitsMode == .screen && d.strokeDashPattern == nil)
    }

    // MARK: A profile

    /// The widest a recorded vertex sits from each interior point of the path,
    /// less the rim the expander carries past the edge: the half-width there.
    private func halfWidths(_ d: Drawer, from a: SIMD3<Double>, to b: SIMD3<Double>) -> [(t: Double, half: Double)] {
        var reach: [(p: SIMD3<Double>, most: Double)] = []
        for v in d.lineCoreVertices + d.lineFringeVertices {
            let p = world(v)
            let r = Double(simd_length(v.offset))
            if let i = reach.firstIndex(where: { simd_distance($0.p, p) < 1e-5 }) {
                reach[i].most = max(reach[i].most, r)
            } else {
                reach.append((p, r))
            }
        }
        return reach.map { (simd_dot($0.p - a, b - a) / simd_length_squared(b - a), $0.most - 1.5) }
            .filter { $0.0 > 0.02 && $0.0 < 0.98 }
    }

    /// A profile that widens evenly from nothing reads its place along the line
    /// in space, so half way along the segment in space the line is half its
    /// weight, wherever the camera puts that point on the canvas.
    @Test func aProfileReadsItsPlaceAlongTheLineInSpace() throws {
        let camera = Camera3D.perspective(eye: Vector3(0, 1, 3), target: Vector3(0, 0, -10))
        let a = SIMD3<Double>(-1, 0, 2), b = SIMD3<Double>(1.5, 0.5, -30)
        let line = [Vector3(a.x, a.y, a.z), Vector3(b.x, b.y, b.z)]
        let d = drawer(camera)
        d.strokeWidth = 40
        d.strokeProfile(StrokeProfile { $0 })
        d.drawPolyline3D(line, closed: false, canvas: canvas)
        let widths = halfWidths(d, from: a, to: b)
        #expect(widths.count > 10, "the segment is sampled along its length")
        let pa = projected(a, camera), pb = projected(b, camera)
        var sawPerspective = false
        for (t, half) in widths where half > 1 {
            #expect(abs(half - 20 * t) < 0.05, "at \(t) along the segment the half-width is \(half)")
            let p = a + (b - a) * t
            let u = simd_distance(projected(p, camera).screen, pa.screen) / simd_distance(pb.screen, pa.screen)
            if abs(u - t) > 0.1 { sawPerspective = true }
        }
        #expect(sawPerspective)

        // In world units the profile shapes the width the camera gives the weight there.
        let w = drawer(camera)
        w.strokeWeight(0.4, in: .world)
        w.strokeProfile(StrokeProfile { $0 })
        w.drawPolyline3D(line, closed: false, canvas: canvas)
        let pointsPerUnit = Double(camera.projectionMatrix(aspect: Double(canvas.x / canvas.y)).columns.1.y)
            * Double(canvas.y) / 2
        for (t, half) in halfWidths(w, from: a, to: b) where half > 1 {
            let clipW = projected(a + (b - a) * t, camera).w
            #expect(abs(half - 0.2 * pointsPerUnit / clipW * t) < 0.05)
        }
    }

    /// An opacity profile fades the color where each point sits on the line in space.
    @Test func anOpacityProfileFadesAlongTheLineInSpace() throws {
        let camera = Camera3D.perspective(eye: Vector3(0, 1, 3), target: Vector3(0, 0, -10))
        let a = SIMD3<Double>(-1, 0, 2), b = SIMD3<Double>(1.5, 0.5, -30)
        let d = drawer(camera)
        d.strokeWidth = 6
        d.strokePaint = .color(Color(red: 1, green: 0, blue: 0, alpha: 0.8))
        d.strokeOpacityShape = StrokeProfile { 1 - $0 }
        d.drawPolyline3D([Vector3(a.x, a.y, a.z), Vector3(b.x, b.y, b.z)], closed: false, canvas: canvas)
        #expect(d.lineFringeVertices.count > 100)
        for v in d.lineCoreVertices + d.lineFringeVertices {
            let t = simd_dot(world(v) - a, b - a) / simd_length_squared(b - a)
            #expect(abs(Double(v.color.w) - 0.8 * (1 - t)) < 1e-3)
        }
    }

    /// A pattern with no gap and a profile that changes nothing leave the line
    /// as it is recorded with neither.
    @Test func aSolidPatternAndAUniformProfileChangeNothing() throws {
        func record(_ shape: (Drawer) -> Void) -> [OllinLineVertex] {
            let d = drawer(tilted)
            d.strokeWidth = 5
            shape(d)
            d.drawPolyline3D(path, closed: true, canvas: canvas)
            return d.lineCoreVertices + d.lineFringeVertices
        }
        let plain = record { _ in }
        let shaped = record {
            $0.strokeDash(StrokeDash([10, 0]), in: .world)
            $0.strokeProfile(.uniform)
        }
        #expect(plain.count == shaped.count)
        let same = zip(plain, shaped).allSatisfy {
            $0.position == $1.position && $0.offset == $1.offset && $0.coverage == $1.coverage
                && $0.far == $1.far && $0.color == $1.color
        }
        #expect(same)
    }

    // MARK: A brush

    /// The stamps recorded, each as the point of the line it stands at, the
    /// middle of the box its vertices cover on the canvas, and the farthest any
    /// of them sits from that middle, in the order recorded.
    private func stamps(_ d: Drawer, _ camera: Camera3D) -> [(anchor: SIMD3<Double>, center: SIMD2<Double>, half: Double)] {
        var out: [(anchor: SIMD3<Double>, at: [SIMD2<Double>])] = []
        for v in d.lineCoreVertices + d.lineFringeVertices {
            let p = world(v), at = canvasPosition(v, camera)
            if let i = out.firstIndex(where: { simd_distance($0.anchor, p) < 1e-6 }) {
                out[i].at.append(at)
            } else {
                out.append((p, [at]))
            }
        }
        return out.map { stamp in
            let lo = stamp.at.reduce(stamp.at[0]) { simd_min($0, $1) }
            let hi = stamp.at.reduce(stamp.at[0]) { simd_max($0, $1) }
            let center = (lo + hi) / 2
            return (stamp.anchor, center, stamp.at.map { simd_distance($0, center) }.max() ?? 0)
        }
    }

    /// Under a weight in canvas points the stamps are the 2D brush's on the
    /// projection of the line, and each is laid out around the point of the
    /// line the camera puts under it.
    @Test func aBrushLaysTheTwoDimensionalStampsOnTheProjection() throws {
        let brush = Brush(.circle, spacing: 1.5)
        let d = drawer(tilted)
        d.strokeWidth = 12
        d.strokeBrush(brush)
        d.drawPolyline3D(path, closed: false, canvas: canvas)
        #expect(d.batches.count == 1 && d.batches[0].kind == .lines3D, "the stamps are one draw")
        #expect((d.lineCoreVertices + d.lineFringeVertices).allSatisfy { $0.position.w == 2 })

        let flat = path.map { d.project($0, viewport: Vector2(Double(canvas.x), Double(canvas.y)))! }
        let expected = Brush.stamps(along: flat, closed: false, brush: brush, width: { _ in 12 }, opacity: { _ in 1 })
        let found = stamps(d, tilted)
        #expect(expected.count > 20 && found.count == expected.count)
        for stamp in expected {
            let c = SIMD2(stamp.center.x, stamp.center.y)
            let match = found.first { simd_distance($0.center, c) < 0.02 }
            #expect(match != nil, "no stamp at \(stamp.center)")
            guard let match else { continue }
            // A disc six points in radius, and the rim a point and a half past it.
            #expect(abs(match.half - 7.5) < 0.02, "the rim stands \(match.half) points out")
            // Its point of the line is the one under its center.
            #expect(simd_distance(projected(match.anchor, tilted).screen, c) < 0.02)
        }
    }

    /// Under a weight in world units the stamps are laid along the line in
    /// space, each a fraction of its size from the last: the same points of the
    /// line under any camera, each drawn at the size the camera gives it there.
    @Test func underAWorldWeightTheStampsKeepTheirPlacesOnTheLine() throws {
        let a = SIMD3<Double>(-2, 0, 0), b = SIMD3<Double>(2, 1, -3)
        let line = [Vector3(a.x, a.y, a.z), Vector3(b.x, b.y, b.z)]
        let other = Camera3D.perspective(eye: Vector3(-3, 1, 5), target: Vector3(0, 0.5, -1))
        func laid(_ camera: Camera3D) -> [(anchor: SIMD3<Double>, center: SIMD2<Double>, half: Double)] {
            let d = drawer(camera)
            d.strokeWeight(0.2, in: .world)
            d.strokeBrush(Brush(.circle, spacing: 1.5))
            d.drawPolyline3D(line, closed: false, canvas: canvas)
            return stamps(d, camera)
        }
        let here = laid(tilted), there = laid(other)
        let length = simd_distance(a, b)
        #expect(here.count == Int(length / 0.3) + 1 && here.count == there.count)
        let along = here.map { simd_distance($0.anchor, a) }.sorted()
        for (k, s) in along.enumerated() { #expect(abs(s - 0.3 * Double(k)) < 1e-4) }
        for (x, y) in zip(along, there.map { simd_distance($0.anchor, a) }.sorted()) { #expect(abs(x - y) < 1e-4) }
        let pointsPerUnit = Double(tilted.projectionMatrix(aspect: Double(canvas.x / canvas.y)).columns.1.y)
            * Double(canvas.y) / 2
        for stamp in here {
            let radius = 0.1 * pointsPerUnit / projected(stamp.anchor, tilted).w
            #expect(abs(stamp.half - (max(radius, 0.5) + 1.5)) < 0.03)
        }
    }

    /// The stamps are recorded the farthest first, whichever way the path runs,
    /// so where the line passes in front of itself the nearer stamps are drawn
    /// over the farther.
    @Test func theStampsAreLaidFarToNear() throws {
        for points in [path, Array(path.reversed())] {
            let d = drawer(tilted)
            d.strokeWidth = 10
            d.strokeBrush(Brush(.square, spacing: 0.8))
            d.drawPolyline3D(points, closed: false, canvas: canvas)
            let depths = stamps(d, tilted).map { projected($0.anchor, tilted).w }
            #expect(depths.count > 30)
            // The core and the fringe are two lists, each in the order laid.
            let core = d.lineCoreVertices.map { projected(world($0), tilted).w }
            #expect(zip(core, core.dropFirst()).allSatisfy { $0 >= $1 - 1e-4 })
            let fringe = d.lineFringeVertices.map { projected(world($0), tilted).w }
            #expect(zip(fringe, fringe.dropFirst()).allSatisfy { $0 >= $1 - 1e-4 })
        }
    }

    /// A shape for a tip is its fill, placed at each stamp's size and angle
    /// around the stamp's point of the line.
    @Test func aShapeForATipIsItsFillAtEachStamp() throws {
        let triangle = Shape(contours: [Contour([Vector2(0, -10), Vector2(10, 10), Vector2(-10, 10)], closed: true)])
        let d = drawer(.orthographic(eye: Vector3(0, 0, 10), target: .zero, height: 3))
        d.strokeWidth = 30
        d.strokeBrush(Brush(.shape(triangle), spacing: 2, angle: .fixed(0)))
        d.drawPolyline3D([Vector3(-1, 0, 0), Vector3(1, 0, 0)], closed: false, canvas: canvas)
        // 200 points long at 100 points a unit, a stamp every 60: four of them,
        // one triangle each, all core.
        #expect(d.lineCoreVertices.count == 12 && d.lineFringeVertices.isEmpty)
        let first = d.lineCoreVertices[0 ..< 3].map { SIMD2<Double>(Double($0.offset.x), Double($0.offset.y)) }
        let ys = first.map(\.y).sorted(), xs = first.map(\.x).sorted()
        #expect(abs(ys[0] + 15) < 1e-3 && abs(ys[2] - 15) < 1e-3, "the tip's longest side is the weight")
        #expect(abs(xs[0] + 15) < 1e-3 && abs(xs[2] - 15) < 1e-3)
    }

    // MARK: Notes and the vector export

    @Test func theLineSaysWhatItDoesNotCarry() throws {
        let d = drawer(tilted)
        d.strokeDash(StrokeDash([12, 8]))
        d.strokeProfile(StrokeProfile { 1 - $0 })
        d.drawPolyline3D(path, closed: false, canvas: canvas)
        d.strokeBrush(.round)
        d.drawPolyline3D(path, closed: false, canvas: canvas)
        #expect(d.drawerNotes.isEmpty, "\(d.drawerNotes)")

        let m = drawer(tilted)
        m.strokeMedium(.ink)
        m.drawPolyline3D(path, closed: false, canvas: canvas)
        #expect(m.drawerNotes.contains { $0.contains("strokeMedium") })
        #expect(m.lineVertexCount > 0, "the line still draws")
    }

    @Test func aVectorExportCarriesTheDashesTheProfileAndTheStamps() throws {
        // Four units tall on 256 points, 64 points a unit: the line runs from
        // (32, 128) to (224, 128), and [48, 24] leaves 32...80, 104...152, 176...224.
        let dashed = VectorStrokeProbe()
        dashed.shape = { $0.strokeDash([48, 24]) }
        let svg = try OllinApp.svg(of: dashed)
        let lines = svg.split(separator: "\n").filter { $0.contains(",128") }
        #expect(lines.count == 3, "\(svg)")
        for (from, to) in [(32, 80), (104, 152), (176, 224)] {
            #expect(lines.contains { $0.contains("\(from),128") && $0.contains("\(to),128") }, "\(svg)")
        }

        // In world units a dash three quarters of a unit long is 48 points here.
        let inSpace = VectorStrokeProbe()
        inSpace.shape = { $0.strokeDash([0.75, 0.375], in: .world) }
        let spaced = try OllinApp.svg(of: inSpace).split(separator: "\n").filter { $0.contains(",128") }
        #expect(spaced.count == 3 && spaced.contains { $0.contains("104,128") && $0.contains("152,128") })

        // A profiled line goes in as the outline it covers, filled.
        let profiled = VectorStrokeProbe()
        profiled.shape = { $0.strokeProfile { 1 - $0 } }
        let outline = try OllinApp.svg(of: profiled)
        #expect(outline.contains("<path") && !outline.contains("<polyline"), "\(outline)")

        // A brushed line goes in as its stamps: 192 points at one every 24.
        let brushed = VectorStrokeProbe()
        brushed.shape = { $0.strokeBrush(Brush(.circle, spacing: 2)) }
        let circles = try OllinApp.svg(of: brushed).components(separatedBy: "<circle").count - 1
        #expect(circles == 9)
    }

    // MARK: In pixels

    private struct Frame {
        let width: Int, height: Int, data: [UInt8]
        func rgb(_ x: Int, _ y: Int) -> SIMD3<Int> {
            let i = (y * width + x) * 4
            return SIMD3(Int(data[i]), Int(data[i + 1]), Int(data[i + 2]))
        }
        func isRed(_ x: Int, _ y: Int) -> Bool { let c = rgb(x, y); return c.x > 150 && c.y < 70 && c.z < 70 }
        func isBlue(_ x: Int, _ y: Int) -> Bool { let c = rgb(x, y); return c.z > 150 && c.x < 70 && c.y < 70 }
    }

    private func frame(_ sketch: Sketch) throws -> Frame {
        let image = try OllinApp.image(of: sketch, frame: 1)
        let w = image.width, h = image.height
        var data = [UInt8](repeating: 0, count: w * h * 4)
        let ctx = CGContext(data: &data, width: w, height: h, bitsPerComponent: 8,
                            bytesPerRow: w * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        return Frame(width: w, height: h, data: data)
    }

    /// Seen head-on, a dashed line in space is the 2D dash through the same
    /// canvas points in every pixel.
    @Test(.enabled(if: Snapshot.hasMetal), arguments: [StrokeCap.butt, .round])
    func aDashedLineSeenHeadOnIsTheTwoDimensionalDashInPixels(cap: StrokeCap) throws {
        let probe = HeadOnDashProbe()
        probe.cap = cap
        let inSpace = try frame(probe)
        probe.flat = true
        let flat = try frame(probe)
        var worst = 0, differing = 0, inked = 0
        for i in stride(from: 0, to: flat.data.count, by: 4) {
            let delta = abs(Int(flat.data[i]) - Int(inSpace.data[i]))
            worst = max(worst, delta)
            if delta > 0 { differing += 1 }
            if flat.data[i] > 128 { inked += 1 }
        }
        #expect(inked > 1500, "the dashes are drawn")
        #expect(worst <= 1, "\(differing) pixels differ from the 2D dash, the worst by \(worst) levels")
    }

    /// A dashed line runs away from the camera through a wall. The dash that
    /// meets the wall is cut by it where the line itself passes through: red up
    /// to that point of the canvas and wall past it, which holds only if the
    /// dash's ends carry the depths of the points of the line they stand at.
    @Test(.enabled(if: Snapshot.hasMetal))
    func aWallCutsADashWhereTheLinePassesThroughIt() throws {
        let probe = WallAndDashProbe()
        let f = try frame(probe)
        let (crossing, direction) = probe.crossingOnCanvas
        func at(_ along: Double) -> (Int, Int) {
            (Int((crossing.x + direction.x * along).rounded()), Int((crossing.y + direction.y * along).rounded()))
        }
        for along in [-12.0, -8, -4] {
            let (x, y) = at(along)
            #expect(f.isRed(x, y), "\(along) points before the wall the dash is \(f.rgb(x, y))")
        }
        for along in [4.0, 8, 12] {
            let (x, y) = at(along)
            #expect(!f.isRed(x, y), "\(along) points past the wall the dash shows through: \(f.rgb(x, y))")
        }
        // With the wall gone the same dash runs on through those pixels.
        probe.hasWall = false
        let open = try frame(probe)
        for along in [4.0, 8, 12] {
            let (x, y) = at(along)
            #expect(open.isRed(x, y))
        }
    }

    /// Stamps behind a box are hidden exactly where it covers them.
    @Test(.enabled(if: Snapshot.hasMetal))
    func aBoxHidesTheStampsBehindIt() throws {
        let probe = BoxAndStampsProbe()
        let f = try frame(probe)
        let red = (0 ..< f.width).filter { f.isRed($0, 128) }
        #expect(red.contains { $0 < 90 } && red.contains { $0 > 166 })
        #expect(!red.contains { (97 ..< 159).contains($0) }, "a stamp shows through the box")
        probe.lineZ = 1
        let front = try frame(probe)
        #expect((100 ..< 156).filter { front.isRed($0, 128) }.count > 40, "in front of the box the stamps show")
    }

    /// A red stretch of a brushed line passes in front of a blue stretch. The
    /// red stamps are on top where they cross, whichever stretch the path
    /// reaches first.
    @Test(.enabled(if: Snapshot.hasMetal), arguments: [false, true])
    func whereABrushedLinePassesInFrontOfItselfTheNearerStampsAreOnTop(reversed: Bool) throws {
        let probe = CrossingStampsProbe()
        probe.reversed = reversed
        let f = try frame(probe)
        #expect(f.isRed(128, 128), "at the crossing: \(f.rgb(128, 128))")
        #expect(f.isRed(100, 128) && f.isRed(156, 128))
        #expect(f.isBlue(128, 90) && f.isBlue(128, 166))
    }

    /// The same crossing in translucent ink. The far stretch shows through the
    /// near one only if its stamps were laid first: laid after, they fail the
    /// depth test behind the near stamps and leave nothing under them.
    @Test(.enabled(if: Snapshot.hasMetal), arguments: [false, true])
    func translucentStampsShowTheFartherOnesThroughTheNearer(reversed: Bool) throws {
        let probe = CrossingStampsProbe()
        probe.reversed = reversed
        probe.alpha = 0.5
        let f = try frame(probe)
        let crossing = f.rgb(128, 128), nearOnly = f.rgb(100, 128)
        #expect(nearOnly.x > 100 && nearOnly.z < 30, "away from the crossing the near stretch is red alone: \(nearOnly)")
        #expect(crossing.x > 100 && crossing.z > 60, "at the crossing the far stretch shows through: \(crossing)")
    }

    /// Seen head-on, translucent stamps at one depth build up where they
    /// overlap, as the 2D brush's do on the same points: inside the mark the two
    /// pictures are one, and they part only on the stamps' edges, where a stamp
    /// here is the round cap's polygon (within a tenth of a point of its circle)
    /// and the 2D brush's is the disc itself.
    @Test(.enabled(if: Snapshot.hasMetal))
    func stampsAtOneDepthBuildUpAsTheTwoDimensionalBrushDoes() throws {
        let probe = HeadOnStampsProbe()
        let inSpace = try frame(probe)
        probe.flat = true
        let flat = try frame(probe)
        // Stamps ten points in radius every eight points from (32, 128). A pixel
        // more than a point and a half from every stamp's circle is clear of
        // every edge: whole stamps lie over it, or none.
        let centers = (0 ... 24).map { SIMD2<Double>(32 + 8 * Double($0), 128) }
        var clear = 0, checked = 0
        for y in 112 ..< 144 {
            for x in 16 ..< 240 {
                let p = SIMD2<Double>(Double(x) + 0.5, Double(y) + 0.5)
                guard centers.allSatisfy({ abs(simd_distance($0, p) - 10) > 1.5 }) else { continue }
                checked += 1
                clear = max(clear, abs(flat.rgb(x, y).x - inSpace.rgb(x, y).x))
            }
        }
        #expect(flat.rgb(128, 128).x > 150, "two or three stamps lie over every pixel of the run")
        #expect(checked > 1500 && clear <= 2,
                "clear of the edges a pixel differs by \(clear) levels from the 2D brush (\(checked) read)")
        var worst = 0, far = 0
        for i in stride(from: 0, to: flat.data.count, by: 4) {
            let delta = abs(Int(flat.data[i]) - Int(inSpace.data[i]))
            worst = max(worst, delta)
            if delta > 8 { far += 1 }
        }
        #expect(worst <= 40 && far <= 200, "\(far) edge pixels differ by more than 8 levels, the worst by \(worst)")
    }
}

/// A line in 3D seen head-on, shaped by the test, for the vector export.
private final class VectorStrokeProbe: Sketch {
    var shape: @MainActor (Sketch) -> Void = { _ in }
    override var canvasSize: CanvasSize { .square(256) }
    override func draw() {
        background(.white)
        ortho(eye: Vector3(0, 0, 10), height: 4)
        stroke(.black)
        strokeWeight(12)
        shape(self)
        drawLine(Vector3(-1.5, 0, 0), Vector3(1.5, 0, 0))
    }
}

/// A white dashed zigzag seen head-on, in space or as the 2D stroke through the
/// canvas points the camera puts its corners at (64 points a unit).
private final class HeadOnDashProbe: Sketch {
    var flat = false
    var cap = StrokeCap.butt
    override var canvasSize: CanvasSize { .square(256) }
    override func draw() {
        background(.black)
        ortho(eye: Vector3(0, 0, 10), height: 4)
        stroke(.white)
        strokeWeight(5)
        strokeCap(cap)
        strokeJoin(.round)
        strokeDash([22, 9], phase: 3)
        let corners = [Vector3(-1.6, -1.1, 0), Vector3(-0.7, 0.9, 0), Vector3(0.3, -0.8, 0), Vector3(1.5, 1.2, 0)]
        if flat {
            drawPolyline(corners.map { Vector2(128 + $0.x * 64, 128 - $0.y * 64) })
        } else {
            drawPolyline(corners)
        }
    }
}

/// A red dashed line running away from the camera through a gray wall. The
/// pattern is slid so the point where the line meets the wall is the middle of
/// a dash thirty points long.
private final class WallAndDashProbe: Sketch {
    var hasWall = true
    private let from = Vector3(-1.2, 0.2, 2), to = Vector3(1.6, 0.6, -14)
    private let wallZ = -5.0
    private let view = Camera3D.perspective(eye: Vector3(0, 1, 4), target: Vector3(0, 0, -10))
    override var canvasSize: CanvasSize { .square(256) }

    private func onCanvas(_ p: Vector3) -> Vector2 {
        let c = view.viewProjectionMatrix(aspect: 1) * SIMD4<Float>(Float(p.x), Float(p.y), Float(p.z), 1)
        return Vector2((Double(c.x / c.w) + 1) / 2 * 256, (1 - Double(c.y / c.w)) / 2 * 256)
    }

    /// Where the line meets the wall on the canvas, and the line's direction there.
    var crossingOnCanvas: (Vector2, Vector2) {
        let t = (wallZ - from.z) / (to.z - from.z)
        let delta = onCanvas(to) - onCanvas(from)
        return (onCanvas(from + (to - from) * t), delta / delta.length)
    }

    override func draw() {
        background(.black)
        camera(view)
        noLights()
        if hasWall {
            fill(Color(white: 0.5))
            withState { translate(0, 0, wallZ); scale(40, 40, 0.001); drawBox(size: 1) }
        }
        stroke(.red)
        strokeWeight(5)
        let along = (crossingOnCanvas.0 - onCanvas(from)).length
        strokeDash([30, 12], phase: along - 15)
        drawLine(from, to)
    }
}

/// A gray unit box and a row of red stamps across it, at a depth the test sets.
private final class BoxAndStampsProbe: Sketch {
    var lineZ = -1.0
    override var canvasSize: CanvasSize { .square(256) }
    override func draw() {
        background(.black)
        ortho(eye: Vector3(0, 0, 10), height: 4)
        noLights()
        fill(Color(white: 0.5))
        drawBox(size: 1)
        stroke(.red)
        strokeWeight(8)
        strokeBrush(Brush(.circle, spacing: 0.5))
        drawLine(Vector3(-2, 0, lineZ), Vector3(2, 0, lineZ))
    }
}

/// One brushed line whose red stretch crosses in front of its blue stretch.
private final class CrossingStampsProbe: Sketch {
    var reversed = false
    var alpha = 1.0
    override var canvasSize: CanvasSize { .square(256) }
    override func draw() {
        background(.black)
        ortho(eye: Vector3(0, 0, 10), height: 4)
        strokeWeight(14)
        strokeBrush(Brush(.circle, spacing: 0.3))
        // Across the middle at z = 1 in red, around the side, then down the
        // middle at z = -1 in blue.
        var points = [Vector3(-1.5, 0, 1), Vector3(1.5, 0, 1), Vector3(1.5, 1.5, 0),
                      Vector3(0, 1.5, -1), Vector3(0, -1.5, -1)]
        let red = Color(red: 1, green: 0, blue: 0, alpha: alpha), blue = Color(red: 0, green: 0, blue: 1, alpha: alpha)
        var colors: [Color] = [red, red, red, blue, blue]
        if reversed { points.reverse(); colors.reverse() }
        drawPolyline(points, colors: colors)
    }
}

/// Translucent stamps along a line seen head-on, in space or as the 2D brush
/// on the same canvas points.
private final class HeadOnStampsProbe: Sketch {
    var flat = false
    override var canvasSize: CanvasSize { .square(256) }
    override func draw() {
        background(.black)
        ortho(eye: Vector3(0, 0, 10), height: 4)
        stroke(Color(white: 1, alpha: 0.4))
        strokeWeight(20)
        strokeBrush(Brush(.circle, spacing: 0.4))
        if flat {
            drawLine(32, 128, 224, 128)
        } else {
            drawLine(Vector3(-1.5, 0, 0), Vector3(1.5, 0, 0))
        }
    }
}
