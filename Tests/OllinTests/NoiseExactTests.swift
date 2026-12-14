import Testing
import Foundation
@testable import Ollin

/// The flow has no still patches where `noise` sits on its clamp, and it is
/// the slope of the field under the clamp, number for number where the two
/// were the same. Pure math, no GPU.
@Suite
struct FlowFieldTests {

    private static func points(_ count: Int, seed: UInt64, span: Double = 60) -> [(Double, Double, Double)] {
        var rng = SplitMix64(seed: seed)
        return (0 ..< count).map { _ in
            (Double.random(in: -span ..< span, using: &rng),
             Double.random(in: -span ..< span, using: &rng),
             Double.random(in: -span ..< span, using: &rng))
        }
    }

    /// `noise` sits flat on an end of its range over a few points in a
    /// hundred, and its own slope is zero there. The flow is made from the
    /// field under that clamp, so no patch of it stands still: every sampled
    /// point on the clamp has a direction. (The flow still rests where that
    /// field is level, at single points and along the odd short line through
    /// a cell, on the clamp or off it; a sample of the plane does not land
    /// on one.)
    @Test func theFlowHasADirectionWhereNoiseSitsOnItsClamp() {
        let fields = NoiseFields(seed: 7)
        var onTheClamp = 0, still = 0
        for (x, y, _) in Self.points(200_000, seed: 3) {
            let value = fields.noise(x, y)
            let flow = fields.curlNoise(x, y)
            if value == 0 || value == 1 {
                onTheClamp += 1
                #expect(flow.x != 0 || flow.y != 0, "the flow stands still at (\(x), \(y))")
            }
            if flow.x == 0 && flow.y == 0 { still += 1 }
        }
        #expect(onTheClamp > 4_000, "about four points in a hundred sit on the clamp; \(onTheClamp) of 200,000 did")
        #expect(still == 0, "\(still) of 200,000 points had no flow")
    }

    /// The same in space, on a sample: of the readings of the three copies
    /// the 3D flow takes that sit on the clamp, none is level, since each
    /// slope is taken under the clamp (the clamped field itself is level
    /// there in every direction). A copy can still be level at a single
    /// point under the clamp, the top of a peak past the end of the range,
    /// and the flow can rest where its copies cancel; a sample lands on
    /// neither. Which of a copy's slopes the flow takes, and the flow itself
    /// on the clamp and off it, are held by `CurlNoiseTests`.
    @Test func inSpaceTheSampledCopiesSlopeOnTheClamp() {
        let fields = NoiseFields(seed: 7)
        var onTheClamp = 0
        for (x, y, z) in Self.points(40_000, seed: 5) {
            let copies = [(x, y, z), (x + 31.4, y - 47.2, z + 12.9), (x - 71.1, y + 23.6, z - 58.3)]
            for (cx, cy, cz) in copies {
                let value = fields.noise(cx, cy, cz)
                guard value == 0 || value == 1 else { continue }
                onTheClamp += 1
                let slope = fields.perlin.gradient(cx, cy, cz)
                #expect(slope != .zero, "a copy has no slope at (\(cx), \(cy), \(cz))")
            }
        }
        #expect(onTheClamp > 1_000, "\(onTheClamp) samples sat on the clamp")
    }

    /// The closed-form slope is the slope of `noise(clamped: false)`.
    @Test func theSlopeIsTheSlopeOfTheFieldUnderTheClamp() {
        let fields = NoiseFields(seed: 11)
        let h = 1e-5
        for (x, y, z) in Self.points(3_000, seed: 9, span: 20) {
            let plane = fields.perlin.gradient(x, y)
            let dx = (fields.noise(x + h, y, clamped: false) - fields.noise(x - h, y, clamped: false)) / (2 * h)
            let dy = (fields.noise(x, y + h, clamped: false) - fields.noise(x, y - h, clamped: false)) / (2 * h)
            #expect(abs(plane.x - dx) < 1e-6 && abs(plane.y - dy) < 1e-6, "plane slope at (\(x), \(y))")

            let space = fields.perlin.gradient(x, y, z)
            let sx = (fields.noise(x + h, y, z, clamped: false) - fields.noise(x - h, y, z, clamped: false)) / (2 * h)
            let sy = (fields.noise(x, y + h, z, clamped: false) - fields.noise(x, y - h, z, clamped: false)) / (2 * h)
            let sz = (fields.noise(x, y, z + h, clamped: false) - fields.noise(x, y, z - h, clamped: false)) / (2 * h)
            #expect(abs(space.x - sx) < 1e-6 && abs(space.y - sy) < 1e-6 && abs(space.z - sz) < 1e-6,
                    "space slope at (\(x), \(y), \(z))")
        }
    }

    /// The flow's own numbers, to the bit, for seed 7 at points where every
    /// copy of the field is inside its range. The walk, the table of
    /// directions, and the slope's arithmetic all show here: a change to any
    /// of them moves these.
    @Test func theFlowKeepsItsNumbersAwayFromTheClamp() {
        let fields = NoiseFields(seed: 7)
        let points: [(Double, Double, Double)] = [(0.37, 1.91, 0.4), (12.2, 3.9, 7.7), (41.7, 0.03, 2.2),
                                                  (100.01, 250.5, 77.3), (3.3, 4.6, 0.9), (17.125, 2.875, 30.5)]
        let planeX: [UInt64] = [0x3fe65eafb69b47af, 0x3ff2726e77fbe6c7, 0x3fc7e90c9bafdd8b,
                                0xbfd99913d68efd9a, 0xbff09312461ca7a8, 0xbfd36c3ee8000000]
        let planeY: [UInt64] = [0xbff0ab65444801e9, 0xbf883c148bdbcbc2, 0xbfd9a5f6e0c59852,
                                0x3f4816418ae4e58a, 0xbfcaf816cba03138, 0x3fecf5fcee000000]
        let spaceX: [UInt64] = [0xbfe6fb8f7811f5ae, 0x3fc63f7f183afe08, 0x3ff4eb4472d246e6,
                                0xbfe71d7bf49588ac, 0x3fe119081192cd7a, 0x3ff9b6f3428cfc13]
        let spaceY: [UInt64] = [0xbfe309532a3a8e08, 0xbfe509b73e88f4fc, 0x3fda86784a7d6e84,
                                0xbfd703006bc2148a, 0x3fd60ffe00259e00, 0x3ff9919701353100]
        let spaceZ: [UInt64] = [0xbfeb381b6adbab7a, 0xbff29a64e409ba2e, 0x3fd3850d649ee918,
                                0xbfe7e2276e9ebd1b, 0xbfe63a9c0b5c83bc, 0xbfc1ee41cf345d28]
        for (i, (x, y, z)) in points.enumerated() {
            let inside = fields.noise(x, y, clamped: false)
            #expect(inside > 0 && inside < 1, "the plane point \(i) must be off the clamp")
            let flow = fields.curlNoise(x, y)
            #expect(flow.x.bitPattern == planeX[i] && flow.y.bitPattern == planeY[i], "plane flow at point \(i)")

            let copies = [fields.noise(x, y, z, clamped: false),
                          fields.noise(x + 31.4, y - 47.2, z + 12.9, clamped: false),
                          fields.noise(x - 71.1, y + 23.6, z - 58.3, clamped: false)]
            #expect(copies.allSatisfy { $0 > 0 && $0 < 1 }, "every copy at point \(i) must be off the clamp")
            let swirl = fields.curlNoise(x, y, z)
            #expect(swirl.x.bitPattern == spaceX[i] && swirl.y.bitPattern == spaceY[i]
                    && swirl.z.bitPattern == spaceZ[i], "space flow at point \(i)")
        }
    }
}

/// The cell noise finds the true nearest and second-nearest feature points,
/// and every cell holds a point of its own. Pure math, no GPU.
@Suite
struct WorleyExactTests {

    /// The nearest and second-nearest by reading every cell within `reach`
    /// of the sample's own, with the arithmetic the search itself uses.
    /// `whole` turns a floored coordinate into its cell.
    static func everyCell(_ worley: WorleyNoise, _ x: Double, _ y: Double, _ z: Double?,
                          jitter: Double, reach: Int,
                          whole: (Double) -> Int = PerlinNoise.wholeCell) -> (Double, Double) {
        let xi = floor(x), yi = floor(y), zi = floor(z ?? 0)
        let fx = x - xi, fy = y - yi, fz = (z ?? 0) - zi
        let cx = whole(xi), cy = whole(yi), cz = whole(zi)
        var f1 = Double.infinity, f2 = Double.infinity
        let depth = z == nil ? 0 ... 0 : -reach ... reach
        for dz in depth {
            for dy in -reach ... reach {
                for dx in -reach ... reach {
                    let h = worley.cellHash(cx + dx, cy + dy, z == nil ? 0 : cz + dz)
                    let px = Double(dx) + worley.point01(h, 0, jitter) - fx
                    let py = Double(dy) + worley.point01(h, 1, jitter) - fy
                    var d = px * px + py * py
                    if z != nil {
                        let pz = Double(dz) + worley.point01(h, 2, jitter) - fz
                        d = px * px + py * py + pz * pz
                    }
                    if d < f1 { f2 = f1; f1 = d } else if d < f2 { f2 = d }
                }
            }
        }
        return (f1.squareRoot(), f2.squareRoot())
    }

    private static func points(_ count: Int, seed: UInt64) -> [(Double, Double, Double)] {
        var rng = SplitMix64(seed: seed)
        var out: [(Double, Double, Double)] = (0 ..< count).map { _ in
            (Double.random(in: -40 ..< 40, using: &rng),
             Double.random(in: -40 ..< 40, using: &rng),
             Double.random(in: -40 ..< 40, using: &rng))
        }
        out += [(0, 0, 0), (1, 2, 3), (-4, 0.5, 7), (0.5, -9, 0.25), (-0.0, 3.25, 1), (2.999999, 5.000001, -1),
                (1.0e9 + 0.25, -3.0e8 - 0.75, 4.0e7 + 0.5)]
        return out
    }

    /// In the plane: the search against every cell within three, by `==`. The
    /// same points are read through the 3x3 alone, to say how many of them a
    /// search that stops there gets wrong.
    @Test func theSearchInThePlaneIsExact() {
        let worley = WorleyNoise(seed: 7)
        var threeAloneDiffers = 0
        for jitter in [1, 0.75, 0.5, 0.2, 0] {
            for (x, y, _) in Self.points(60_000, seed: 21) {
                let found = worley.distances(x, y, jitter: jitter)
                let truth = Self.everyCell(worley, x, y, nil, jitter: jitter, reach: 3)
                #expect(found.0 == truth.0 && found.1 == truth.1,
                        "at (\(x), \(y)) jitter \(jitter): \(found) against \(truth)")
                if jitter == 1, Self.everyCell(worley, x, y, nil, jitter: jitter, reach: 1) != truth {
                    threeAloneDiffers += 1
                }
            }
        }
        #expect(threeAloneDiffers > 0, "the points must include one a search of the 3x3 alone gets wrong")

        // The nearest point itself two cells away, and a second-nearest two
        // cells away at a jitter under 1: both rarer than a random sample
        // finds, so one of each is named.
        let nearest = (3.0, 1531.5)
        let truth = Self.everyCell(worley, nearest.0, nearest.1, nil, jitter: 1, reach: 3)
        #expect(Self.everyCell(worley, nearest.0, nearest.1, nil, jitter: 1, reach: 1).0 > truth.0,
                "the 3x3 alone must miss the nearest at \(nearest)")
        #expect(worley.distances(nearest.0, nearest.1, jitter: 1) == truth)
        let tighter = (502.0, 1619.0)
        let tighterTruth = Self.everyCell(worley, tighter.0, tighter.1, nil, jitter: 0.75, reach: 3)
        #expect(Self.everyCell(worley, tighter.0, tighter.1, nil, jitter: 0.75, reach: 1).1 > tighterTruth.1,
                "the 3x3 alone must miss the second-nearest at \(tighter) at jitter 0.75")
        #expect(worley.distances(tighter.0, tighter.1, jitter: 0.75) == tighterTruth)
    }

    /// In space: the search against every cell within two (the widest a
    /// second-nearest can sit), and a smaller set against every cell within
    /// three. A second-nearest two cells away is rarer here than in the
    /// plane, about one sample in 30,000, so three found by a search of forty
    /// million are named, and one more where the nearest itself is.
    @Test func theSearchInSpaceIsExact() {
        let worley = WorleyNoise(seed: 7)
        for jitter in [1, 0.5, 0] {
            for (x, y, z) in Self.points(12_000, seed: 23) {
                let found = worley.distances(x, y, z, jitter: jitter)
                let truth = Self.everyCell(worley, x, y, z, jitter: jitter, reach: 2)
                #expect(found.0 == truth.0 && found.1 == truth.1,
                        "at (\(x), \(y), \(z)) jitter \(jitter): \(found) against \(truth)")
            }
        }
        let twoCellsAway: [(Double, Double, Double)] = [
            (58.13320923194528, 16.023210860274656, 25.993276269043612),
            (44.27343675713277, 39.995931132986904, 6.525487021865451),
            (36.77022452060494, 5.995597406070579, 57.465814706164785)]
        for (x, y, z) in twoCellsAway {
            let found = worley.distances(x, y, z, jitter: 1)
            let truth = Self.everyCell(worley, x, y, z, jitter: 1, reach: 3)
            #expect(Self.everyCell(worley, x, y, z, jitter: 1, reach: 1).1 > truth.1,
                    "the 3x3x3 alone must miss the second-nearest at (\(x), \(y), \(z))")
            #expect(found.0 == truth.0 && found.1 == truth.1, "at (\(x), \(y), \(z)): \(found) against \(truth)")
        }
        let nearest = (3.0, 68.5, 45.5)
        let nearestTruth = Self.everyCell(worley, nearest.0, nearest.1, nearest.2, jitter: 1, reach: 3)
        #expect(Self.everyCell(worley, nearest.0, nearest.1, nearest.2, jitter: 1, reach: 1).0 > nearestTruth.0,
                "the 3x3x3 alone must miss the nearest at \(nearest)")
        #expect(worley.distances(nearest.0, nearest.1, nearest.2, jitter: 1) == nearestTruth)
        for (x, y, z) in Self.points(1_500, seed: 25) {
            let found = worley.distances(x, y, z, jitter: 1)
            let truth = Self.everyCell(worley, x, y, z, jitter: 1, reach: 3)
            #expect(found.0 == truth.0 && found.1 == truth.1, "at (\(x), \(y), \(z)) against three cells out")
        }
    }

    /// A cell and its mirror images hold keys of their own. The mix after
    /// the key is one to one, so two cells share a hash exactly when they
    /// share a key, and a shared key is a shared point: every cell of a
    /// window against every other.
    @Test func noTwoCellsShareAKey() {
        let worley = WorleyNoise(seed: 7)
        var plane = Set<UInt64>()
        for cy in -160 ..< 160 { for cx in -160 ..< 160 { plane.insert(worley.cellHash(cx, cy, 0)) } }
        #expect(plane.count == 320 * 320, "\(320 * 320 - plane.count) cells of the plane share a key")
        var space = Set<UInt64>()
        for cz in -24 ..< 24 { for cy in -24 ..< 24 { for cx in -24 ..< 24 { space.insert(worley.cellHash(cx, cy, cz)) } } }
        #expect(space.count == 48 * 48 * 48, "\(48 * 48 * 48 - space.count) cells of the volume share a key")
    }

    /// The reading at a cell's center against the reading at the center of
    /// the cell opposite it through the origin. With each cell holding its
    /// own point the two agree only by chance.
    @Test func oppositeCellsReadDifferently() {
        let fields = NoiseFields(seed: 7)
        var same = 0, pairs = 0
        for cy in 1 ..< 120 {
            for cx in 1 ..< 120 {
                pairs += 1
                let here = fields.worley(Double(cx) + 0.5, Double(cy) + 0.5)
                let there = fields.worley(-Double(cx) + 0.5, -Double(cy) + 0.5)
                if here == there { same += 1 }
            }
        }
        #expect(same == 0, "\(same) of \(pairs) opposite cells read the same distance")
    }

    /// A cell's point is placed without a division, and sits where the
    /// division puts it: every value the 21 bits of an axis take, bit for bit,
    /// and each axis reading its own 21 bits of the hash.
    @Test func aPointSitsWhereTheDivisionPutsIt() {
        var wrong = 0
        var first: UInt64?
        for bits in UInt64(0) ... 0x1F_FFFF {
            let divided = Double(bits) / Double(0x1F_FFFF)
            if WorleyNoise.unit(bits).bitPattern != divided.bitPattern {
                wrong += 1
                if first == nil { first = bits }
            }
        }
        #expect(wrong == 0, "\(wrong) of 2,097,152 values differ, the first \(first ?? 0)")

        let worley = WorleyNoise(seed: 7)
        let samples: [UInt64] = [0, 1, 0x7FF, 0x800, 0x801, 0x12_3456, 0x1F_FFFE, 0x1F_FFFF]
        for bits in samples {
            for axis in 0 ..< 3 {
                let others: UInt64 = ~(0x1F_FFFF << (21 * UInt64(axis)))
                let hash = (bits << (21 * UInt64(axis))) | (0xA5A5_A5A5_A5A5_A5A5 & others)
                let divided = 0.5 + (Double(bits) / Double(0x1F_FFFF) - 0.5) * 0.75
                #expect(worley.point01(hash, axis, 0.75).bitPattern == divided.bitPattern, "bits \(bits) on axis \(axis)")
            }
        }
    }

    /// Cells with no negative coordinate keep the points they had, so a
    /// reading in a cell numbered two or more on every axis, which no search
    /// reaches a negative cell from, is the number it was wherever the 3x3
    /// search was right: recorded from the build before the search was exact.
    @Test func theReadingsAwayFromTheAxesKeepTheirNumbers() {
        let fields = NoiseFields(seed: 7)
        let points: [(Double, Double, Double)] = [(2.37, 3.91, 4.4), (13.25, 7.5, 12.125), (41.7, 2.03, 2.2),
                                                  (100.01, 250.5, 77.3), (5.5, 6.25, 9.75), (17.125, 2.875, 30.5)]
        let plane: [UInt64] = [0x3fdd5aa2411f28ca, 0x3fdd2ae43787ea7c, 0x3fe0fbdc3059bf44,
                               0x3fc55664a9374ef7, 0x3fe31adfe4acb9b4, 0x3fd7dab5a00f813d]
        let planeSecond: [UInt64] = [0x3fdded7168893424, 0x3fe0a0213a98acc2, 0x3fe683a392e78a0d,
                                     0x3fe9800d87a57343, 0x3fec5a6eb5f08313, 0x3fe7c9f9d154da3f]
        let planeHalf: [UInt64] = [0x3fc5bdb79e564268, 0x3fca5941166f5528, 0x3fb7f92b5bccab38,
                                   0x3fdafdc888eab588, 0x3fdecc16f8279c6b, 0x3fb00d73c6df56c8]
        let space: [UInt64] = [0x3fd3faa537d8f1a5, 0x3fe4268d07820357, 0x3fe1b0ce60ad049b,
                               0x3fd87e0668416443, 0x3fe2a7dad6719a86, 0x3fd5629ad2ebf7dc]
        let spaceSecond: [UInt64] = [0x3fe2360a30f879c4, 0x3fe4f968e83de6c4, 0x3fe296480f29b2ec,
                                     0x3fd9fde3b20badf4, 0x3fe44ec47c6824dd, 0x3fde8454ba929ee9]
        let spaceHalf: [UInt64] = [0x3faca45e0e8cde80, 0x3f95b15092c05a60, 0x3fba0e849b1ab638,
                                   0x3f9dd218f70d1d90, 0x3fc67fc4024456ec, 0x3fc3e432c0795c8c]
        for (i, (x, y, z)) in points.enumerated() {
            #expect(fields.worley(x, y).bitPattern == plane[i], "plane, nearest, point \(i)")
            #expect(fields.worley(x, y, feature: .second).bitPattern == planeSecond[i], "plane, second, point \(i)")
            #expect(fields.worley(x, y, feature: .border, jitter: 0.5).bitPattern == planeHalf[i],
                    "plane, border at half jitter, point \(i)")
            #expect(fields.worley(x, y, z).bitPattern == space[i], "space, nearest, point \(i)")
            #expect(fields.worley(x, y, z, feature: .second).bitPattern == spaceSecond[i], "space, second, point \(i)")
            #expect(fields.worley(x, y, z, feature: .border, jitter: 0.5).bitPattern == spaceHalf[i],
                    "space, border at half jitter, point \(i)")
        }
    }
}
