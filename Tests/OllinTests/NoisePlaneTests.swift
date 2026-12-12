import Testing
import Foundation
@testable import Ollin

/// The gradient noise in a plane is the 3D field at z = 0, and the 3D field
/// is the reference construction, number for number. The plane walks four
/// corners where the cube walks eight, and the corner gradients come from a
/// table decoded once, so these pin that neither shortcut moved a value.
/// Pure math, no GPU.
@Suite
struct NoisePlaneTests {

    /// The reference corner pull: the hash's low four bits pick one of the
    /// twelve cube-edge directions (four of them twice) and dot it with the
    /// offset. Written from the bit selection, not from the field's table.
    private static func edgePull(_ hash: Int, _ x: Double, _ y: Double, _ z: Double) -> Double {
        let h = hash & 15
        let u = h < 8 ? x : y
        let v = h < 4 ? y : (h == 12 || h == 14 ? x : z)
        return ((h & 1) == 0 ? u : -u) + ((h & 2) == 0 ? v : -v)
    }

    private static func fade(_ t: Double) -> Double { t * t * t * (t * (t * 6 - 15) + 10) }
    private static func blend(_ t: Double, _ a: Double, _ b: Double) -> Double { a + t * (b - a) }

    /// The reference field: eight corners, three blends, the contrast gain of 2.
    private static func reference(_ perm: [Int], _ x: Double, _ y: Double, _ z: Double) -> Double {
        let xi = Int(floor(x)) & 255, yi = Int(floor(y)) & 255, zi = Int(floor(z)) & 255
        let xf = x - floor(x), yf = y - floor(y), zf = z - floor(z)
        let u = fade(xf), v = fade(yf), w = fade(zf)
        let a = perm[xi] + yi, aa = perm[a] + zi, ab = perm[a + 1] + zi
        let b = perm[xi + 1] + yi, ba = perm[b] + zi, bb = perm[b + 1] + zi
        let lower = blend(v,
            blend(u, edgePull(perm[aa], xf, yf, zf), edgePull(perm[ba], xf - 1, yf, zf)),
            blend(u, edgePull(perm[ab], xf, yf - 1, zf), edgePull(perm[bb], xf - 1, yf - 1, zf)))
        let upper = blend(v,
            blend(u, edgePull(perm[aa + 1], xf, yf, zf - 1), edgePull(perm[ba + 1], xf - 1, yf, zf - 1)),
            blend(u, edgePull(perm[ab + 1], xf, yf - 1, zf - 1), edgePull(perm[bb + 1], xf - 1, yf - 1, zf - 1)))
        return blend(w, lower, upper) * 2
    }

    /// Sample points that land in every part of a cell, in cells on both
    /// sides of zero, and exactly on lattice lines.
    private static func points(_ count: Int, seed: UInt64) -> [(Double, Double, Double)] {
        var rng = SplitMix64(seed: seed)
        var out: [(Double, Double, Double)] = (0 ..< count).map { _ in
            (Double.random(in: -300 ..< 300, using: &rng),
             Double.random(in: -300 ..< 300, using: &rng),
             Double.random(in: -300 ..< 300, using: &rng))
        }
        out += [(0, 0, 0), (1, 2, 3), (-4, 0.5, 7), (0.5, -9, 0.25), (255.5, 256, -256.75), (-0.0, 3.25, 1)]
        return out
    }

    @Test func theFieldIsTheReferenceConstruction() {
        for seed in [0, 7, 99_999] as [UInt64] {
            let perlin = PerlinNoise(seed: seed)
            let perm = PerlinNoise.permutation(seed: seed)
            for (x, y, z) in Self.points(4_000, seed: seed &+ 1) {
                #expect(perlin.unclampedSignedValue(x, y, z) == Self.reference(perm, x, y, z),
                        "seed \(seed) at (\(x), \(y), \(z))")
            }
        }
    }

    @Test func thePlaneIsTheFieldAtZeroDepth() {
        for seed in [0, 7, 99_999] as [UInt64] {
            let perlin = PerlinNoise(seed: seed)
            for (x, y, _) in Self.points(4_000, seed: seed &+ 2) {
                #expect(perlin.unclampedSignedValue(x, y) == perlin.unclampedSignedValue(x, y, 0))
                #expect(perlin.signedValue(x, y) == perlin.signedValue(x, y, 0))
                #expect(perlin.value(x, y) == perlin.value(x, y, 0))
            }
        }
    }

    @Test func thePlaneSlopeIsTheFieldSlopeAtZeroDepth() {
        for seed in [0, 7, 99_999] as [UInt64] {
            let perlin = PerlinNoise(seed: seed)
            for (x, y, _) in Self.points(4_000, seed: seed &+ 3) {
                let plane = perlin.valueAndGradient(x, y)
                let field = perlin.valueAndGradient(x, y, 0)
                #expect(plane.value == field.value)
                #expect(plane.gradient.x == field.gradient.x)
                #expect(plane.gradient.y == field.gradient.y)
            }
        }
    }

    @Test func everyPlaneCallReadsTheFieldAtZeroDepth() {
        let fields = NoiseFields(seed: 7)
        for (x, y, _) in Self.points(600, seed: 11) {
            let sx = x * 0.01, sy = y * 0.01
            #expect(fields.noise(sx, sy) == fields.noise(sx, sy, 0))
            #expect(fields.signedNoise(sx, sy) == fields.signedNoise(sx, sy, 0))
            #expect(fields.noise(sx, sy, clamped: false) == fields.noise(sx, sy, 0, clamped: false))
            #expect(fields.signedNoise(sx, sy, clamped: false) == fields.signedNoise(sx, sy, 0, clamped: false))
            #expect(fields.fbm(sx, sy) == fields.fbm(sx, sy, 0))
            #expect(fields.turbulence(sx, sy) == fields.turbulence(sx, sy, 0))
            #expect(fields.ridgedFbm(sx, sy) == fields.ridgedFbm(sx, sy, 0))
            let flow = fields.curlNoise(sx, sy)
            let slope = fields.perlin.valueAndGradient(sx, sy, 0).gradient
            #expect(flow.x == slope.y && flow.y == -slope.x)
        }
    }

    @Test func noWarpIsThePlainLayers() {
        let fields = NoiseFields(seed: 7)
        for (x, y, _) in Self.points(200, seed: 13) {
            let sx = x * 0.01, sy = y * 0.01
            #expect(fields.warpedFbm(sx, sy, warp: 0) == fields.fbm(sx, sy))
            #expect(fields.warpedFbm(sx, sy, warp: 0, octaves: 6, gain: 0.4)
                == fields.fbm(sx, sy, octaves: 6, gain: 0.4))
            #expect(fields.warpedFbm(sx, sy, warp: 0, loop: 0.3) == fields.fbm(sx, sy, loop: 0.3))
        }
    }

    /// The simplex field written out the long way: the corner hash through
    /// the table three (or four) times, its gradient by a division into the
    /// twelve edge directions, every read checked.
    private static let edges: [SIMD3<Double>] = [
        .init(1, 1, 0), .init(-1, 1, 0), .init(1, -1, 0), .init(-1, -1, 0),
        .init(1, 0, 1), .init(-1, 0, 1), .init(1, 0, -1), .init(-1, 0, -1),
        .init(0, 1, 1), .init(0, -1, 1), .init(0, 1, -1), .init(0, -1, -1),
    ]
    private static func kernel(_ x: Double, _ y: Double, _ z: Double, _ hash: Int) -> Double {
        var t = 0.5 - x * x - y * y - z * z
        if t < 0 { return 0 }
        t *= t
        let g = edges[hash % 12]
        return t * t * (g.x * x + g.y * y + g.z * z)
    }
    private static func kernel(_ x: Double, _ y: Double, _ hash: Int) -> Double {
        var t = 0.5 - x * x - y * y
        if t < 0 { return 0 }
        t *= t
        let g = edges[hash % 12]
        return t * t * (g.x * x + g.y * y)
    }
    private static func simplexReference(_ perm: [Int], _ x: Double, _ y: Double) -> Double {
        let f2 = 0.5 * (3.0.squareRoot() - 1), g2 = (3 - 3.0.squareRoot()) / 6
        let s = (x + y) * f2
        let i = floor(x + s), j = floor(y + s)
        let t = (i + j) * g2
        let x0 = x - (i - t), y0 = y - (j - t)
        let i1 = x0 > y0 ? 1 : 0, j1 = 1 - i1
        let x1 = x0 - Double(i1) + g2, y1 = y0 - Double(j1) + g2
        let x2 = x0 - 1 + 2 * g2, y2 = y0 - 1 + 2 * g2
        let ii = Int(i) & 255, jj = Int(j) & 255
        var n = kernel(x0, y0, perm[ii + perm[jj]])
        n += kernel(x1, y1, perm[ii + i1 + perm[jj + j1]])
        n += kernel(x2, y2, perm[ii + 1 + perm[jj + 1]])
        return max(-1, min(1, n * 81.3))
    }
    private static func simplexReference(_ perm: [Int], _ x: Double, _ y: Double, _ z: Double) -> Double {
        let f3 = 1.0 / 3, g3 = 1.0 / 6
        let s = (x + y + z) * f3
        let i = floor(x + s), j = floor(y + s), k = floor(z + s)
        let t = (i + j + k) * g3
        let x0 = x - (i - t), y0 = y - (j - t), z0 = z - (k - t)
        let first: (Int, Int, Int), second: (Int, Int, Int)
        if x0 >= y0 {
            if y0 >= z0 { (first, second) = ((1, 0, 0), (1, 1, 0)) }
            else if x0 >= z0 { (first, second) = ((1, 0, 0), (1, 0, 1)) }
            else { (first, second) = ((0, 0, 1), (1, 0, 1)) }
        } else {
            if y0 < z0 { (first, second) = ((0, 0, 1), (0, 1, 1)) }
            else if x0 < z0 { (first, second) = ((0, 1, 0), (0, 1, 1)) }
            else { (first, second) = ((0, 1, 0), (1, 1, 0)) }
        }
        let x1 = x0 - Double(first.0) + g3, y1 = y0 - Double(first.1) + g3, z1 = z0 - Double(first.2) + g3
        let x2 = x0 - Double(second.0) + 2 * g3, y2 = y0 - Double(second.1) + 2 * g3, z2 = z0 - Double(second.2) + 2 * g3
        let x3 = x0 - 1 + 3 * g3, y3 = y0 - 1 + 3 * g3, z3 = z0 - 1 + 3 * g3
        let ii = Int(i) & 255, jj = Int(j) & 255, kk = Int(k) & 255
        var n = kernel(x0, y0, z0, perm[ii + perm[jj + perm[kk]]])
        n += kernel(x1, y1, z1, perm[ii + first.0 + perm[jj + first.1 + perm[kk + first.2]]])
        n += kernel(x2, y2, z2, perm[ii + second.0 + perm[jj + second.1 + perm[kk + second.2]]])
        n += kernel(x3, y3, z3, perm[ii + 1 + perm[jj + 1 + perm[kk + 1]]])
        return max(-1, min(1, n * 87.7))
    }

    @Test func theSimplexFieldIsTheReferenceConstruction() {
        for seed in [0, 7, 99_999] as [UInt64] {
            let simplex = SimplexNoise(seed: seed)
            let perm = PerlinNoise.permutation(seed: seed)
            for (x, y, z) in Self.points(3_000, seed: seed &+ 5) {
                let sx = x * 0.07, sy = y * 0.07, sz = z * 0.07
                #expect(simplex.signedValue(sx, sy) == Self.simplexReference(perm, sx, sy),
                        "seed \(seed) at (\(sx), \(sy))")
                #expect(simplex.signedValue(sx, sy, sz) == Self.simplexReference(perm, sx, sy, sz),
                        "seed \(seed) at (\(sx), \(sy), \(sz))")
            }
        }
    }

    @Test func theLineAndTheLoopingFieldsReturnTheirRecordedNumbers() {
        // The line and the looping forms (the 4D and 5D lattices) walk the
        // same shuffled table. These are the numbers seed 7 gave when every
        // walk read a table of its own with checked reads, bit for bit.
        let fields = NoiseFields(seed: 7)
        let points: [(Double, Double, Double)] = [(0.37, 1.91, 0.4), (-3.25, 7.5, 12.125), (41.7, -0.03, 2.2),
                                                  (100.01, 250.5, -77.3), (0, 0, 0), (1.0e6 + 0.3, -2.0e5 - 0.7, 3.5)]
        let line: [UInt64] = [0x3fe34bad051e5c68, 0x3fe4b00000000000, 0x3fe461a60d4562e8,
                              0x3fe051ffc3d9c0af, 0x3fe0000000000000, 0x3fe461a60d4351ad]
        let loop1: [UInt64] = [0x3fecd668bc838ff2, 0x3fd201229d16814a, 0x3fd0734c0cd98e8a,
                               0x3fdaa3724c8fd8bd, 0x3ff0000000000000, 0x3fd99b42de30c646]
        let loop2: [UInt64] = [0x3fec0555194c5e38, 0x3fc17927951a2976, 0x3fc61881f035b052,
                               0x3fe9c72e0e543fdd, 0x3fe1dfca7a18699c, 0x3fe1e595ea76fd99]
        let loop3: [UInt64] = [0x3fd259457324c0fe, 0x3fcce941d8c6608a, 0x3fce700c451ff3a6,
                               0x3fe2e503a7a2365c, 0x3fcf1f9ab2bde022, 0x3fe3a6c43baedd29]
        let layered: [UInt64] = [0x3fe34ef37b867ddd, 0x3fd5cffbedb31d77, 0x3fd28e91bf818357,
                                 0x3fe6bb67816820ed, 0x3fda1a3b31cec807, 0x3fde33ff7cd9074f]
        for (i, p) in points.enumerated() {
            #expect(fields.noise(p.0).bitPattern == line[i], "the line at \(p.0)")
            #expect(fields.noise(p.0, loop: 0.3).bitPattern == loop1[i], "a looping line at \(p.0)")
            #expect(fields.noise(p.0, p.1, loop: 0.3).bitPattern == loop2[i], "a looping plane at \(p)")
            #expect(fields.noise(p.0, p.1, p.2, loop: 0.3).bitPattern == loop3[i], "a looping space at \(p)")
            #expect(fields.fbm(p.0, p.1, loop: 0.3).bitPattern == layered[i], "looping layers at \(p)")
        }
        // And a reseed moves them.
        var other = fields
        other.reseed(8)
        #expect(other.noise(0.37, 0.91, loop: 0.3) != fields.noise(0.37, 0.91, loop: 0.3))
        #expect(other.noise(0.37, 0.91, 0.4, loop: 0.3) != fields.noise(0.37, 0.91, 0.4, loop: 0.3))
        #expect(other.noise(0.37) != fields.noise(0.37))
        #expect(other.simplexNoise(0.37, 0.91) != fields.simplexNoise(0.37, 0.91))
    }

    @Test func theSimplexFieldSharesTheSeedsShuffle() {
        // One object of tables per seed, read by both fields, and nothing
        // else for a copy of the value to count: one reference and the cell
        // field's seed. A second stored table is a slower bare call.
        var shared = NoiseFields(seed: 42)
        #expect(shared.simplex.tables === shared.perlin.tables)
        #expect(MemoryLayout<NoiseFields>.size == 2 * MemoryLayout<UInt64>.size)
        let before = shared.perlin.tables
        shared.reseed(43)
        #expect(shared.perlin.tables !== before, "a reseed builds new tables and leaves a copy's alone")
        #expect(shared.simplex.tables === shared.perlin.tables)
        // A field built on its own reads the same numbers as the pair a
        // sketch holds.
        let fields = NoiseFields(seed: 42)
        let alone = SimplexNoise(seed: UInt64(bitPattern: Int64(42)))
        for (x, y, z) in Self.points(300, seed: 17) {
            #expect(fields.signedSimplexNoise(x * 0.1, y * 0.1) == alone.signedValue(x * 0.1, y * 0.1))
            #expect(fields.signedSimplexNoise(x * 0.1, y * 0.1, z * 0.1)
                == alone.signedValue(x * 0.1, y * 0.1, z * 0.1))
        }
    }
}
