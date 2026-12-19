import Foundation
import Testing
@testable import Ollin

/// The two things a sketch can say about a path beside its points: which way up
/// it starts, and how a smooth one is paced between the points it goes through.
/// GPU-free.
struct Curve3DOptionTests {

    // MARK: - Which way up it starts

    /// The steepest of the three ways a frame turned between `a` and `b`.
    private func turned(_ a: Curve3D.Frame, _ b: Curve3D.Frame) -> Double {
        [a.normal.dot(b.normal), a.binormal.dot(b.binormal), a.tangent.dot(b.tangent)]
            .map { acos(max(min($0, 1), -1)) }.max()!
    }

    @Test func aPathStartsTheWayUpItIsGiven() {
        let points = [Vector3(0, 0, 0), Vector3(0, 0, 1), Vector3(0.2, 0.4, 2)]
        for up in [Vector3.unitX, -.unitY, Vector3(1, 1, 0), Vector3(0.3, -4, 9), Vector3(1e-200, 0, 0), Vector3(1e200, 1e200, 0)] {
            let path = Curve3D(points, up: up), first = path.frames[0]
            let across = up.direction(or: .zero)
            let expected = (across - first.tangent * across.dot(first.tangent)).normalized
            #expect((first.binormal - expected).length < 1e-12, "\(up): \(first.binormal), not \(expected)")
            #expect((first.tangent.cross(first.normal) - first.binormal).length < 1e-12)
            #expect(path.up == up)
        }
        // The upright start is the one +y gives, away from the vertical.
        #expect(Curve3D(points, up: .unitY).frames == Curve3D(points).frames)
        #expect(Curve3D(points).up == nil)
    }

    /// With nowhere to lean, the start is the upright one.
    @Test func aDirectionAlongThePathIsNoDirection() {
        for points in [[Vector3.zero, .unitY], [.zero, .unitZ], [.zero, Vector3(1, 2, 3)]] {
            let along = points[1] - points[0]
            for up in [along, -along, .zero, Vector3(.nan, 1, 1), Vector3(1, .nan, 1), Vector3(1, 1, .nan),
                       Vector3(.infinity, 0, 0)] {
                #expect(Curve3D(points, up: up).frames == Curve3D(points).frames, "\(up) along \(along)")
            }
        }
    }

    /// What it is for: a path whose start swings through the vertical. The upright
    /// rule changes which axis it goes by there, and a direction of one's own,
    /// square to the swing, turns no faster than the path does.
    @Test func aStartThatSwingsThroughTheVerticalTurnsSteadily() {
        func swung(_ lean: Double, up: Vector3?) -> Curve3D.Frame {
            Curve3D([.zero, Vector3(0.1, cos(lean), sin(lean))], up: up).frames[0]
        }
        var jump = 0.0, steady = 0.0
        for k in -300..<300 {
            let a = Double(k) / 1000, b = Double(k + 1) / 1000
            jump = max(jump, turned(swung(a, up: nil), swung(b, up: nil)))
            steady = max(steady, turned(swung(a, up: .unitX), swung(b, up: .unitX)))
        }
        #expect(steady < 0.0015, "a thousandth of a turn of the path turned the frame \(steady)")
        #expect(jump > 0.3, "the upright start has nothing to fix here: \(jump)")
    }

    @Test func theWayUpIsKeptByEveryRoute() {
        let anchors = [Vector3(0, 0, 0), Vector3(1, 0.5, 0), Vector3(2, 0, 1), Vector3(1, -1, 2)]
        let up = Vector3(0.2, -1, 0.3)
        for closed in [false, true] {
            let path = Curve3D(curveThrough: anchors, closed: closed, up: up)
            #expect(path.up == up)
            let spaced = path.resampled(spacing: path.length / 200)
            #expect(spaced.up == up)
            #expect(turned(path.frames[0], spaced.frames[0]) < 0.1)
            #expect(turned(path.frames[0], Curve3D(curveThrough: anchors, closed: closed).frames[0]) > 0.5)
        }
        // And the solid stands that way: a ribbon laid flat, then on its edge.
        let flat = Profile.rectangle(width: 1, height: 0.1), line = [Vector3.zero, Vector3(0, 0, 4)]
        let lying = Mesh.sweep(flat, along: Curve3D(line)).bounds
        let standing = Mesh.sweep(flat, along: Curve3D(line, up: .unitX)).bounds
        #expect(abs(lying.max.x - 0.5) < 1e-9 && abs(lying.max.y - 0.05) < 1e-9)
        #expect(abs(standing.max.x - 0.05) < 1e-9 && abs(standing.max.y - 0.5) < 1e-9)
    }

    // MARK: - The curve paced by distance

    /// The published definition: three rounds of mixing between neighbors, each
    /// by where `t` falls between their own times, a time apart being the square
    /// root of the distance.
    private func reference(_ p: [Vector3], _ share: Double) -> Vector3 {
        var t = [0.0]
        for k in 1..<4 { t.append(t[k - 1] + (p[k] - p[k - 1]).length.squareRoot()) }
        let at = t[1] + (t[2] - t[1]) * share
        func mix(_ a: Vector3, _ b: Vector3, _ from: Double, _ to: Double) -> Vector3 {
            a * ((to - at) / (to - from)) + b * ((at - from) / (to - from))
        }
        let a1 = mix(p[0], p[1], t[0], t[1]), a2 = mix(p[1], p[2], t[1], t[2]), a3 = mix(p[2], p[3], t[2], t[3])
        let b1 = mix(a1, a2, t[0], t[2]), b2 = mix(a2, a3, t[1], t[3])
        return mix(b1, b2, t[1], t[2])
    }

    private static let uneven = [Vector3(0, 0, 0), Vector3(4, 0.5, 1), Vector3(4.2, 0.9, 1), Vector3(4.1, 1.4, 1.2),
                                 Vector3(-1, 3, 2), Vector3(-1.2, 2.8, 0)]

    @Test func theCentripetalCurveIsThePublishedOne() {
        let p = Self.uneven, n = p.count
        // Closed, every span has four anchors of its own to be read from.
        let path = Curve3D(curveThrough: p, closed: true, spline: .centripetal, segments: 8)
        var k = 0, read = 0
        for i in 0..<n {
            #expect((path.points[k] - p[i]).length < 1e-12, "the curve leaves anchor \(i)")
            let next = p[(i + 1) % n]
            var steps = 1
            while k + steps < path.points.count, (path.points[k + steps] - next).length > 1e-12 { steps += 1 }
            let around = [p[(i - 1 + n) % n], p[i], next, p[(i + 2) % n]]
            for s in 1..<max(steps, 2) where k + s < path.points.count {
                let off = (path.points[k + s] - reference(around, Double(s) / Double(steps))).length
                #expect(off < 1e-9, "span \(i), step \(s): \(off) away")
                read += 1
            }
            k += steps
        }
        #expect(k == path.points.count)
        #expect(read > 30, "only \(read) points between the anchors were read")
    }

    /// Anchors an even distance apart are an even time apart, so there the two
    /// curves are one.
    @Test func evenlySpacedAnchorsGiveTheSameCurve() {
        let ring = (0..<8).map { k in Vector3(cos(Double(k) / 4 * .pi), 0.0, sin(Double(k) / 4 * .pi)) }
        let a = Curve3D(curveThrough: ring, closed: true), b = Curve3D(curveThrough: ring, closed: true, spline: .centripetal)
        #expect(a.points.count == b.points.count)
        for (p, q) in zip(a.points, b.points) { #expect((p - q).length < 1e-12) }
    }

    /// Whether any two steps of an open polyline cross, neighbors aside.
    private func crosses(_ p: [Vector2]) -> Bool {
        func side(_ a: Vector2, _ b: Vector2, _ c: Vector2) -> Double { (b - a).cross(c - a) }
        for i in 0..<(p.count - 1) {
            for j in (i + 2)..<max(p.count - 1, i + 2) {
                let (a, b, c, d) = (p[i], p[i + 1], p[j], p[j + 1])
                if side(a, b, c) * side(a, b, d) < 0, side(c, d, a) * side(c, d, b) < 0 { return true }
            }
        }
        return false
    }

    /// Two anchors close together between two far apart: the default curve runs
    /// past the second, loops, and comes back to it. The one paced by distance
    /// does not.
    @Test func thePacedCurveDoesNotLoopInAShortGap() {
        let points = [Vector2(0, 0), Vector2(100, 0), Vector2(104, 2), Vector2(200, 50)]
        let loops = Contour(curveThrough: points, closed: false).points
        let paced = Contour(curveThrough: points, closed: false, spline: .centripetal).points
        #expect(crosses(loops))
        #expect(!crosses(paced))
        // Nor does a short gap between any other two, over five hundred of them,
        // where the default curve loops in about a third.
        var seed: UInt64 = 7
        func next() -> Double {
            seed = seed &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return Double(seed >> 33) / Double(UInt64(1) << 31)
        }
        var read = 0, pacedLoops = 0, defaultLoops = 0
        for _ in 0..<500 {
            var four = (0..<4).map { _ in Vector2(next(), next()) * 1000 }
            four[2] = four[1] + Vector2(next() - 0.5, next() - 0.5) * 30
            func gapLoops(_ spline: Spline) -> Bool? {
                let all = Contour(curveThrough: four, closed: false, spline: spline).points
                guard let from = all.firstIndex(where: { ($0 - four[1]).length < 1e-9 }),
                      let to = all.lastIndex(where: { ($0 - four[2]).length < 1e-9 }), to > from + 3 else { return nil }
                return crosses(Array(all[from...to]))
            }
            guard let paced = gapLoops(.centripetal), let plain = gapLoops(.catmullRom) else { continue }
            read += 1
            pacedLoops += paced ? 1 : 0
            defaultLoops += plain ? 1 : 0
        }
        #expect(read > 450, "only \(read) of the five hundred were read")
        #expect(pacedLoops == 0, "\(pacedLoops) of \(read) gaps loop")
        #expect(defaultLoops > 100, "the default curve loops in \(defaultLoops), so this reads too little")
    }

    @Test func thePlaneAndSpaceDrawTheSameCurve() {
        let points = [Vector2(0, 0), Vector2(90, 10), Vector2(94, 30), Vector2(20, 80), Vector2(-10, 40)]
        for closed in [false, true] {
            let flat = Contour(curveThrough: points, closed: closed, spline: .centripetal).points
            let path = Curve3D(curveThrough: points.map { Vector3($0.x, $0.y, 0) }, closed: closed, spline: .centripetal, segments: 400)
            for p in points { #expect(flat.contains { ($0 - p).length < 1e-12 }, "\(p) is not on the curve") }
            // Every point of one lies on the other.
            for q in flat {
                let near = path.points.map { (Vector2($0.x, $0.y) - q).length }.min()!
                #expect(near < 0.2, "\(q) is \(near) off")
            }
        }
    }

    @Test func anchorsInOnePlaceAreTakenOnce() {
        let p = Self.uneven
        let doubled = [p[0], p[0], p[1], p[2], p[2], p[2], p[3], p[4], p[5], p[5]]
        for closed in [false, true] {
            let given = closed ? doubled + [p[0]] : doubled
            let path = Curve3D(curveThrough: given, closed: closed, spline: .centripetal)
            #expect(path.points == Curve3D(curveThrough: p, closed: closed, spline: .centripetal).points)
            let flat = Contour(curveThrough: given.map { Vector2($0.x, $0.y) }, closed: closed, spline: .centripetal)
            #expect(flat.points.allSatisfy { $0.x.isFinite && $0.y.isFinite })
        }
        #expect(Curve3D(curveThrough: [p[0], p[0], p[0]], spline: .centripetal).points == [p[0]])
        #expect(Contour(curveThrough: [Vector2](), spline: .centripetal).points.isEmpty)
        // A gap of almost nothing beside a long one.
        let close = [Vector3.zero, Vector3(1, 0, 0), Vector3(1, 1e-300, 0), Vector3(1, 1e-14, 0), Vector3(2, 1, 0)]
        let passed = Curve3D(curveThrough: close, spline: .centripetal).points
        #expect(passed.allSatisfy { $0.length < 4 })
        for anchor in close { #expect(passed.contains(anchor), "the curve leaves \(anchor) out") }
    }

    /// Lengths whose squares run out of range, a gap that is nothing beside the
    /// next, and an end gap so short that a point set one more of it along would
    /// land back on the anchor.
    @Test func thePacedCurveStaysFiniteAtTheEndsOfTheRange() {
        let apart = Contour(curveThrough: [Vector2(0, 0), Vector2(0, 1e-320), Vector2(1e300, 1e-320)], closed: false,
                            spline: .centripetal).points
        #expect(apart.count >= 3 && apart.allSatisfy { $0.x.isFinite && $0.y.isFinite })
        for size in [1e-200, 1e200] {
            let p = Self.uneven.map { $0 * size }
            for closed in [false, true] {
                let path = Curve3D(curveThrough: p, closed: closed, spline: .centripetal, segments: 8).points
                #expect(path.allSatisfy { ($0 / size).length < 20 })
                let flat = Contour(curveThrough: p.map { Vector2($0.x, $0.y) }, closed: closed, spline: .centripetal).points
                #expect(flat.count >= p.count && flat.allSatisfy { ($0 / size).length < 20 })
            }
        }
        let near = [Vector2(1, 0), Vector2(1.0.nextDown, 0), Vector2(0, 1)]
        for points in [near, near.reversed()] {
            let flat = Contour(curveThrough: points, closed: false, spline: .centripetal).points
            #expect(flat.allSatisfy { $0.length < 2 })
            let path = Curve3D(curveThrough: points.map { Vector3($0.x, $0.y, 0) }, spline: .centripetal).points
            #expect(path.allSatisfy { $0.length < 2 })
        }
    }

    /// An open path's ends set off straight for the next anchor.
    @Test func anOpenPacedCurveLeavesItsEndsStraight() {
        let path = Curve3D(curveThrough: Self.uneven, spline: .centripetal, segments: 200)
        let first = (path.points[1] - path.points[0]).normalized
        #expect(first.dot((Self.uneven[1] - Self.uneven[0]).normalized) > 0.999)
        let n = path.points.count, last = (path.points[n - 1] - path.points[n - 2]).normalized
        #expect(last.dot((Self.uneven[5] - Self.uneven[4]).normalized) > 0.999)
        #expect(path.points[n - 1] == Self.uneven[5] || (path.points[n - 1] - Self.uneven[5]).length < 1e-12)
    }
}
