import CoreGraphics
import Foundation
import Testing
import simd
@testable import Ollin

/// What the shader library's draws and noises promise, read from a kernel's
/// own buffers so that nothing depends on an 8-bit picture.
///
/// The draws under test are the ones keyed by whole numbers (`random`,
/// `random2`, `random3`, `randomGaussian2`): what a particle's respawn, a
/// simulation's coin, and a filter's grain are keyed by. Their inputs here
/// come from the integer hash under them, so a test never borrows its points
/// from the thing it is reading.
@MainActor
struct ShaderRandomTests {
    // MARK: The whole-number draws

    @Test(.enabled(if: Snapshot.hasMetal))
    func aDrawKeyedByAnIndexGivesEachIndexItsOwn() throws {
        let n = 1_000_000
        let probe = try run(count: n, """
            float2 p = random2(id, 100u);
            float3 q = random3(id, 100u, 7u);
            a[id] = float4(p, random(id, 100u), random(id, 100u, 7u));
            float same = random(id, 20000u) == random(id, 30000u) ? 1.0 : 0.0;
            bool agree = random(id, 100u) == random(uint3(id, 100u, 0u))
                && p.x == random(id, 100u)
                && all(random2(uint3(id, 100u, 0u)) == p)
                && q.x == random(id, 100u, 7u)
                && all(random3(uint3(id, 100u, 7u)) == q)
                && all(random2(id, 100u, 7u) == q.xy)
                && all(random3(id, 100u) == random3(uint3(id, 100u, 0u)))
                && all(random3(id, 100u).xy == p);
            b[id] = float4(q.yz, same, agree ? 1.0 : 0.0);
        """)
        let a = probe.a, b = probe.b

        var places = Set<SIMD2<Float>>(), values = Set<Float>()
        var inRange = true, onSteps = true
        for i in 0 ..< n {
            places.insert(SIMD2(a[i].x, a[i].y))
            values.insert(a[i].z)
            for v in [a[i].x, a[i].y, a[i].z, a[i].w, b[i].x, b[i].y] {
                if !(v >= 0 && v < 1) { inRange = false }
                let steps = v * 16_777_216
                if steps != steps.rounded() { onSteps = false }
            }
        }
        // A million places among 2^48: none shared. A million single draws
        // among 2^24 steps leave about 970,600 different ones by chance alone.
        #expect(places.count >= n - 1, "\(places.count) places for \(n) indices")
        #expect(values.count > 965_000, "\(values.count) different draws for \(n) indices")
        #expect(inRange, "every draw is at least 0 and under 1")
        #expect(onSteps, "every draw is a whole number of 2^-24 steps")

        // Two frames 10,000 apart are different draws for (all but a chance
        // few of) the indices, and the overloads are one draw spelled three ways.
        let same = (0 ..< n).reduce(0) { $0 + Int(b[$1].z) }
        #expect(same <= 3, "\(same) indices drew the same number on frames 10,000 apart")
        #expect((0 ..< n).allSatisfy { b[$0].w == 1 }, "the overloads agree")

        // Even, with the spread of an even draw, and nothing shared between
        // the channels of one draw or between one index and the next.
        for (name, channel) in [("random2.x", { (i: Int) in a[i].x }), ("random2.y", { a[$0].y }),
                                ("random3.y", { b[$0].x }), ("random3.z", { b[$0].y })] {
            let (mean, variance) = Self.moments(n, channel)
            #expect(abs(mean - 0.5) < 0.0015, "\(name) mean \(mean)")
            #expect(abs(variance - 1.0 / 12) < 0.0008, "\(name) variance \(variance)")
        }
        #expect(abs(Self.correlation(n) { (a[$0].x, a[$0].y) }) < 0.004)
        #expect(abs(Self.correlation(n) { (b[$0].x, b[$0].y) }) < 0.004)
        #expect(abs(Self.correlation(n - 1) { (a[$0].z, a[$0 + 1].z) }) < 0.004)
        #expect(abs(Self.correlation(n) { (a[$0].z, a[$0].w) }) < 0.004, "two streams of one index")
    }

    @Test(.enabled(if: Snapshot.hasMetal))
    func aNormalDrawHasTheBellsSpreadAndNoFloor() throws {
        let n = 262_144
        let probe = try run(count: n, """
            float2 g = randomGaussian2(id, 1u);
            bool agree = all(randomGaussian2(uint3(id, 1u, 0u)) == g);
            a[id] = float4(g, randomGaussian2(id, 1u, 9u));
            // Three keys at the ends of the radius: the draw 0, the draw one
            // step above it, and the last step under 1.
            float2 end = id == 0u ? randomGaussian2(9360365u, 1u)
                       : (id == 1u ? randomGaussian2(17526310u, 1u) : randomGaussian2(3532435u, 1u));
            b[id] = float4(agree ? 1.0 : 0.0, length(end), 0.0, 0.0);
        """)
        let a = probe.a
        // A floor under the draw would lift the first two and cap the third:
        // one of a millionth gives 0.0014, 0.0014, and 5.2565.
        #expect(probe.b[0].y == 0, "the draw 0 is the radius \(probe.b[0].y)")
        #expect(abs(probe.b[1].y - 0.000345) < 0.00001, "one step above 0 is the radius \(probe.b[1].y)")
        #expect(abs(probe.b[2].y - 5.7681) < 0.002, "the last step under 1 is the radius \(probe.b[2].y)")
        #expect((0 ..< n).allSatisfy { a[$0].x.isFinite && a[$0].y.isFinite }, "every draw is a number")
        #expect((0 ..< n).allSatisfy { probe.b[$0].x == 1 }, "the overloads agree")

        for (name, channel) in [("x", { (i: Int) in a[i].x }), ("y", { a[$0].y })] {
            let (mean, variance) = Self.moments(n, channel)
            let fourth = (0 ..< n).reduce(0.0) { $0 + pow(Double(channel($1)) - mean, 4) } / Double(n)
            #expect(abs(mean) < 0.008, "\(name) mean \(mean)")
            #expect(abs(variance - 1) < 0.015, "\(name) variance \(variance)")
            #expect(abs(fourth - 3) < 0.15, "\(name) fourth moment \(fourth)")
        }
        #expect(abs(Self.correlation(n) { (a[$0].x, a[$0].y) }) < 0.008)
        #expect(abs(Self.correlation(n) { (a[$0].x, a[$0].z) }) < 0.008, "two streams of one index")

        // The length of a pair is the bell's radius. One held to a floor
        // shows as many pairs at one long radius: 5.2565 for a draw held to a
        // millionth. Chance puts 0.09 of 262,144 pairs past 5.5.
        let radii = (0 ..< n).map { Double(simd_length(SIMD2(a[$0].x, a[$0].y))) }
        let longest = radii.max() ?? 0
        #expect(longest < 5.78, "the longest radius is \(longest)")
        #expect(radii.filter { $0 > 5.5 }.count <= 1)
        #expect(radii.filter { $0 > 5.2 }.count <= 3, "\(radii.filter { $0 > 5.2 }.count) pairs past 5.2")
        // Past 3 the share is exp(-4.5), 1.11 in 100.
        let past3 = Double(radii.filter { $0 > 3 }.count) / Double(n)
        #expect(abs(past3 - exp(-4.5)) < 0.0012, "\(past3) of the pairs are past 3")
    }

    @Test(.enabled(if: Snapshot.hasMetal))
    func keysOneHighBitApartDrawApart() throws {
        // A key and the same key with its top bit set, or the bit under it,
        // in each of the three numbers. The hash as published leans such a
        // pair the same way: 0.25 for the top bit of the second number.
        let n = 1_000_000
        let probe = try run(count: n, """
            a[id] = float4(random(id, 7u), random(id ^ 0x80000000u, 7u),
                           random(id, 7u ^ 0x80000000u), random(id, 7u, 0x80000000u));
            b[id] = float4(random(id ^ 0x40000000u, 7u), random(id, 7u ^ 0x40000000u),
                           random(id, 7u, 0x40000000u), random(id, 7u, 0u));
        """)
        let a = probe.a, b = probe.b
        #expect((0 ..< n).allSatisfy { a[$0].x == b[$0].w }, "a third number of 0 is the two-number key")
        let pairs: [(String, (Int) -> Float)] = [
            ("first number, top bit", { a[$0].y }), ("second number, top bit", { a[$0].z }),
            ("third number, top bit", { a[$0].w }), ("first number, next bit", { b[$0].x }),
            ("second number, next bit", { b[$0].y }), ("third number, next bit", { b[$0].z })]
        for (name, other) in pairs {
            let lean = Self.correlation(n) { (a[$0].x, other($0)) }
            #expect(abs(lean) < 0.006, "\(name): the two draws correlate \(lean)")
        }
    }

    // MARK: Simplex

    @Test(.enabled(if: Snapshot.hasMetal))
    func simplexInSpaceIsWhatItWasAwayFromATie() throws {
        // The ranking of the three offsets with a tie going to the later of
        // z and x, which is the one place the ranking in the library differs.
        // Off a tie the two are the same noise to the bit.
        let n = 262_144
        let probe = try run(count: n, helpers: """
            static inline float probe_simplex_tie_to_z(float3 p) {
                const float F3 = 1.0 / 3.0, G3 = 1.0 / 6.0;
                float s = (p.x + p.y + p.z) * F3;
                float3 i = floor(p + s);
                float t = (i.x + i.y + i.z) * G3;
                float3 d0 = p - (i - t);
                float3 g = step(d0.yzx, d0.xyz);
                float3 l = 1.0 - g;
                float3 i1 = min(g, l.zxy);
                float3 i2 = max(g, l.zxy);
                float3 d1 = d0 - i1 + G3;
                float3 d2 = d0 - i2 + 2.0 * G3;
                float3 d3 = d0 - 1.0 + 3.0 * G3;
                float n = ollin_simplex_corner(d0, i)
                        + ollin_simplex_corner(d1, i + i1)
                        + ollin_simplex_corner(d2, i + i2)
                        + ollin_simplex_corner(d3, i + 1.0);
                return clamp(n * 87.7, -1.0, 1.0);
            }
            """, """
            float3 p = random3(id, 41u) * 37.0 - 18.5;
            a[id] = float4(simplexNoise(p), probe_simplex_tie_to_z(p), 0.0, 0.0);
            b[id] = float4(0.0);
        """)
        let a = probe.a
        let apart = (0 ..< n).filter { a[$0].x != a[$0].y }.count
        #expect(apart == 0, "\(apart) of \(n) samples off a tie differ")
        let (_, spread) = Self.moments(n) { a[$0].x }
        #expect(spread > 0.02, "the field has variance \(spread)")
    }

    @Test(.enabled(if: Snapshot.hasMetal))
    func simplexInSpaceHoldsTogetherWhereItsCoordinatesTie() throws {
        // Along x = y = z every pair of coordinates ties, and on the planes
        // x = y, y = z, and z = x one pair does. A sample there must sit
        // between its two neighbors a ten-thousandth away, as it does anywhere.
        let n = 4096
        let probe = try run(count: n, """
            float t = float(id) / 128.0 + 0.003;
            float w = float(id % 61u) * 0.173 + 0.41;
            float3 e = float3(1.0, 0.0, -1.0) * 1e-4;
            float3 line = float3(t);
            float3 xy = float3(t, t, w), yz = float3(w, t, t), zx = float3(t, w, t);
            a[id] = float4(abs(simplexNoise(line) - 0.5 * (simplexNoise(line + e) + simplexNoise(line - e))),
                           abs(simplexNoise(xy) - 0.5 * (simplexNoise(xy + e.xzy) + simplexNoise(xy - e.xzy))),
                           abs(simplexNoise(yz) - 0.5 * (simplexNoise(yz + e.yxz) + simplexNoise(yz - e.yxz))),
                           abs(simplexNoise(zx) - 0.5 * (simplexNoise(zx + e.zyx) + simplexNoise(zx - e.zyx))));
            float3 off = float3(t, t * 0.37 + 1.3, 0.25);
            b[id] = float4(abs(simplexNoise(off) - 0.5 * (simplexNoise(off + e) + simplexNoise(off - e))),
                           simplexNoise(line), 0.0, 0.0);
        """)
        let a = probe.a, b = probe.b
        func worst(_ channel: (Int) -> Float) -> Float { (0 ..< n).map(channel).max() ?? 0 }
        #expect(worst { a[$0].x } < 0.001, "along x = y = z the largest step is \(worst { a[$0].x })")
        #expect(worst { a[$0].y } < 0.001, "on x = y the largest step is \(worst { a[$0].y })")
        #expect(worst { a[$0].z } < 0.001, "on y = z the largest step is \(worst { a[$0].z })")
        #expect(worst { a[$0].w } < 0.001, "on z = x the largest step is \(worst { a[$0].w })")
        #expect(worst { b[$0].x } < 0.001, "off the ties the largest step is \(worst { b[$0].x })")
        // The line is not a flat one: the field varies along it.
        let (_, spread) = Self.moments(n) { b[$0].y }
        #expect(spread > 0.02, "the field along the line has variance \(spread)")
    }

    // MARK: Cell noise

    @Test(.enabled(if: Snapshot.hasMetal))
    func cellNoiseNeverStepsFurtherThanItsSampleMoved() throws {
        // The distance to the nearest point, and to the second-nearest, can
        // change by no more than the sample moved. A search that stops short
        // breaks that where the cells it reads change: across a cell's edge.
        // Each pair here straddles an edge, 0.004 apart.
        let n = 1_000_000
        let step: Float = 0.004, slack: Float = 0.0001
        for jitter in ["1.0", "0.6"] {
            let probe = try run(count: n, """
                float3 r = float3(ollin_pcg3d(uint3(id, 3u, 5u)) >> 8u) * (1.0 / 16777216.0);
                float edge = floor(r.x * 48.0) + 8.0;
                float2 along = r.yz * 48.0 + 8.0;
                const float e = 0.002;
                float2 pa, pb;
                float3 qa, qb;
                if ((id & 1u) == 0u) {
                    pa = float2(edge - e, along.x); pb = float2(edge + e, along.x);
                    qa = float3(edge - e, along); qb = float3(edge + e, along);
                } else {
                    pa = float2(along.x, edge - e); pb = float2(along.x, edge + e);
                    qa = float3(along.x, along.y, edge - e); qb = float3(along.x, along.y, edge + e);
                }
                a[id] = float4(abs(worley2(pa, \(jitter)) - worley2(pb, \(jitter))),
                               abs(worley2(qa, \(jitter)) - worley2(qb, \(jitter))));
                b[id] = float4(0.0);
            """)
            let a = probe.a
            func worst(_ channel: (Int) -> Float) -> Float { (0 ..< n).map(channel).max() ?? 0 }
            #expect(worst { a[$0].x } <= step + slack, "jitter \(jitter), plane, nearest: \(worst { a[$0].x })")
            #expect(worst { a[$0].y } <= step + slack, "jitter \(jitter), plane, second: \(worst { a[$0].y })")
            #expect(worst { a[$0].z } <= step + slack, "jitter \(jitter), space, nearest: \(worst { a[$0].z })")
            #expect(worst { a[$0].w } <= step + slack, "jitter \(jitter), space, second: \(worst { a[$0].w })")
        }
    }

    @Test(.enabled(if: Snapshot.hasMetal))
    func cellNoiseFindsWhatEveryCellAroundItHolds() throws {
        // The two distances against a search of every cell three away in the
        // plane and two away in space, made here from the library's own point
        // of a cell. Nothing further off can be the answer: the second-nearest
        // point is under 1.74 away, and a point three cells off is 2 or more.
        let n = 400_000
        for jitter in ["1.0", "0.35"] {
            let probe = try run(count: n, """
                float3 r = float3(ollin_pcg3d(uint3(id, 11u, 2u)) >> 8u) * (1.0 / 16777216.0);
                float2 p = r.xy * 40.0 - 20.0;
                float3 q = r * 24.0 - 12.0;
                float2 ci = floor(p), cf = p - ci;
                float f1 = 64.0, f2 = 64.0;
                for (int y = -3; y <= 3; y++) {
                    for (int x = -3; x <= 3; x++) {
                        float2 nb = float2(x, y);
                        float2 d = nb + ollin_worley_point(ollin_worley_word(int2(ci) + int2(x, y)), \(jitter), 0.0, false) - cf;
                        float dd = dot(d, d);
                        if (dd < f1) { f2 = f1; f1 = dd; } else if (dd < f2) { f2 = dd; }
                    }
                }
                float3 si = floor(q), sf = q - si;
                float g1 = 64.0, g2 = 64.0;
                for (int z = -2; z <= 2; z++) {
                    for (int y = -2; y <= 2; y++) {
                        for (int x = -2; x <= 2; x++) {
                            float3 nb = float3(x, y, z);
                            float3 d = nb + ollin_worley_point(ollin_worley_word(int3(si) + int3(x, y, z)), \(jitter)) - sf;
                            float dd = dot(d, d);
                            if (dd < g1) { g2 = g1; g1 = dd; } else if (dd < g2) { g2 = dd; }
                        }
                    }
                }
                a[id] = float4(abs(worley2(p, \(jitter)) - sqrt(float2(f1, f2))),
                               abs(worley2(q, \(jitter)) - sqrt(float2(g1, g2))));
                b[id] = float4(0.0);
            """)
            let a = probe.a
            func worst(_ channel: (Int) -> Float) -> Float { (0 ..< n).map(channel).max() ?? 0 }
            // A cell's point is keyed by whole numbers, so it is the same bits
            // at both calls. What is left is the order of one sum: a cell may
            // be added to its point before the sample is taken away, which
            // rounds at the coordinate's size, and a float steps by 1.9e-6 at
            // the 20 these samples reach. A point the search missed is off by
            // a hundredth and more.
            let rounding: Float = 8e-6
            #expect(worst { a[$0].x } <= rounding, "jitter \(jitter), plane, nearest: off by \(worst { a[$0].x })")
            #expect(worst { a[$0].y } <= rounding, "jitter \(jitter), plane, second: off by \(worst { a[$0].y })")
            #expect(worst { a[$0].z } <= rounding, "jitter \(jitter), space, nearest: off by \(worst { a[$0].z })")
            #expect(worst { a[$0].w } <= rounding, "jitter \(jitter), space, second: off by \(worst { a[$0].w })")
        }
    }

    @Test(.enabled(if: Snapshot.hasMetal))
    func cellNoiseHoldsItsJitterToTheCell() throws {
        // A jitter past 1 would put a cell's point outside the cell, where no
        // search of a fixed size finds it. It is held to 0...1.
        let n = 65_536
        let probe = try run(count: n, """
            float3 r = float3(ollin_pcg3d(uint3(id, 21u, 4u)) >> 8u) * (1.0 / 16777216.0);
            float2 p = r.xy * 32.0;
            float3 q = r * 16.0;
            a[id] = float4(abs(worley2(p, 3.0) - worley2(p, 1.0)), abs(worley2(p, -2.0) - worley2(p, 0.0)));
            b[id] = float4(abs(worley2(q, 3.0) - worley2(q, 1.0)), abs(worley2(q, -2.0) - worley2(q, 0.0)));
        """)
        func worst(_ values: [SIMD4<Float>]) -> Float { values.map { simd_reduce_max($0) }.max() ?? 0 }
        // The two calls may round their last place apart; a jitter that got
        // through would differ by a tenth and more.
        let rounding: Float = 2e-6
        #expect(worst(probe.a) <= rounding, "in the plane a jitter outside 0...1 differs by \(worst(probe.a))")
        #expect(worst(probe.b) <= rounding, "in space a jitter outside 0...1 differs by \(worst(probe.b))")
    }

    @Test(.enabled(if: Snapshot.hasMetal))
    func noStretchOfCellsEchoesAnother() throws {
        // The nearest distance at a place against the same place a thousand
        // cells along each axis: a cell's point keyed by a float hash of its
        // coordinates comes round at such a step, and the two read alike.
        let n = 262_144
        let probe = try run(count: n, """
            float3 r = float3(ollin_pcg3d(uint3(id, 31u, 6u)) >> 8u) * (1.0 / 16777216.0);
            float2 p = r.xy * 64.0 - 32.0;
            float3 q = r * 32.0 - 16.0;
            a[id] = float4(worley2(p, 1.0).x, worley2(p + float2(1000.0, 0.0), 1.0).x,
                           worley2(p + float2(0.0, 1000.0), 1.0).x, worley2(p + float2(2000.0, -3000.0), 1.0).x);
            b[id] = float4(worley2(q, 1.0).x, worley2(q + float3(1000.0, 0.0, 0.0), 1.0).x,
                           worley2(q + float3(0.0, 1000.0, 0.0), 1.0).x, worley2(q + float3(0.0, 0.0, 1000.0), 1.0).x);
        """)
        let a = probe.a, b = probe.b
        // 4,096 cells in the plane's patch, so chance alone is about 0.016.
        let plane = [Self.correlation(n) { (a[$0].x, a[$0].y) }, Self.correlation(n) { (a[$0].x, a[$0].z) },
                     Self.correlation(n) { (a[$0].x, a[$0].w) }]
        let space = [Self.correlation(n) { (b[$0].x, b[$0].y) }, Self.correlation(n) { (b[$0].x, b[$0].z) },
                     Self.correlation(n) { (b[$0].x, b[$0].w) }]
        #expect(plane.allSatisfy { abs($0) < 0.06 }, "plane, a thousand along x, along y, and further: \(plane)")
        #expect(space.allSatisfy { abs($0) < 0.06 }, "space, a thousand along x, y, and z: \(space)")
        // Still cell noise: the nearest point of a full jitter is about 0.4 away.
        let (mean, _) = Self.moments(n) { a[$0].x }
        #expect(mean > 0.3 && mean < 0.5, "mean nearest distance \(mean)")
    }

    // MARK: Film grain

    @Test(.enabled(if: Snapshot.hasMetal))
    func theGrainNeverComesRoundAgain() throws {
        // A flat gray through the grain, tall enough to hold rows a thousand
        // grains apart: no two rows of it are the same grain.
        for (size, seed) in [(1.0, 0.0), (2.0, 0.0), (1.0, 17.0)] {
            let levels = try GrainProbe.levels(size: size, seed: seed)
            for rows in [Int(1000 * size), Int(500 * size), Int(999 * size) - 1] {
                let echo = levels.correlation(rowsApart: rows)
                #expect(abs(echo) < 0.03, "size \(size), seed \(seed): rows \(rows) apart correlate \(echo)")
            }
            // It is still grain: a spread of its own, even about the gray.
            let (mean, variance) = Self.moments(levels.values.count) { levels.values[$0] }
            #expect(abs(mean - 128) < 4, "size \(size), seed \(seed): mean level \(mean)")
            #expect(variance.squareRoot() > 4, "size \(size), seed \(seed): spread \(variance.squareRoot()) levels")
        }
        // One seed is one grain, and another seed another.
        let first = try GrainProbe.levels(size: 1, seed: 3), again = try GrainProbe.levels(size: 1, seed: 3)
        let other = try GrainProbe.levels(size: 1, seed: 4)
        #expect(first.values == again.values)
        #expect(abs(Self.correlation(first.values.count) { (first.values[$0], other.values[$0]) }) < 0.03)
    }

    // MARK: Support

    private struct Readings {
        var a: [SIMD4<Float>]
        var b: [SIMD4<Float>]
    }

    private func run(count: Int, helpers: String = "", _ body: String) throws -> Readings {
        let sketch = DrawProbe(count: count, helpers: helpers, body: body)
        _ = try OllinApp.image(of: sketch, frame: 0)
        return Readings(a: try #require(sketch.a.snapshot()), b: try #require(sketch.b.snapshot()))
    }

    nonisolated static func moments(_ n: Int, _ value: (Int) -> Float) -> (mean: Double, variance: Double) {
        let mean = (0 ..< n).reduce(0.0) { $0 + Double(value($1)) } / Double(n)
        let variance = (0 ..< n).reduce(0.0) { $0 + pow(Double(value($1)) - mean, 2) } / Double(n)
        return (mean, variance)
    }

    nonisolated static func correlation(_ n: Int, _ pair: (Int) -> (Float, Float)) -> Double {
        var sumA = 0.0, sumB = 0.0
        for i in 0 ..< n { let (x, y) = pair(i); sumA += Double(x); sumB += Double(y) }
        let meanA = sumA / Double(n), meanB = sumB / Double(n)
        var cross = 0.0, squareA = 0.0, squareB = 0.0
        for i in 0 ..< n {
            let (x, y) = pair(i)
            let da = Double(x) - meanA, db = Double(y) - meanB
            cross += da * db; squareA += da * da; squareB += db * db
        }
        return cross / (squareA * squareB).squareRoot()
    }
}

/// One kernel over `count` indices, its answers in two buffers of four floats.
@MainActor
private final class DrawProbe: Sketch {
    let a: ComputeBuffer<SIMD4<Float>>
    let b: ComputeBuffer<SIMD4<Float>>
    private let kernel: ComputeKernel
    override var canvasSize: CanvasSize { .square(16) }

    init(count: Int, helpers: String, body: String) {
        a = ComputeBuffer<SIMD4<Float>>(count: count)
        b = ComputeBuffer<SIMD4<Float>>(count: count)
        kernel = ComputeKernel(entry: "draw_probe", """
            \(helpers)
            kernel void draw_probe(device float4 *a [[buffer(0)]],
                                   device float4 *b [[buffer(1)]],
                                   constant OllinComputeUniforms &u [[buffer(10)]],
                                   uint id [[thread_position_in_grid]]) {
                if (id >= u.particleCount) { return; }
                \(body)
            }
        """)
        super.init()
    }

    required init() { fatalError("made with a count") }

    override func draw() {
        background(.black)
        compute(kernel, reading: a, writing: b)
    }
}

/// A flat gray through the film grain, 256 wide and 2,200 rows tall.
@MainActor
private final class GrainProbe: Sketch {
    var grainSize = 1.0
    var grainSeed = 0.0
    override var canvasSize: CanvasSize { .size(256, 2200) }

    override func draw() {
        background(.black)
        let layer = makeRenderTarget()
        withTarget(layer) { background(Color(white: 0.5)) }
        drawImage(layer.filtered(.filmGrain(amount: 0.05, size: grainSize, seed: grainSeed)).image, 0, 0)
    }

    struct Levels {
        var values: [Float]
        var width: Int

        func correlation(rowsApart rows: Int) -> Double {
            let count = values.count - rows * width
            return ShaderRandomTests.correlation(count) { (values[$0], values[$0 + rows * width]) }
        }
    }

    static func levels(size: Double, seed: Double) throws -> Levels {
        let probe = GrainProbe()
        probe.grainSize = size
        probe.grainSeed = seed
        let image = try OllinApp.image(of: probe, frame: 1)
        let bytes = pixels(of: image)
        let width = image.width
        return Levels(values: (0 ..< bytes.count / 4).map { Float(bytes[$0 * 4 + 1]) }, width: width)
    }
}

/// Where the built-in shaders, the pages, and the examples take a draw from,
/// read from the sources, so it runs anywhere and draws nothing.
///
/// A float hash keyed by a counter (a particle's index, a frame, a step, a
/// field's age) folds its key into a few thousand values: a million indices
/// land on 78,000 places, and two frames 10,000 apart draw the same number for
/// every index. A counter is keyed through the whole-number draws instead. A
/// small seed added to a place is not a counter, and a float hash keeps it.
struct ShaderDrawSourceTests {
    private static let root = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

    private static func files(under folder: String, extensions: Set<String>) -> [URL] {
        let base = root.appendingPathComponent(folder)
        guard let walk = FileManager.default.enumerator(at: base, includingPropertiesForKeys: nil) else { return [] }
        var found: [URL] = []
        for case let url as URL in walk where extensions.contains(url.pathExtension) {
            if url.pathComponents.contains(".build") { continue }
            found.append(url)
        }
        return found
    }

    /// Each float-hash call in `text` whose argument names a counter, as the
    /// line it starts on and the call.
    private static func counterKeyedHashes(in text: String) -> [(line: Int, call: String)] {
        let call = #/hash(?:11|12|13|22|33)\(/#
        let counter = #/float\(id\b|uint\(id\b|frameCount|\.step\)|\.seed\)|particleIndex|\b(?:frame|age|pass|epoch|sweep)\b/#
        var found: [(Int, String)] = []
        for match in text.matches(of: call) {
            // The argument: to the semicolon that ends the statement.
            let rest = text[match.range.lowerBound...]
            let statement = rest.prefix(while: { $0 != ";" }).prefix(240)
            guard statement.contains(counter) else { continue }
            let line = text[..<match.range.lowerBound].reduce(1) { $1 == "\n" ? $0 + 1 : $0 }
            found.append((line, String(statement.prefix(90))))
        }
        return found
    }

    @Test func noBuiltInDrawIsAFloatHashKeyedByACounter() throws {
        let sources = Self.files(under: "Sources", extensions: ["swift", "metal"])
        #expect(sources.count > 400, "read \(sources.count) source files")
        for url in sources {
            let text = try String(contentsOf: url, encoding: .utf8)
            for hit in Self.counterKeyedHashes(in: text) {
                Issue.record("\(url.lastPathComponent):\(hit.line) keys a float hash by a counter: \(hit.call)")
            }
        }
    }

    @Test func noPageOrExampleTeachesAFloatHashKeyedByACounter() throws {
        let pages = Self.files(under: "Docs", extensions: ["md"]) + Self.files(under: "Guide", extensions: ["md", "swift"])
            + Self.files(under: "Examples", extensions: ["swift", "metal"])
        #expect(pages.count > 900, "read \(pages.count) pages and examples")
        for url in pages {
            let text = try String(contentsOf: url, encoding: .utf8)
            for hit in Self.counterKeyedHashes(in: text) {
                Issue.record("\(url.path.replacingOccurrences(of: Self.root.path + "/", with: "")):\(hit.line) keys a float hash by a counter: \(hit.call)")
            }
        }
    }

    /// A 32-bit word times 2^-32 is rounded to a float, and for the top 128
    /// words it rounds to 1: a draw that says it is under 1 takes the top 24
    /// bits, which a float holds exactly. The scale is searched for as either
    /// of the two ways it is written.
    ///
    /// One use is left, the radical inverse behind the environment's sample
    /// points: it reverses a sample's index, which is far under 2^24, so the
    /// reversed word has its low eight bits clear, a float holds it exactly,
    /// and the largest is under 1.
    @MainActor @Test func noShaderDrawIsAWholeWordMadeAFloat() throws {
        var radicalInverses = 0
        for name in MetalRenderer.shaderSourceNames {
            let url = try #require(OllinResources.bundle.url(forResource: name, withExtension: "metal"))
            let text = try String(contentsOf: url, encoding: .utf8)
            for (number, line) in text.split(separator: "\n", omittingEmptySubsequences: false).enumerated()
            where line.contains("4294967296") || line.contains("2.3283064365386963e-10") {
                if name == "ShaderIBL", line.contains("float(bits) * 2.3283064365386963e-10") {
                    radicalInverses += 1
                    continue
                }
                Issue.record("\(name).metal:\(number + 1) scales a whole 32-bit word into a float: \(line)")
            }
        }
        #expect(radicalInverses == 1, "the radical inverse is the one use left")
    }

    /// The cellular generator's cells are the library's own search, the one
    /// the cell noise tests read, and no cell of it is keyed by a float hash.
    @MainActor @Test func theCellularGeneratorMakesTheLibrarysSearch() throws {
        let url = try #require(OllinResources.bundle.url(forResource: "ShaderEffects", withExtension: "metal"))
        let text = try String(contentsOf: url, encoding: .utf8)
        let start = try #require(text.range(of: "fragment float4 ollin_gen_cellular("))
        let rest = text[start.upperBound...]
        let body = rest[..<(rest.range(of: "\nfragment ")?.lowerBound ?? rest.endIndex)]
        #expect(body.contains("ollin_worley_search("))
        #expect(!body.contains("hash"), "the generator hashes a cell for itself")
    }
}

/// A seed and a field's age as a shader's whole-number draw takes them.
struct ShaderWholeNumberTests {
    @Test func aWholeSeedIsItselfWhileAFloatHoldsItAndMixedPastThat() {
        for seed in [0, 1, 5, 4096, 4101, 16_777_215] {
            #expect(ShaderSeed.whole(seed) == Float(seed))
        }
        // Past 24 bits, and below 0: every bit counts, so seeds that share
        // their low 24 bits are different seeds, and the answer is still a
        // whole number under 2^24.
        var seen = Set<Float>()
        let far = [16_777_216, 16_777_217, 33_554_432, 1 << 40, (1 << 40) + (1 << 24), Int.max, -1, -2, Int.min]
        for seed in far {
            let whole = ShaderSeed.whole(seed)
            #expect(whole >= 0 && whole < 16_777_216 && whole == whole.rounded(), "seed \(seed) is \(whole)")
            seen.insert(whole)
        }
        #expect(seen.count == far.count, "\(seen.count) different seeds of \(far.count)")
        #expect(ShaderSeed.whole(16_777_216) != 0, "the seed 2^24 is not the seed 0")
    }

    @Test func aFieldsAgeStaysAWholeNumberThatChangesEveryFrame() {
        for age in [0, 1, 2, 262_144, 16_777_215] {
            #expect(ShaderSeed.age(age) == Float(age))
        }
        #expect(ShaderSeed.age(-3) == 0)
        // Past 2^24 frames a float no longer holds the count. What is sent
        // still steps by one each frame, keeps the count's parity, and never
        // reads 0 (a kernel takes 0 for its first frame).
        for start in [16_777_216, 16_777_217, 25_165_823, 100_000_000, 1 << 40] {
            for age in start ..< start + 4 {
                let sent = ShaderSeed.age(age), next = ShaderSeed.age(age + 1)
                #expect(sent >= 8_388_608 && sent < 16_777_216 && sent == sent.rounded(), "age \(age) is \(sent)")
                #expect(Int(sent) % 2 == age % 2, "age \(age) keeps its parity")
                #expect(next != sent, "ages \(age) and \(age + 1) are sent apart")
            }
        }
    }
}
