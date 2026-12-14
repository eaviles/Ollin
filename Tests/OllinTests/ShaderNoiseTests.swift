import Foundation
import Testing
import simd
@testable import Ollin

/// What the shader library's gradient noise and the family built on it
/// promise: that each is the sketch's call of the same name by every measure
/// a picture shows (the range, the spread, the share on an end of the range,
/// the size of a feature along every axis), and that each is built the way
/// its comment says, checked against a sum written out by hand.
///
/// A shader has no seed, so the two sides are never compared point for point.
/// The sketch's side is read over many seeds; the shader's points come from
/// the whole-number hash, so a test never borrows them from the field it reads.
@MainActor
struct ShaderNoiseTests {
    /// Uniform points for a kernel: `r` in the unit cube, from the index.
    private static func points(_ salt: Int) -> String {
        "float3 r = float3(ollin_pcg3d(uint3(id, \(salt)u, 2u)) >> 8u) * (1.0 / 16777216.0);"
    }

    // MARK: The field

    @Test(.enabled(if: Snapshot.hasMetal))
    func gradientNoiseIsTheSketchsSignedNoiseByEveryMeasure() throws {
        let n = 600_000
        let probe = try KernelProbe.run(count: n, """
            \(Self.points(31))
            float2 p = r.xy * 400.0 - 200.0;
            float3 q = r * 60.0 - 30.0;
            a[id] = float4(gradientNoise(p), gradientNoise(p + float2(0.5, 0.0)), gradientNoise(p + float2(0.0, 0.5)),
                           gradientNoise(p + float2(0.35355339, 0.35355339)));
            b[id] = float4(gradientNoise(q), gradientNoise(q + float3(0.5, 0.0, 0.0)), gradientNoise(q + float3(0.0, 0.5, 0.0)),
                           gradientNoise(q + float3(0.0, 0.0, 0.5)));
        """)
        let plane = (0 ..< 4).map { k in probe.a.map { Double($0[k]) } }
        let space = (0 ..< 4).map { k in probe.b.map { Double($0[k]) } }

        // The sketch's, over 24 seeds.
        var sketchPlane = [[Double]](repeating: [], count: 4), sketchSpace = [[Double]](repeating: [], count: 4)
        var places = Places(state: 5)
        for seed in 1 ... 24 {
            let fields = NoiseFields(seed: seed)
            for _ in 0 ..< 12_000 {
                let x = places.next() * 400 - 200, y = places.next() * 400 - 200
                sketchPlane[0].append(fields.signedNoise(x, y))
                sketchPlane[1].append(fields.signedNoise(x + 0.5, y))
                sketchPlane[2].append(fields.signedNoise(x, y + 0.5))
                sketchPlane[3].append(fields.signedNoise(x + 0.35355339, y + 0.35355339))
                let u = places.next() * 60 - 30, v = places.next() * 60 - 30, w = places.next() * 60 - 30
                sketchSpace[0].append(fields.signedNoise(u, v, w))
                sketchSpace[1].append(fields.signedNoise(u + 0.5, v, w))
                sketchSpace[2].append(fields.signedNoise(u, v + 0.5, w))
                sketchSpace[3].append(fields.signedNoise(u, v, w + 0.5))
            }
        }

        for (name, shader, sketch) in [("the plane", plane, sketchPlane), ("space", space, sketchSpace)] {
            let mine = Measure(shader[0]), theirs = Measure(sketch[0])
            #expect(shader[0].allSatisfy { $0 >= -1 && $0 <= 1 }, "\(name): a reading left -1...1")
            #expect(abs(mine.mean) < 0.01, "\(name): the mean is \(mine.mean)")
            #expect(abs(mine.spread / theirs.spread - 1) < 0.03,
                    "\(name): the spread is \(mine.spread) against the sketch's \(theirs.spread)")
            // The share of the field that sits exactly on an end of the range.
            let onAnEnd = Measure.share(shader[0]) { abs($0) == 1 }, sketchOnAnEnd = Measure.share(sketch[0]) { abs($0) == 1 }
            #expect(abs(onAnEnd - sketchOnAnEnd) < 0.006,
                    "\(name): \(onAnEnd) of it is on an end against the sketch's \(sketchOnAnEnd)")
            // How far the field moves over half a cell, along each axis: the
            // size of a feature, which no axis may have for itself.
            let steps = (1 ... 3).map { Measure.step(shader[0], shader[$0]) }
            let sketchSteps = (1 ... 3).map { Measure.step(sketch[0], sketch[$0]) }
            for axis in 0 ..< 3 {
                #expect(abs(steps[axis] / sketchSteps[axis] - 1) < 0.05,
                        "\(name): half a cell along direction \(axis) moves it \(steps[axis]) against the sketch's \(sketchSteps[axis])")
                #expect(abs(steps[axis] / steps[0] - 1) < 0.03,
                        "\(name): direction \(axis) moves it \(steps[axis]) where the first moves it \(steps[0])")
            }
        }
    }

    @Test(.enabled(if: Snapshot.hasMetal))
    func gradientNoiseIsItsCornersPullsFadedByTheQuintic() throws {
        // The field against a sum written out here: each corner's direction
        // dotted with the offset from it, weighted by 6t^5 - 15t^4 + 10t^3
        // along each axis, at twice the sum and cut off at -1 and 1.
        let n = 600_000
        let probe = try KernelProbe.run(count: n, helpers: Self.byHand, """
            \(Self.points(32))
            float2 p = r.xy * 400.0 - 200.0;
            float3 q = r * 60.0 - 30.0;
            a[id] = float4(abs(gradientNoise(p) - hand_noise(p)), abs(gradientNoise(q) - hand_noise(q)),
                           abs(gradientNoise(p) - gradientNoise(float3(p, 0.0))), gradientNoise(p));
            b[id] = float4(gradientNoise(q), abs(2.0 * ollin_gradient_field(p).x), abs(2.0 * ollin_gradient_field(q).x), 0.0);
        """)
        #expect((probe.a.map(\.x).max() ?? 1) < 2e-5, "the plane left the sum of its four corners")
        #expect((probe.a.map(\.y).max() ?? 1) < 2e-5, "space left the sum of its eight corners")
        // The plane is the field in space at z = 0.
        #expect((probe.a.map(\.z).max() ?? 1) < 1e-6)
        // The cut is at work: the field before it does pass 1, and after it never does.
        #expect((probe.b.map(\.y).max() ?? 0) > 1.2 && (probe.b.map(\.z).max() ?? 0) > 1.2)
        #expect(probe.a.allSatisfy { abs($0.w) <= 1 } && probe.b.allSatisfy { abs($0.x) <= 1 })
    }

    @Test(.enabled(if: Snapshot.hasMetal))
    func theFieldIsWholeAcrossEveryCellEdgeAndFarFromTheOrigin() throws {
        // Either side of a cell's edge, 0.0004 apart, on both sides of zero:
        // a cell taken by cutting a coordinate's fraction off, where it has to
        // be the whole number below, tears the field along every edge left of
        // the origin.
        let n = 400_000
        let probe = try KernelProbe.run(count: n, """
            \(Self.points(33))
            float k = floor(r.x * 41.0) - 20.0;
            float2 t = r.yz * 40.0 - 20.0;
            const float h = 0.0002;
            a[id] = float4(abs(gradientNoise(float2(k + h, t.x)) - gradientNoise(float2(k - h, t.x))),
                           abs(gradientNoise(float2(t.x, k + h)) - gradientNoise(float2(t.x, k - h))),
                           max(abs(gradientNoise(float3(k + h, t)) - gradientNoise(float3(k - h, t))),
                               abs(gradientNoise(float3(t.x, k + h, t.y)) - gradientNoise(float3(t.x, k - h, t.y)))),
                           abs(gradientNoise(float3(t, k + h)) - gradientNoise(float3(t, k - h))));
            float2 p = r.xy * 400.0 - 200.0;
            float3 q = r * 60.0 - 30.0;
            b[id] = float4(gradientNoise(p), gradientNoise(p + float2(8192.0, -8192.0)),
                           gradientNoise(q), gradientNoise(q + float3(-8192.0, 0.0, 8192.0)));
        """)
        // The field's slope is under 8 at its steepest, so 0.0004 moves it under 0.0032.
        for (name, gap) in [("x in the plane", probe.a.map(\.x)), ("y in the plane", probe.a.map(\.y)),
                            ("x or y in space", probe.a.map(\.z)), ("z in space", probe.a.map(\.w))] {
            #expect((gap.max() ?? 1) < 0.004, "the field tears across an edge along \(name): \(gap.max() ?? 1)")
        }
        // Eight thousand cells out, on either side, it is the same field.
        let readings = (0 ..< 4).map { k in Measure(probe.b.map { Double($0[k]) }) }
        for (name, near, far) in [("the plane", readings[0], readings[1]), ("space", readings[2], readings[3])] {
            #expect(abs(far.mean) < 0.01, "\(name), far out: the mean is \(far.mean)")
            #expect(abs(far.spread / near.spread - 1) < 0.04,
                    "\(name), far out: the spread is \(far.spread) against \(near.spread) near the origin")
        }
        // And another part of it: a field that tiled would read there what it reads here.
        for (name, near, far) in [("the plane", 0, 1), ("space", 2, 3)] {
            let together = ShaderRandomTests.correlation(n) { (probe.b[$0][near], probe.b[$0][far]) }
            #expect(abs(together) < 0.01, "\(name), far out: the field follows what it reads near the origin, \(together)")
        }
    }

    // MARK: The corners

    @Test(.enabled(if: Snapshot.hasMetal))
    func theTwelveDirectionsComeUpEvenlyAndNoCornerFollowsItsNeighbor() throws {
        // A block of corners 120 by 120 by 100 around the origin: each
        // corner's direction, its three neighbors', and the feature point of
        // the cell at the same coordinates.
        let n = 1_440_000
        // A direction's code, and -1 for anything that is not whole numbers
        // along an edge of the cube.
        let code = """
            static inline float code(float3 g) {
                bool onAnEdge = all(g == round(g)) && all(abs(g) <= float3(1.0)) && dot(g, g) == 2.0;
                return onAnEdge ? (g.x + 1.0) * 9.0 + (g.y + 1.0) * 3.0 + (g.z + 1.0) : -1.0;
            }
            """
        let probe = try KernelProbe.run(count: n, helpers: code, """
            int3 c = int3(int(id % 120u) - 60, int((id / 120u) % 120u) - 60, int(id / 14400u) - 50);
            float3 g = ollin_lattice_corner(c);
            a[id] = float4(code(g), code(ollin_lattice_corner(c + int3(1, 0, 0))),
                           code(ollin_lattice_corner(c + int3(0, 1, 0))), code(ollin_lattice_corner(c + int3(0, 0, 1))));
            uint word = ollin_lattice_word(ollin_lattice_row(ollin_lattice_column(c.x), c.y), c.z);
            b[id] = float4(ollin_worley_point(ollin_worley_word(c), 1.0), word == ollin_worley_word(c) ? 1.0 : 0.0);
        """)
        let onEdges = probe.a.allSatisfy { $0.min() >= 0 }
        #expect(onEdges, "a corner's direction is not whole numbers along an edge of the cube")
        guard onEdges else { return }
        func direction(_ code: Float) -> SIMD3<Float> {
            let k = Int(code)
            return SIMD3(Float(k / 9) - 1, Float((k / 3) % 3) - 1, Float(k % 3) - 1)
        }

        // Twelve directions, each along an edge of the cube, a twelfth of the time each.
        var counts = [Int](repeating: 0, count: 27)
        for row in probe.a { counts[Int(row.x)] += 1 }
        let used = counts.indices.filter { counts[$0] > 0 }
        #expect(used.count == 12)
        for k in used {
            let d = direction(Float(k))
            #expect(simd_length_squared(d) == 2, "direction \(d) is not along an edge of the cube")
            #expect(abs(Double(counts[k]) / Double(n) - 1.0 / 12) < 0.0015, "direction \(d) comes up \(Double(counts[k]) / Double(n)) of the time")
        }

        // A corner and each neighbor: all 144 pairs as often as each other,
        // within five and a half standard errors of a 144th.
        let neighbors: [(String, KeyPath<SIMD4<Float>, Float>)] = [("x", \.y), ("y", \.z), ("z", \.w)]
        for (axis, neighbor) in neighbors {
            var pairs = [Int](repeating: 0, count: 27 * 27)
            for row in probe.a { pairs[Int(row.x) * 27 + Int(row[keyPath: neighbor])] += 1 }
            var worst = 0.0
            for first in used { for second in used { worst = max(worst, abs(Double(pairs[first * 27 + second]) / Double(n) - 1.0 / 144)) } }
            #expect(worst < 0.0004, "a corner's direction says something of its neighbor's along \(axis): a pair is off a 144th by \(worst)")
        }

        // A corner's direction and the cell's feature point share nothing: not
        // a word, no pull along an axis, and no count of one against the other
        // however finely the point is read (it has 2,048 places along x and y).
        #expect(probe.b.count { $0.w != 0 } < 3, "a corner reads the cell's own word")
        let directions = probe.a.map { Int($0.x) }
        for axis in 0 ..< 3 {
            let together = ShaderRandomTests.correlation(n) { (direction(probe.a[$0].x)[axis], probe.b[$0][axis]) }
            #expect(abs(together) < 0.005, "a corner's direction follows the cell's point along axis \(axis): \(together)")
            for fineness in [16, 256, 2048] {
                let told = Measure.dependence(directions, probe.b.map { Int($0[axis] * Float(fineness)) })
                #expect(told < 6, "the cell's point along axis \(axis), read \(fineness) places fine, tells a corner's direction: \(told) standard deviations over")
            }
        }
    }

    @Test(.enabled(if: Snapshot.hasMetal))
    func inThePlaneTheDirectionsAreTheTwelveSeenFromAbove() throws {
        // 1,200 by 1,200 corners at z = 0, which are the plane's.
        let n = 1_440_000
        let code = """
            static inline float code(float2 g) {
                bool whole = all(g == round(g)) && all(abs(g) <= float2(1.0));
                return whole ? (g.x + 1.0) * 3.0 + (g.y + 1.0) : -1.0;
            }
            """
        let probe = try KernelProbe.run(count: n, helpers: code, """
            int3 c = int3(int(id % 1200u) - 600, int(id / 1200u) - 600, 0);
            float2 g = ollin_lattice_corner(c).xy;
            a[id] = float4(code(g), code(ollin_lattice_corner(c + int3(1, 0, 0)).xy),
                           code(ollin_lattice_corner(c + int3(0, 1, 0)).xy), code(ollin_lattice_corner(c + int3(1, 1, 0)).xy));
            uint word = ollin_lattice_word(ollin_lattice_row(ollin_lattice_column(c.x), c.y), 0);
            b[id] = float4(ollin_worley_point(ollin_worley_word(c.xy), 1.0, 0.0, false), word == ollin_worley_word(c.xy) ? 1.0 : 0.0, 0.0);
        """)
        let whole = probe.a.allSatisfy { $0.min() >= 0 }
        #expect(whole, "a corner's direction, seen from above, is not whole numbers")
        guard whole else { return }
        // Four diagonals a twelfth of the time each, four along an axis a sixth each.
        var counts = [Int](repeating: 0, count: 9)
        for row in probe.a { counts[Int(row.x)] += 1 }
        for k in 0 ..< 9 {
            let x = k / 3 - 1, y = k % 3 - 1
            let share = Double(counts[k]) / Double(n)
            let due = x == 0 && y == 0 ? 0 : (x != 0 && y != 0 ? 1.0 / 12 : 1.0 / 6)
            #expect(abs(share - due) < 0.002, "direction (\(x), \(y)) comes up \(share) of the time, due \(due)")
        }
        // No pull along either axis, and nothing shared with the cell's point:
        // not a word, and no count of one against the other however finely
        // the point is read.
        func x(_ code: Float) -> Float { Float(Int(code) / 3 - 1) }
        func y(_ code: Float) -> Float { Float(Int(code) % 3 - 1) }
        #expect(probe.b.count { $0.z != 0 } < 3, "a corner reads the cell's own word")
        let directions = probe.a.map { Int($0.x) }
        for (axis, along) in [x, y].enumerated() {
            #expect(abs(ShaderRandomTests.moments(n) { along(probe.a[$0].x) }.mean) < 0.003)
            #expect(abs(ShaderRandomTests.correlation(n) { (along(probe.a[$0].x), probe.b[$0][axis]) }) < 0.005)
            for fineness in [16, 256, 4096] {
                let told = Measure.dependence(directions, probe.b.map { Int($0[axis] * Float(fineness)) })
                #expect(told < 6, "the cell's point along axis \(axis), read \(fineness) places fine, tells a corner's direction: \(told) standard deviations over")
            }
        }
        // And none shared with a neighbor.
        let neighbors: [KeyPath<SIMD4<Float>, Float>] = [\.y, \.z, \.w]
        for neighbor in neighbors {
            #expect(abs(ShaderRandomTests.correlation(n) { (x(probe.a[$0].x), x(probe.a[$0][keyPath: neighbor])) }) < 0.005)
            #expect(abs(ShaderRandomTests.correlation(n) { (y(probe.a[$0].x), y(probe.a[$0][keyPath: neighbor])) }) < 0.005)
            #expect(abs(ShaderRandomTests.correlation(n) { (x(probe.a[$0].x), y(probe.a[$0][keyPath: neighbor])) }) < 0.005)
        }
    }

    // MARK: The layered sums

    @Test(.enabled(if: Snapshot.hasMetal))
    func theLayeredSumsAreTheSketchsByEveryMeasure() throws {
        let n = 400_000
        let probe = try KernelProbe.run(count: n, """
            \(Self.points(34))
            float2 p = r.xy * 400.0 - 200.0;
            float3 q = r * 60.0 - 30.0;
            a[id] = float4(fbm(p), turbulence(p), ridgedFbm(p), warpedFbm(p, 1.0));
            b[id] = float4(fbm(p + float2(0.5, 0.0)), fbm(p + float2(0.0, 0.5)), fbm(q), fbm(q + float3(0.0, 0.0, 0.5)));
        """)
        var sketch = [[Double]](repeating: [], count: 8)
        var places = Places(state: 6)
        for seed in 1 ... 16 {
            let fields = NoiseFields(seed: seed)
            for _ in 0 ..< 6_000 {
                let x = places.next() * 400 - 200, y = places.next() * 400 - 200
                sketch[0].append(fields.fbm(x, y)); sketch[1].append(fields.turbulence(x, y))
                sketch[2].append(fields.ridgedFbm(x, y)); sketch[3].append(fields.warpedFbm(x, y))
                sketch[4].append(fields.fbm(x + 0.5, y)); sketch[5].append(fields.fbm(x, y + 0.5))
                let u = places.next() * 60 - 30, v = places.next() * 60 - 30, w = places.next() * 60 - 30
                sketch[6].append(fields.fbm(u, v, w)); sketch[7].append(fields.fbm(u, v, w + 0.5))
            }
        }
        let shader = (0 ..< 4).map { k in probe.a.map { Double($0[k]) } } + (0 ..< 4).map { k in probe.b.map { Double($0[k]) } }
        for (k, name) in [(0, "fbm"), (1, "turbulence"), (2, "ridgedFbm"), (3, "warpedFbm"), (6, "fbm in space")] {
            let mine = Measure(shader[k]), theirs = Measure(sketch[k])
            #expect(shader[k].allSatisfy { $0 >= 0 && $0 <= 1 }, "\(name) left 0...1")
            #expect(abs(mine.mean - theirs.mean) < 0.012, "\(name): the mean is \(mine.mean) against the sketch's \(theirs.mean)")
            #expect(abs(mine.spread / theirs.spread - 1) < 0.04, "\(name): the spread is \(mine.spread) against the sketch's \(theirs.spread)")
        }
        // The size of the sum's features, and no axis with its own.
        let along = [Measure.step(shader[0], shader[4]), Measure.step(shader[0], shader[5])]
        let sketchAlong = [Measure.step(sketch[0], sketch[4]), Measure.step(sketch[0], sketch[5])]
        #expect(abs(along[0] / sketchAlong[0] - 1) < 0.06 && abs(along[1] / sketchAlong[1] - 1) < 0.06,
                "half a cell moves fbm \(along) against the sketch's \(sketchAlong)")
        #expect(abs(along[1] / along[0] - 1) < 0.03, "fbm leans: \(along)")
        let deep = Measure.step(shader[6], shader[7]), sketchDeep = Measure.step(sketch[6], sketch[7])
        #expect(abs(deep / sketchDeep - 1) < 0.06, "half a cell moves fbm in space \(deep) against the sketch's \(sketchDeep)")
    }

    @Test(.enabled(if: Snapshot.hasMetal))
    func aLayeredSumIsItsLayersAtTheirOwnPlaces() throws {
        // Each sum against its four layers written out: twice as fine and half
        // the weight each time, layer k moved k steps of the sketch's own
        // (31.416, 47.853, 12.679), the weights adding to 1.875.
        let n = 300_000
        let probe = try KernelProbe.run(count: n, helpers: Self.byHand, """
            \(Self.points(35))
            float2 p = r.xy * 100.0 - 50.0;
            float3 q = r * 40.0 - 20.0;
            a[id] = float4(abs(fbm(p) - hand_fbm(p)), abs(turbulence(p) - hand_turbulence(p)),
                           abs(ridgedFbm(p) - hand_ridged(p)), abs(warpedFbm(p, 0.7) - hand_warped(p, 0.7)));
            float same = warpedFbm(p, 0.0) == fbm(p) ? 1.0 : 0.0;
            b[id] = float4(abs(fbm(q) - hand_fbm(q)), same,
                           abs(warpedFbm(p, 1.0) - hand_warped(p, 1.0)), abs(warpedFbm(p, 1.6) - hand_warped(p, 1.6)));
        """)
        for (name, gap) in [("fbm", probe.a.map(\.x)), ("turbulence", probe.a.map(\.y)), ("ridgedFbm", probe.a.map(\.z)),
                            ("fbm in space", probe.b.map(\.x))] {
            #expect((gap.max() ?? 1) < 2e-5, "\(name) left the sum of its layers by \(gap.max() ?? 1)")
        }
        // A warp reads the field where two earlier readings sent it, so a
        // rounding in the last place of those comes out some hundred times
        // larger, and larger again by the square of the strength. At its
        // default strength and past it, too, where a strength held to under 1
        // would show.
        for (strength, gap) in [(0.7, probe.a.map(\.w)), (1.0, probe.b.map(\.z)), (1.6, probe.b.map(\.w))] {
            let bound = Float(0.001 * max(1, strength * strength))
            #expect((gap.max() ?? 1) < bound, "warpedFbm at \(strength) left its recipe by \(gap.max() ?? 1)")
        }
        // No warp is fbm itself.
        #expect(probe.b.allSatisfy { $0.y == 1 })

        // The value sums, under both their names, against their four layers
        // written out: twice as fine and half the weight each time, none of
        // them moved, the weights adding to 0.9375. The warp over them is the
        // same recipe, and their flow the differences a tenth of a cell apart.
        let value = try KernelProbe.run(count: n, helpers: Self.byHand, """
            \(Self.points(38))
            float2 p = r.xy * 100.0 - 50.0;
            float3 q = r * 40.0 - 20.0;
            a[id] = float4(abs(valueFbm(p) - hand_value_fbm(p)), abs(valueFbm(q) - hand_value_fbm(q)),
                           abs(ollin_fbm(p) - hand_value_fbm(p)), abs(ollin_fbm(q) - hand_value_fbm(q)));
            b[id] = float4(abs(ollin_warped_fbm(p, 1.0) - hand_value_warped(p, 1.0)),
                           length(ollin_value_curl(p) - hand_value_curl(p)), 0.0, 0.0);
        """)
        for (name, gap) in [("valueFbm", value.a.map(\.x)), ("valueFbm in space", value.a.map(\.y)),
                            ("the value sum", value.a.map(\.z)), ("the value sum in space", value.a.map(\.w))] {
            #expect((gap.max() ?? 1) < 2e-6, "\(name) left the sum of its layers by \(gap.max() ?? 1)")
        }
        #expect((value.b.map(\.x).max() ?? 1) < 2e-4, "the warp over the value sum left its recipe by \(value.b.map(\.x).max() ?? 1)")
        #expect((value.b.map(\.y).max() ?? 1) < 1e-4, "the value flow left its differences by \(value.b.map(\.y).max() ?? 1)")

        // The step between layers is the sketch's, to the last digit a float holds.
        let step = try KernelProbe.run(count: 4, """
            a[id] = float4(ollin_layer_place(float3(0.0), int(id)), 0.0);
            b[id] = float4(ollin_layer_place(float2(0.0), int(id)), 0.0, 0.0);
        """)
        for layer in 0 ..< 4 {
            let place = NoiseFields.LayerPlace(layer: Double(layer))
            let due = SIMD3(Float(layer) * Float(31.416), Float(layer) * Float(47.853), Float(layer) * Float(12.679))
            #expect(abs(Double(due.x) - place.x) < 1e-4 && abs(Double(due.y) - place.y) < 1e-4 && abs(Double(due.z) - place.z) < 1e-4)
            #expect(step.a[layer].x == due.x && step.a[layer].y == due.y && step.a[layer].z == due.z)
            #expect(step.b[layer].x == due.x && step.b[layer].y == due.y)
        }
    }

    @Test(.enabled(if: Snapshot.hasMetal))
    func aLayeredSumMovesAtWholeNumbers() throws {
        // A whole-number point is a lattice corner, where the field is zero,
        // and with each layer twice as fine it would be a corner of every
        // layer at once: a sum of layers left where they are is its middle
        // value at every one of them.
        let n = 300_000
        let probe = try KernelProbe.run(count: n, """
            \(Self.points(36))
            float2 w = floor(r.xy * 200.0) - 100.0;
            float3 v = floor(r * 60.0) - 30.0;
            a[id] = float4(gradientNoise(w), fbm(w), turbulence(w), ridgedFbm(w));
            b[id] = float4(gradientNoise(v), fbm(v), 0.0, 0.0);
        """)
        #expect(probe.a.allSatisfy { $0.x == 0 } && probe.b.allSatisfy { $0.x == 0 }, "the field is zero at a corner")

        var sketch = [[Double]](repeating: [], count: 4)
        var places = Places(state: 7)
        for seed in 1 ... 16 {
            let fields = NoiseFields(seed: seed)
            for _ in 0 ..< 6_000 {
                let x = (places.next() * 200).rounded(.down) - 100, y = (places.next() * 200).rounded(.down) - 100
                sketch[0].append(fields.fbm(x, y)); sketch[1].append(fields.turbulence(x, y)); sketch[2].append(fields.ridgedFbm(x, y))
                let u = (places.next() * 60).rounded(.down) - 30, v = (places.next() * 60).rounded(.down) - 30
                let w = (places.next() * 60).rounded(.down) - 30
                sketch[3].append(fields.fbm(u, v, w))
            }
        }
        let shader = [probe.a.map { Double($0.y) }, probe.a.map { Double($0.z) }, probe.a.map { Double($0.w) }, probe.b.map { Double($0.y) }]
        for (k, name) in ["fbm", "turbulence", "ridgedFbm", "fbm in space"].enumerated() {
            let mine = Measure(shader[k]), theirs = Measure(sketch[k])
            #expect(mine.spread > 0.03, "\(name) stands still at whole numbers: its spread there is \(mine.spread)")
            #expect(abs(mine.spread / theirs.spread - 1) < 0.08,
                    "\(name) at whole numbers: the spread is \(mine.spread) against the sketch's \(theirs.spread)")
            #expect(abs(mine.mean - theirs.mean) < 0.015, "\(name) at whole numbers: the mean is \(mine.mean) against the sketch's \(theirs.mean)")
        }
        #expect(Measure.share(shader[0]) { $0 == 0.5 } < 0.01)
    }

    // MARK: The flow

    @Test(.enabled(if: Snapshot.hasMetal))
    func theFlowIsTheFieldsOwnSlopeTurned() throws {
        // The flow in the plane against the field's slope taken by differences
        // a 128th of a cell to each side, turned a quarter: (dψ/dy, -dψ/dx).
        // In space, against the curl of the three fields the sketch reads, each
        // at the sketch's own offset, by the same differences.
        let n = 300_000
        let probe = try KernelProbe.run(count: n, helpers: Self.byHand, """
            \(Self.points(37))
            float2 p = r.xy * 40.0 - 20.0;
            float3 q = r * 16.0 - 8.0;
            const float e = 0.0078125;
            float dx = (ollin_gradient_field(p + float2(e, 0.0)).x - ollin_gradient_field(p - float2(e, 0.0)).x) / (2.0 * e);
            float dy = (ollin_gradient_field(p + float2(0.0, e)).x - ollin_gradient_field(p - float2(0.0, e)).x) / (2.0 * e);
            float2 flow = curlNoise(p);
            float3 swirl = curlNoise(q);
            a[id] = float4(abs(flow.x - dy), abs(flow.y + dx), length(flow), length(swirl));
            b[id] = float4(abs(swirl - hand_curl(q)), length(ollin_gradient_field(q).yzw - hand_slope(q)));
        """)
        #expect((probe.a.map(\.x).max() ?? 1) < 0.01 && (probe.a.map(\.y).max() ?? 1) < 0.01,
                "the flow in the plane is not the field's slope turned a quarter")
        #expect((probe.b.map(\.w).max() ?? 1) < 0.015, "the slope in space is not the field's")
        #expect((probe.b.map { max($0.x, $0.y, $0.z) }.max() ?? 1) < 0.02, "the flow in space is not the curl of its three fields")

        // Differences only come that close. The slope is a closed form, so it
        // is held to the same sum's slope worked out by hand, which a flow
        // taken by differences misses by a hundred times the bound. And at a
        // corner the slope is the corner's own direction, to the bit.
        let exact = try KernelProbe.run(count: n, helpers: Self.byHand, """
            \(Self.points(39))
            float2 p = r.xy * 40.0 - 20.0;
            float3 q = r * 16.0 - 8.0;
            float2 slope = hand_exact_slope(p);
            a[id] = float4(length(ollin_gradient_field(p).yz - slope), length(curlNoise(p) - float2(slope.y, -slope.x)),
                           length(ollin_gradient_field(q).yzw - hand_exact_slope(q)), length(curlNoise(q) - hand_exact_curl(q)));
            int3 c = int3(floor(r * 60.0) - 30.0);
            float2 above = ollin_lattice_corner(int3(c.xy, 0)).xy;
            b[id] = float4(all(ollin_gradient_field(float3(c)).yzw == ollin_lattice_corner(c)) ? 1.0 : 0.0,
                           all(curlNoise(float2(c.xy)) == float2(above.y, -above.x)) ? 1.0 : 0.0, 0.0, 0.0);
        """)
        for (name, gap) in [("the slope in the plane", exact.a.map(\.x)), ("the flow in the plane", exact.a.map(\.y)),
                            ("the slope in space", exact.a.map(\.z)), ("the flow in space", exact.a.map(\.w))] {
            #expect((gap.max() ?? 1) < 5e-5, "\(name) left its closed form by \(gap.max() ?? 1)")
        }
        #expect(exact.b.allSatisfy { $0.x == 1 }, "in space the slope at a corner is not the corner's direction")
        #expect(exact.b.allSatisfy { $0.y == 1 }, "in the plane the flow at a corner is not the corner's direction turned a quarter")

        // As long a step as the sketch's flow takes.
        var sketchPlane: [Double] = [], sketchSpace: [Double] = []
        var places = Places(state: 8)
        for seed in 1 ... 16 {
            let fields = NoiseFields(seed: seed)
            for _ in 0 ..< 6_000 {
                sketchPlane.append(fields.curlNoise(places.next() * 40 - 20, places.next() * 40 - 20).length)
                sketchSpace.append(fields.curlNoise(places.next() * 16 - 8, places.next() * 16 - 8, places.next() * 16 - 8).length)
            }
        }
        for (name, shader, sketch) in [("the plane", probe.a.map { Double($0.z) }, sketchPlane), ("space", probe.a.map { Double($0.w) }, sketchSpace)] {
            let mine = Measure(shader), theirs = Measure(sketch)
            #expect(abs(mine.mean / theirs.mean - 1) < 0.04, "\(name): the flow's length is \(mine.mean) against the sketch's \(theirs.mean)")
            #expect(abs(mine.spread / theirs.spread - 1) < 0.06, "\(name): the length's spread is \(mine.spread) against the sketch's \(theirs.spread)")
        }
    }

    // MARK: Support

    /// The library's noises written out the long way, for a kernel to hold the
    /// short way against.
    private static let byHand = """
        static inline float hand_fade(float t) { return t * t * t * (t * (t * 6.0 - 15.0) + 10.0); }
        static inline float hand_noise(float2 p) {
            float2 i = floor(p), f = p - i;
            float u = hand_fade(f.x), v = hand_fade(f.y);
            float sum = 0.0;
            for (int y = 0; y <= 1; y++) {
                for (int x = 0; x <= 1; x++) {
                    float3 g = ollin_lattice_corner(int3(int(i.x) + x, int(i.y) + y, 0));
                    sum += dot(g.xy, f - float2(x, y)) * (x == 0 ? 1.0 - u : u) * (y == 0 ? 1.0 - v : v);
                }
            }
            return clamp(2.0 * sum, -1.0, 1.0);
        }
        static inline float hand_noise(float3 p) {
            float3 i = floor(p), f = p - i;
            float u = hand_fade(f.x), v = hand_fade(f.y), w = hand_fade(f.z);
            float sum = 0.0;
            for (int z = 0; z <= 1; z++) {
                for (int y = 0; y <= 1; y++) {
                    for (int x = 0; x <= 1; x++) {
                        float3 g = ollin_lattice_corner(int3(int(i.x) + x, int(i.y) + y, int(i.z) + z));
                        sum += dot(g, f - float3(x, y, z)) * (x == 0 ? 1.0 - u : u) * (y == 0 ? 1.0 - v : v) * (z == 0 ? 1.0 - w : w);
                    }
                }
            }
            return clamp(2.0 * sum, -1.0, 1.0);
        }
        static inline float hand_unsigned(float2 p) { return 0.5 + 0.5 * gradientNoise(p); }
        static inline float hand_unsigned(float3 p) { return 0.5 + 0.5 * gradientNoise(p); }
        static inline float hand_fbm(float2 p) {
            const float2 step = float2(31.416, 47.853);
            return (hand_unsigned(p) + 0.5 * hand_unsigned(p * 2.0 + step) + 0.25 * hand_unsigned(p * 4.0 + 2.0 * step)
                + 0.125 * hand_unsigned(p * 8.0 + 3.0 * step)) / 1.875;
        }
        static inline float hand_fbm(float3 p) {
            const float3 step = float3(31.416, 47.853, 12.679);
            return (hand_unsigned(p) + 0.5 * hand_unsigned(p * 2.0 + step) + 0.25 * hand_unsigned(p * 4.0 + 2.0 * step)
                + 0.125 * hand_unsigned(p * 8.0 + 3.0 * step)) / 1.875;
        }
        static inline float hand_turbulence(float2 p) {
            const float2 step = float2(31.416, 47.853);
            return (abs(gradientNoise(p)) + 0.5 * abs(gradientNoise(p * 2.0 + step)) + 0.25 * abs(gradientNoise(p * 4.0 + 2.0 * step))
                + 0.125 * abs(gradientNoise(p * 8.0 + 3.0 * step))) / 1.875;
        }
        static inline float hand_crease(float n, float held) { float s = 1.0 - abs(n); return s * s * held; }
        static inline float hand_ridged(float2 p) {
            const float2 step = float2(31.416, 47.853);
            float first = hand_crease(gradientNoise(p), 1.0);
            float second = hand_crease(gradientNoise(p * 2.0 + step), clamp(first * 2.0, 0.0, 1.0));
            float third = hand_crease(gradientNoise(p * 4.0 + 2.0 * step), clamp(second * 2.0, 0.0, 1.0));
            float fourth = hand_crease(gradientNoise(p * 8.0 + 3.0 * step), clamp(third * 2.0, 0.0, 1.0));
            return (first + 0.5 * second + 0.25 * third + 0.125 * fourth) / 1.875;
        }
        static inline float hand_warped(float2 p, float warp) {
            float2 q = float2(hand_fbm(p), hand_fbm(p + float2(5.2, 1.3)));
            float2 s = p + 4.0 * warp * q;
            float2 t = float2(hand_fbm(s + float2(1.7, 9.2)), hand_fbm(s + float2(8.3, 2.8)));
            return hand_fbm(p + 4.0 * warp * t);
        }
        static inline float3 hand_slope(float3 p) {
            const float e = 0.0078125;
            return float3(ollin_gradient_field(p + float3(e, 0.0, 0.0)).x - ollin_gradient_field(p - float3(e, 0.0, 0.0)).x,
                          ollin_gradient_field(p + float3(0.0, e, 0.0)).x - ollin_gradient_field(p - float3(0.0, e, 0.0)).x,
                          ollin_gradient_field(p + float3(0.0, 0.0, e)).x - ollin_gradient_field(p - float3(0.0, 0.0, e)).x) / (2.0 * e);
        }
        static inline float3 hand_curl(float3 p) {
            float3 first = hand_slope(p);
            float3 second = hand_slope(p + float3(31.4, -47.2, 12.9));
            float3 third = hand_slope(p + float3(-71.1, 23.6, -58.3));
            return float3(third.y - second.z, first.z - third.x, second.x - first.y);
        }
        static inline float hand_fade_slope(float t) { return 30.0 * t * t * t * t - 60.0 * t * t * t + 30.0 * t * t; }
        static inline float2 hand_exact_slope(float2 p) {
            float2 i = floor(p), f = p - i;
            float u = hand_fade(f.x), v = hand_fade(f.y);
            float du = hand_fade_slope(f.x), dv = hand_fade_slope(f.y);
            float2 slope = float2(0.0);
            for (int y = 0; y <= 1; y++) {
                for (int x = 0; x <= 1; x++) {
                    float3 g = ollin_lattice_corner(int3(int(i.x) + x, int(i.y) + y, 0));
                    float pull = dot(g.xy, f - float2(x, y));
                    float wx = x == 0 ? 1.0 - u : u, wy = y == 0 ? 1.0 - v : v;
                    float dwx = x == 0 ? -du : du, dwy = y == 0 ? -dv : dv;
                    slope += float2(g.x * wx * wy + pull * dwx * wy, g.y * wx * wy + pull * wx * dwy);
                }
            }
            return slope;
        }
        static inline float3 hand_exact_slope(float3 p) {
            float3 i = floor(p), f = p - i;
            float u = hand_fade(f.x), v = hand_fade(f.y), w = hand_fade(f.z);
            float du = hand_fade_slope(f.x), dv = hand_fade_slope(f.y), dw = hand_fade_slope(f.z);
            float3 slope = float3(0.0);
            for (int z = 0; z <= 1; z++) {
                for (int y = 0; y <= 1; y++) {
                    for (int x = 0; x <= 1; x++) {
                        float3 g = ollin_lattice_corner(int3(int(i.x) + x, int(i.y) + y, int(i.z) + z));
                        float pull = dot(g, f - float3(x, y, z));
                        float wx = x == 0 ? 1.0 - u : u, wy = y == 0 ? 1.0 - v : v, wz = z == 0 ? 1.0 - w : w;
                        float dwx = x == 0 ? -du : du, dwy = y == 0 ? -dv : dv, dwz = z == 0 ? -dw : dw;
                        slope += g * (wx * wy * wz) + pull * float3(dwx * wy * wz, wx * dwy * wz, wx * wy * dwz);
                    }
                }
            }
            return slope;
        }
        static inline float3 hand_exact_curl(float3 p) {
            float3 first = hand_exact_slope(p);
            float3 second = hand_exact_slope(p + float3(31.4, -47.2, 12.9));
            float3 third = hand_exact_slope(p + float3(-71.1, 23.6, -58.3));
            return float3(third.y - second.z, first.z - third.x, second.x - first.y);
        }
        static inline float hand_value_fbm(float2 p) {
            return (0.5 * valueNoise(p) + 0.25 * valueNoise(p * 2.0) + 0.125 * valueNoise(p * 4.0) + 0.0625 * valueNoise(p * 8.0)) / 0.9375;
        }
        static inline float hand_value_fbm(float3 p) {
            return (0.5 * valueNoise(p) + 0.25 * valueNoise(p * 2.0) + 0.125 * valueNoise(p * 4.0) + 0.0625 * valueNoise(p * 8.0)) / 0.9375;
        }
        static inline float hand_value_warped(float2 p, float warp) {
            float2 q = float2(hand_value_fbm(p), hand_value_fbm(p + float2(5.2, 1.3)));
            float2 s = p + 4.0 * warp * q;
            float2 t = float2(hand_value_fbm(s + float2(1.7, 9.2)), hand_value_fbm(s + float2(8.3, 2.8)));
            return hand_value_fbm(p + 4.0 * warp * t);
        }
        static inline float2 hand_value_curl(float2 p) {
            return float2(valueNoise(p + float2(0.0, 0.1)) - valueNoise(p - float2(0.0, 0.1)),
                          valueNoise(p - float2(0.1, 0.0)) - valueNoise(p + float2(0.1, 0.0))) / 0.2;
        }
        """

    /// Uniform numbers in 0..<1 for the sketch's side of a comparison.
    private struct Places {
        var state: UInt64
        mutating func next() -> Double {
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return Double((z ^ (z >> 31)) >> 11) * 0x1p-53
        }
    }

    /// A set of readings in two numbers.
    private struct Measure {
        var mean: Double, spread: Double
        init(_ values: [Double]) {
            let n = Double(values.count)
            let mean = values.reduce(0, +) / n
            self.mean = mean
            spread = (values.reduce(0) { $0 + ($1 - mean) * ($1 - mean) } / n).squareRoot()
        }
        /// The share of `values` that `holds` of.
        static func share(_ values: [Double], _ holds: (Double) -> Bool) -> Double {
            Double(values.count(where: holds)) / Double(values.count)
        }
        /// How far the counts of two labels taken together sit from what
        /// each label's own counts give when neither says anything of the
        /// other: Pearson's sum less its degrees of freedom, in standard
        /// deviations. Near zero for two unrelated labels, and in the
        /// thousands when one names the other.
        static func dependence(_ first: [Int], _ second: [Int]) -> Double {
            let rows = (first.max() ?? 0) + 1, columns = (second.max() ?? 0) + 1
            var table = [Int](repeating: 0, count: rows * columns)
            var rowTotals = [Int](repeating: 0, count: rows), columnTotals = [Int](repeating: 0, count: columns)
            for (row, column) in zip(first, second) {
                table[row * columns + column] += 1
                rowTotals[row] += 1
                columnTotals[column] += 1
            }
            let n = Double(first.count)
            var sum = 0.0
            for row in 0 ..< rows where rowTotals[row] > 0 {
                for column in 0 ..< columns where columnTotals[column] > 0 {
                    let due = Double(rowTotals[row]) * Double(columnTotals[column]) / n
                    let off = Double(table[row * columns + column]) - due
                    sum += off * off / due
                }
            }
            let freedom = Double((rowTotals.count { $0 > 0 } - 1) * (columnTotals.count { $0 > 0 } - 1))
            return (sum - freedom) / (2 * freedom).squareRoot()
        }
        /// The mean square of the move from each reading to its partner's.
        static func step(_ from: [Double], _ to: [Double]) -> Double {
            zip(from, to).reduce(0) { $0 + ($1.0 - $1.1) * ($1.0 - $1.1) } / Double(from.count)
        }
    }
}
