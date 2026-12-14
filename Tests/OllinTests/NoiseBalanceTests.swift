import Testing
import Foundation
@testable import Ollin

/// The gradient noise slopes alike along every axis, and a layered sum is
/// not held to one number at the whole-number points. Pure math, no GPU.
@Suite
struct NoiseBalanceTests {

    // MARK: The gradient set

    /// The table's 256 values name the twelve edge directions of a cube and
    /// nothing else: 21 values each, with the four left over going to the
    /// four edges that lie flat in the plane, so x and y count the same.
    @Test func theGradientSetIsTheTwelveEdges() {
        var counts: [SIMD3<Double>: Int] = [:]
        for hash in 0 ..< 256 { counts[NoiseTables.gradient(of: hash), default: 0] += 1 }
        #expect(counts.count == 12)
        var energy = SIMD3<Double>.zero
        for (edge, count) in counts {
            let parts = [edge.x, edge.y, edge.z]
            #expect(parts.filter { $0 == 0 }.count == 1 && parts.filter { abs($0) == 1 }.count == 2,
                    "\(edge) is not an edge direction")
            #expect(count == (edge.z == 0 ? 22 : 21), "\(edge) is named by \(count) values")
            energy += edge * edge * Double(count)
        }
        #expect(energy == SIMD3(172, 172, 168))
    }

    /// A shuffle of `0...255` written out by hand, drawn from `rng`.
    private static func shuffle(_ rng: inout SplitMix64) -> [Int] {
        var values = Array(0 ... 255)
        var last = 255
        while last > 0 {
            values.swapAt(last, Int(rng.next() % UInt64(last + 1)))
            last -= 1
        }
        return values
    }

    /// A seed gives two shuffles, one after the other from one generator. A
    /// simplex walk reads the direction the first one's value names, a Perlin
    /// walk the direction the second one's value names, and the line the
    /// sign the second one's half gives: up below 128, down from there on.
    @Test func theSeedsTablesHoldTheDirectionsTheirShufflesName() {
        for seed in [0, 7, 99_999] as [UInt64] {
            var rng = SplitMix64(seed: seed)
            let table = Self.shuffle(&rng), directions = Self.shuffle(&rng)
            #expect(Set(directions) == Set(0 ... 255))
            #expect(directions != table)
            let tables = NoiseTables(seed: seed)
            #expect(tables.perm == table + table)
            #expect(tables.perm == PerlinNoise.permutation(seed: seed))
            #expect(NoiseTables.shuffles(seed: seed).directions == directions + directions)
            #expect(tables.gradients.count == 512)
            #expect(tables.simplexGradients.count == 512)
            #expect(tables.lineGradients.count == 512)
            for index in 0 ..< 512 {
                #expect(tables.simplexGradients[index] == NoiseTables.gradient(of: table[index % 256]))
                #expect(tables.gradients[index] == NoiseTables.gradient(of: directions[index % 256]))
                #expect(tables.lineGradients[index] == (directions[index % 256] < 128 ? 1 : -1))
            }
            #expect(tables.lineGradients[0 ..< 256].filter { $0 == 1 }.count == 128)
        }
    }

    /// The line's field written out by hand: a slope of +1 or -1 at each
    /// whole number, by which half the seed's second shuffle holds there,
    /// the two neighbors blended by the fade, and the contrast gain of 2.
    @Test func theLineIsItsSignsBlended() {
        for seed in [0, 7, 99_999] as [UInt64] {
            var rng = SplitMix64(seed: seed)
            _ = Self.shuffle(&rng)
            let directions = Self.shuffle(&rng)
            let perlin = PerlinNoise(seed: seed)
            var points = SplitMix64(seed: seed &+ 31)
            for _ in 0 ..< 2_000 {
                let x = Double.random(in: -600 ..< 600, using: &points)
                let cell = Int(floor(x)), along = x - floor(x)
                func slope(_ cell: Int) -> Double { directions[((cell % 256) + 256) % 256] < 128 ? 1 : -1 }
                let fade = along * along * along * (along * (along * 6 - 15) + 10)
                let here = slope(cell) * along, next = slope(cell + 1) * (along - 1)
                #expect(perlin.unclampedSignedValue(x) == (here + fade * (next - here)) * 2, "seed \(seed) at \(x)")
            }
        }
    }

    /// The correlation of two sets of readings.
    private static func correlation(_ a: [Double], _ b: [Double]) -> Double {
        let count = Double(a.count)
        let meanA = a.reduce(0, +) / count, meanB = b.reduce(0, +) / count
        var ab = 0.0, aa = 0.0, bb = 0.0
        for i in a.indices {
            ab += (a[i] - meanA) * (b[i] - meanB)
            aa += (a[i] - meanA) * (a[i] - meanA)
            bb += (b[i] - meanB) * (b[i] - meanB)
        }
        return ab / (aa * bb).squareRoot()
    }

    /// The Perlin lattice and the simplex lattice share corners in space: the
    /// origin, and every point `(i, -2i, i)`. Both walks hash such a corner
    /// to one table index. Read beside one over many seeds, the two fields
    /// have nothing to do with each other there, as they have anywhere else,
    /// and neither has the simplex field beside the Perlin field read one
    /// lattice step away along any axis.
    @Test func noiseAndSimplexNoiseShareNoSlope() {
        let points: [SIMD3<Double>] = [
            SIMD3(0.05, 0, 0), SIMD3(0, 0.05, 0), SIMD3(0, 0, 0.05), SIMD3(0.04, 0.03, 0.02),
            SIMD3(0.1, 0.1, 0.1), SIMD3(0.3, 0.2, 0.1), SIMD3(1.05, -2, 1), SIMD3(3.05, -6, 3),
            SIMD3(5.05, 7, 2),
        ]
        var steps: [SIMD3<Double>] = [.zero]
        for axis in 0 ..< 3 {
            for distance in [-2.0, -1, 1, 2] {
                var step = SIMD3<Double>.zero
                step[axis] = distance
                steps.append(step)
            }
        }
        var simplex = [[Double]](repeating: [], count: points.count)
        var perlin = [[[Double]]](repeating: [[Double]](repeating: [], count: steps.count), count: points.count)
        var planePerlin: [Double] = [], planeSimplex: [Double] = []
        for seed in 1 ... 2_000 {
            let fields = NoiseFields(seed: seed)
            for (index, point) in points.enumerated() {
                simplex[index].append(fields.signedSimplexNoise(point.x, point.y, point.z))
                for (which, step) in steps.enumerated() {
                    let away = point + step
                    perlin[index][which].append(fields.signedNoise(away.x, away.y, away.z, clamped: false))
                }
            }
            planePerlin.append(fields.signedNoise(0.05, 0.02, clamped: false))
            planeSimplex.append(fields.signedSimplexNoise(0.05, 0.02))
        }
        for (index, point) in points.enumerated() {
            for (which, step) in steps.enumerated() {
                let together = Self.correlation(perlin[index][which], simplex[index])
                #expect(abs(together) < 0.1,
                        "simplexNoise at \(point) and noise \(step) from it correlate \(together)")
            }
        }
        let together = Self.correlation(planePerlin, planeSimplex)
        #expect(abs(together) < 0.1, "in the plane the two fields correlate \(together)")
    }

    /// The line is a field of its own. Read beside any other field along the
    /// same axis, at the origin and at a whole number further on, it has
    /// nothing to do with it over many seeds. The last pair is the line at 6
    /// beside the simplex corner whose hash runs through the table at 6.
    @Test func theLineSharesNoSlopeWithAnotherField() {
        var line: [[Double]] = [[], [], []]
        var others: [String: [Double]] = [:]
        func note(_ name: String, _ value: Double) { others[name, default: []].append(value) }
        for seed in 1 ... 2_000 {
            let fields = NoiseFields(seed: seed)
            line[0].append(fields.signedNoise(0.05))
            line[1].append(fields.signedNoise(3.05))
            line[2].append(fields.signedNoise(6.05))
            for (which, x) in [0.05, 3.05].enumerated() {
                note("\(which) noise in the plane", fields.signedNoise(x, 0, clamped: false))
                note("\(which) noise in space", fields.signedNoise(x, 0, 0, clamped: false))
                note("\(which) simplexNoise on the line", fields.signedSimplexNoise(x))
                note("\(which) simplexNoise in space", fields.signedSimplexNoise(x, 0, 0))
                note("\(which) noise around a lap", fields.signedNoise(x, 0, loop: 0, clamped: false))
            }
            note("2 simplexNoise at its corner", fields.signedSimplexNoise(-0.95, -1, 5))
        }
        for (name, values) in others.sorted(by: { $0.key < $1.key }) {
            let which = Int(String(name.first!))!
            let together = Self.correlation(line[which], values)
            #expect(abs(together) < 0.1, "the line and \(name.dropFirst(2)) correlate \(together)")
        }
    }

    // MARK: The slope along each axis

    /// The mean squared slope of the plane field along x and along y, from
    /// the closed form, over many seeds. One seed's own table leans about
    /// three parts in a hundred one way or the other, by how its shuffle
    /// fell; what the set of directions decides is the mean over seeds.
    private static func planeEnergy() -> SIMD2<Double> {
        var energy = SIMD2<Double>.zero
        for seed in 0 ..< 48 as Range<UInt64> {
            let perlin = PerlinNoise(seed: seed)
            var rng = SplitMix64(seed: seed &+ 100)
            for _ in 0 ..< 8_000 {
                let x = Double.random(in: 0 ..< 256, using: &rng)
                let y = Double.random(in: 0 ..< 256, using: &rng)
                let slope = perlin.gradient(x, y)
                energy += slope * slope
            }
        }
        return energy
    }

    @Test func thePlaneSlopesAlikeAlongBothAxes() {
        let energy = Self.planeEnergy()
        let lean = energy.y / energy.x
        #expect(abs(lean - 1) < 0.02, "the plane's slope energy along y over x is \(lean)")
    }

    /// In space the two flat axes are even and the third sits a little under
    /// them (168 parts of the table against 172), well inside what a picture
    /// shows.
    @Test func spaceLeansOnNoAxis() {
        var energy = SIMD3<Double>.zero
        for seed in 0 ..< 48 as Range<UInt64> {
            let perlin = PerlinNoise(seed: seed)
            var rng = SplitMix64(seed: seed &+ 200)
            for _ in 0 ..< 8_000 {
                let x = Double.random(in: 0 ..< 256, using: &rng)
                let y = Double.random(in: 0 ..< 256, using: &rng)
                let z = Double.random(in: 0 ..< 256, using: &rng)
                let slope = perlin.gradient(x, y, z)
                energy += slope * slope
            }
        }
        let mean = (energy.x + energy.y + energy.z) / 3
        #expect(abs(energy.x / mean - 1) < 0.03, "x carries \(energy.x / mean) of the mean")
        #expect(abs(energy.y / mean - 1) < 0.03, "y carries \(energy.y / mean) of the mean")
        #expect(abs(energy.z / mean - 1) < 0.03, "z carries \(energy.z / mean) of the mean")
        #expect(abs(energy.y / energy.x - 1) < 0.02, "y over x is \(energy.y / energy.x)")
        // 168 parts against 172 leave z about one part in a hundred under the
        // other two, and no more.
        let depth = energy.z / ((energy.x + energy.y) / 2)
        #expect(depth > 0.97 && depth < 1.01, "z carries \(depth) of what x and y carry")
    }

    /// The contrast the pages state: the signed field's spread is about a
    /// half, and a few points in a hundred rest on an end of the range.
    @Test func theFieldKeepsItsSpread() {
        var sum = 0.0, squares = 0.0, clipped = 0.0, count = 0.0
        for seed in 0 ..< 8 as Range<UInt64> {
            let perlin = PerlinNoise(seed: seed)
            var rng = SplitMix64(seed: seed &+ 300)
            for _ in 0 ..< 40_000 {
                let x = Double.random(in: 0 ..< 256, using: &rng)
                let y = Double.random(in: 0 ..< 256, using: &rng)
                let value = perlin.signedValue(x, y)
                sum += value
                squares += value * value
                if abs(value) == 1 { clipped += 1 }
                count += 1
            }
        }
        let mean = sum / count
        let spread = (squares / count - mean * mean).squareRoot()
        #expect(abs(mean) < 0.01)
        #expect(spread > 0.47 && spread < 0.51, "the plane's spread is \(spread)")
        #expect(clipped / count > 0.03 && clipped / count < 0.05, "\(100 * clipped / count)% rests on an end")
    }

    // MARK: Layered sums at the whole numbers

    /// The spread of a set of readings.
    private static func spread(_ values: [Double]) -> Double {
        let mean = values.reduce(0, +) / Double(values.count)
        return (values.reduce(0) { $0 + ($1 - mean) * ($1 - mean) } / Double(values.count)).squareRoot()
    }

    /// A gradient field is level at every lattice point, and with each layer
    /// twice as fine as the last a whole-number point is a lattice point of
    /// every layer at once. Each layer past the first reads the field at a
    /// place of its own, so only the first layer is level there.
    @Test func aLayeredSumMovesAtTheWholeNumbers() {
        let fields = NoiseFields(seed: 7)
        var line: [Double] = [], plane: [Double] = [], space: [Double] = []
        var billows: [Double] = [], ridges: [Double] = []
        var billowsInSpace: [Double] = [], ridgesInSpace: [Double] = []
        for i in -12 ... 12 {
            line.append(fields.fbm(Double(i)))
            for j in -12 ... 12 {
                let x = Double(i), y = Double(j)
                plane.append(fields.fbm(x, y))
                billows.append(fields.turbulence(x, y))
                ridges.append(fields.ridgedFbm(x, y))
                space.append(fields.fbm(x, y, Double(i + j)))
                billowsInSpace.append(fields.turbulence(x, y, Double(i - j)))
                ridgesInSpace.append(fields.ridgedFbm(x, y, Double(i - j)))
            }
        }
        #expect(Self.spread(line) > 0.04, "fbm on the line spreads \(Self.spread(line)) over the whole numbers")
        #expect(Self.spread(plane) > 0.04, "fbm in the plane spreads \(Self.spread(plane))")
        #expect(Self.spread(space) > 0.04, "fbm in space spreads \(Self.spread(space))")
        #expect(Self.spread(billows) > 0.03, "turbulence spreads \(Self.spread(billows))")
        #expect(Self.spread(ridges) > 0.03, "ridgedFbm spreads \(Self.spread(ridges))")
        #expect(Self.spread(billowsInSpace) > 0.03, "turbulence in space spreads \(Self.spread(billowsInSpace))")
        #expect(Self.spread(ridgesInSpace) > 0.03, "ridgedFbm in space spreads \(Self.spread(ridgesInSpace))")
        // The first layer alone is still the field, level at every lattice point.
        #expect(fields.fbm(3, -8, octaves: 1) == 0.5)
        #expect(fields.turbulence(3, -8, octaves: 1) == 0)
        #expect(fields.ridgedFbm(3, -8, octaves: 1) == 1)
    }

    /// The step every layer past the first is moved by, once for each layer
    /// before it.
    private static let step = SIMD3(31.416, 47.853, 12.679)

    /// A plain layered sum written out by hand: `layers` readings, each at
    /// its own frequency and place, under weights that shrink by `gain`.
    private static func sumByHand(layers: Int, gain: Double, lacunarity: Double,
                                  _ read: (_ frequency: Double, _ place: SIMD3<Double>) -> Double) -> Double {
        var sum = 0.0, weight = 0.0, amp = 1.0, frequency = 1.0
        for layer in 0 ..< layers {
            sum += amp * read(frequency, step * Double(layer))
            weight += amp
            amp *= gain
            frequency *= lacunarity
        }
        return sum / weight
    }

    /// The ridged sum written out by hand: each signed reading folds into a
    /// crease, and a crease is held down by how weak the one before it was.
    private static func ridgesByHand(layers: Int, gain: Double, lacunarity: Double,
                                     _ read: (_ frequency: Double, _ place: SIMD3<Double>) -> Double) -> Double {
        var sum = 0.0, weight = 0.0, amp = 1.0, frequency = 1.0, carried = 1.0
        for layer in 0 ..< layers {
            let fold = 1 - abs(read(frequency, step * Double(layer)))
            let crease = fold * fold * carried
            sum += crease * amp
            weight += amp
            carried = min(max(crease * 2, 0), 1)
            amp *= gain
            frequency *= lacunarity
        }
        return sum / weight
    }

    /// A layer's place is its number times one fixed step, added after the
    /// scaling: every form's sum written out by hand.
    @Test func eachLayerReadsItsOwnPlace() {
        let fields = NoiseFields(seed: 5)
        var rng = SplitMix64(seed: 21)
        for _ in 0 ..< 200 {
            let x = Double.random(in: -40 ..< 40, using: &rng)
            let y = Double.random(in: -40 ..< 40, using: &rng)
            let z = Double.random(in: -40 ..< 40, using: &rng)
            func plain(_ read: (Double, SIMD3<Double>) -> Double) -> Double {
                Self.sumByHand(layers: 5, gain: 0.6, lacunarity: 2.5, read)
            }
            func ridged(_ read: (Double, SIMD3<Double>) -> Double) -> Double {
                Self.ridgesByHand(layers: 5, gain: 0.6, lacunarity: 2.5, read)
            }
            #expect(abs(fields.fbm(x, octaves: 5, gain: 0.6, lacunarity: 2.5)
                        - plain { f, at in fields.noise(x * f + at.x) }) < 1e-12)
            #expect(abs(fields.fbm(x, y, octaves: 5, gain: 0.6, lacunarity: 2.5)
                        - plain { f, at in fields.noise(x * f + at.x, y * f + at.y) }) < 1e-12)
            #expect(abs(fields.fbm(x, y, z, octaves: 5, gain: 0.6, lacunarity: 2.5)
                        - plain { f, at in fields.noise(x * f + at.x, y * f + at.y, z * f + at.z) }) < 1e-12)
            #expect(abs(fields.turbulence(x, octaves: 5, gain: 0.6, lacunarity: 2.5)
                        - plain { f, at in abs(fields.signedNoise(x * f + at.x)) }) < 1e-12)
            #expect(abs(fields.turbulence(x, y, octaves: 5, gain: 0.6, lacunarity: 2.5)
                        - plain { f, at in abs(fields.signedNoise(x * f + at.x, y * f + at.y)) }) < 1e-12)
            #expect(abs(fields.turbulence(x, y, z, octaves: 5, gain: 0.6, lacunarity: 2.5)
                        - plain { f, at in abs(fields.signedNoise(x * f + at.x, y * f + at.y, z * f + at.z)) }) < 1e-12)
            #expect(abs(fields.ridgedFbm(x, octaves: 5, gain: 0.6, lacunarity: 2.5)
                        - ridged { f, at in fields.signedNoise(x * f + at.x) }) < 1e-12)
            #expect(abs(fields.ridgedFbm(x, y, octaves: 5, gain: 0.6, lacunarity: 2.5)
                        - ridged { f, at in fields.signedNoise(x * f + at.x, y * f + at.y) }) < 1e-12)
            #expect(abs(fields.ridgedFbm(x, y, z, octaves: 5, gain: 0.6, lacunarity: 2.5)
                        - ridged { f, at in fields.signedNoise(x * f + at.x, y * f + at.y, z * f + at.z) }) < 1e-12)
        }
    }

    /// A warped sum is five plain sums, each displaced by the two before it,
    /// and every one of the five moves its layers by the same step.
    @Test func aWarpedSumIsFiveSumsEachAtItsOwnPlaces() {
        let fields = NoiseFields(seed: 5)
        var rng = SplitMix64(seed: 24)
        for _ in 0 ..< 100 {
            let x = Double.random(in: -40 ..< 40, using: &rng)
            let y = Double.random(in: -40 ..< 40, using: &rng)
            func sum(_ px: Double, _ py: Double) -> Double {
                Self.sumByHand(layers: 3, gain: 0.6, lacunarity: 2.5) { f, at in
                    fields.noise(px * f + at.x, py * f + at.y)
                }
            }
            let k: Double = 3.2
            let qx = sum(x, y), qy = sum(x + 5.2, y + 1.3)
            let rx = sum(x + k * qx + 1.7, y + k * qy + 9.2)
            let ry = sum(x + k * qx + 8.3, y + k * qy + 2.8)
            let byHand = sum(x + k * rx, y + k * ry)
            #expect(abs(fields.warpedFbm(x, y, warp: 0.8, octaves: 3, gain: 0.6, lacunarity: 2.5) - byHand) < 1e-9)
        }
    }

    /// The looping forms move a layer in x, y, and z and leave its circle
    /// where it was, so a lap still closes and the sum is the one written out
    /// by hand.
    @Test func aLoopingLayerMovesInSpaceAndNotAroundItsCircle() {
        let fields = NoiseFields(seed: 5)
        var rng = SplitMix64(seed: 22)
        for _ in 0 ..< 100 {
            let x = Double.random(in: -40 ..< 40, using: &rng)
            let y = Double.random(in: -40 ..< 40, using: &rng)
            let z = Double.random(in: -40 ..< 40, using: &rng)
            let lap = Double.random(in: 0 ..< 1, using: &rng)
            func plain(_ read: (Double, SIMD3<Double>) -> Double) -> Double {
                Self.sumByHand(layers: 5, gain: 0.6, lacunarity: 2.5, read)
            }
            func ridged(_ read: (Double, SIMD3<Double>) -> Double) -> Double {
                Self.ridgesByHand(layers: 5, gain: 0.6, lacunarity: 2.5, read)
            }
            func plane(_ f: Double, _ at: SIMD3<Double>) -> Double {
                fields.signedNoise(x * f + at.x, y * f + at.y, loop: lap, radius: 0.7 * f)
            }
            func space(_ f: Double, _ at: SIMD3<Double>) -> Double {
                fields.signedNoise(x * f + at.x, y * f + at.y, z * f + at.z, loop: lap, radius: 0.7 * f)
            }
            #expect(abs(fields.fbm(x, y, loop: lap, radius: 0.7, octaves: 5, gain: 0.6, lacunarity: 2.5)
                        - plain { f, at in fields.noise(x * f + at.x, y * f + at.y, loop: lap, radius: 0.7 * f) }) < 1e-12)
            #expect(abs(fields.fbm(x, y, z, loop: lap, radius: 0.7, octaves: 5, gain: 0.6, lacunarity: 2.5)
                        - plain { f, at in fields.noise(x * f + at.x, y * f + at.y, z * f + at.z, loop: lap, radius: 0.7 * f) }) < 1e-12)
            #expect(abs(fields.turbulence(x, y, loop: lap, radius: 0.7, octaves: 5, gain: 0.6, lacunarity: 2.5)
                        - plain { f, at in abs(plane(f, at)) }) < 1e-12)
            #expect(abs(fields.turbulence(x, y, z, loop: lap, radius: 0.7, octaves: 5, gain: 0.6, lacunarity: 2.5)
                        - plain { f, at in abs(space(f, at)) }) < 1e-12)
            #expect(abs(fields.ridgedFbm(x, y, loop: lap, radius: 0.7, octaves: 5, gain: 0.6, lacunarity: 2.5)
                        - ridged(plane)) < 1e-12)
            #expect(abs(fields.ridgedFbm(x, y, z, loop: lap, radius: 0.7, octaves: 5, gain: 0.6, lacunarity: 2.5)
                        - ridged(space)) < 1e-12)
            // The defaults are four layers, each half the weight and half the size.
            #expect(abs(fields.fbm(x, y, loop: lap, radius: 0.7)
                        - Self.sumByHand(layers: 4, gain: 0.5, lacunarity: 2) { f, at in
                            fields.noise(x * f + at.x, y * f + at.y, loop: lap, radius: 0.7 * f)
                        }) < 1e-12)
            #expect(fields.fbm(x, y, loop: 3) == fields.fbm(x, y, loop: -2))
            #expect(fields.fbm(x, y, z, loop: 3) == fields.fbm(x, y, z, loop: -2))
        }
    }

    /// The looping warp is the same five sums, each one closing its lap.
    @Test func aLoopingWarpIsFiveLoopingSums() {
        let fields = NoiseFields(seed: 5)
        var rng = SplitMix64(seed: 25)
        for _ in 0 ..< 60 {
            let x = Double.random(in: -40 ..< 40, using: &rng)
            let y = Double.random(in: -40 ..< 40, using: &rng)
            let lap = Double.random(in: 0 ..< 1, using: &rng)
            func sum(_ px: Double, _ py: Double) -> Double {
                Self.sumByHand(layers: 3, gain: 0.6, lacunarity: 2.5) { f, at in
                    fields.noise(px * f + at.x, py * f + at.y, loop: lap, radius: 0.7 * f)
                }
            }
            let k: Double = 3.2
            let qx = sum(x, y), qy = sum(x + 5.2, y + 1.3)
            let rx = sum(x + k * qx + 1.7, y + k * qy + 9.2)
            let ry = sum(x + k * qx + 8.3, y + k * qy + 2.8)
            let byHand = sum(x + k * rx, y + k * ry)
            let warped = fields.warpedFbm(x, y, warp: 0.8, loop: lap, radius: 0.7, octaves: 3, gain: 0.6, lacunarity: 2.5)
            #expect(abs(warped - byHand) < 1e-9)
            let again = fields.warpedFbm(x, y, warp: 0.8, loop: lap + 2, radius: 0.7, octaves: 3, gain: 0.6, lacunarity: 2.5)
            #expect(abs(warped - again) < 1e-9, "a lap later the warp is where it was")
        }
    }

    /// A layer's place is its number times the step, on every axis, as a
    /// product: a place reached by adding the step again and again drifts
    /// from it in the last bit, by the fourteenth layer along y, the
    /// twentieth along x, and the twenty-fourth along z. Forty layers with
    /// no change of scale between them, through both sums, bit for bit.
    @Test func aLayersPlaceIsItsNumberTimesTheStep() {
        for layer in 0 ... 255 {
            let place = NoiseFields.LayerPlace(layer: Double(layer))
            #expect(place.x == Double(layer) * 31.416)
            #expect(place.y == Double(layer) * 47.853)
            #expect(place.z == Double(layer) * 12.679)
        }
        let fields = NoiseFields(seed: 5)
        let x = 0.37, y = 1.91, z = 0.4
        func plain(_ read: (Double, SIMD3<Double>) -> Double) -> Double {
            Self.sumByHand(layers: 40, gain: 1, lacunarity: 1, read)
        }
        func ridged(_ read: (Double, SIMD3<Double>) -> Double) -> Double {
            Self.ridgesByHand(layers: 40, gain: 1, lacunarity: 1, read)
        }
        #expect(fields.fbm(x, octaves: 40, gain: 1, lacunarity: 1)
                == plain { f, at in fields.noise(x * f + at.x) })
        #expect(fields.fbm(x, y, octaves: 40, gain: 1, lacunarity: 1)
                == plain { f, at in fields.noise(x * f + at.x, y * f + at.y) })
        #expect(fields.fbm(x, y, z, octaves: 40, gain: 1, lacunarity: 1)
                == plain { f, at in fields.noise(x * f + at.x, y * f + at.y, z * f + at.z) })
        #expect(fields.ridgedFbm(x, octaves: 40, gain: 1, lacunarity: 1)
                == ridged { f, at in fields.signedNoise(x * f + at.x) })
        #expect(fields.ridgedFbm(x, y, octaves: 40, gain: 1, lacunarity: 1)
                == ridged { f, at in fields.signedNoise(x * f + at.x, y * f + at.y) })
        #expect(fields.ridgedFbm(x, y, z, octaves: 40, gain: 1, lacunarity: 1)
                == ridged { f, at in fields.signedNoise(x * f + at.x, y * f + at.y, z * f + at.z) })
    }

    /// A layered sum in the plane stays in the plane: every layer reads the
    /// field at z = 0, so it is the sum in space only through its first layer.
    @Test func aSumInThePlaneStaysInThePlane() {
        let fields = NoiseFields(seed: 7)
        var differing = 0
        var rng = SplitMix64(seed: 23)
        for _ in 0 ..< 200 {
            let x = Double.random(in: -40 ..< 40, using: &rng)
            let y = Double.random(in: -40 ..< 40, using: &rng)
            #expect(fields.fbm(x, y, octaves: 1) == fields.fbm(x, y, 0, octaves: 1))
            #expect(fields.turbulence(x, y, octaves: 1) == fields.turbulence(x, y, 0, octaves: 1))
            #expect(fields.ridgedFbm(x, y, octaves: 1) == fields.ridgedFbm(x, y, 0, octaves: 1))
            if fields.fbm(x, y) != fields.fbm(x, y, 0) { differing += 1 }
        }
        #expect(differing > 190, "past its first layer the sum in space leaves the plane")
    }

    /// The tiling forms keep their circles where they were: a tile still
    /// meets itself, and the sum is its layers written out by hand, each one
    /// the tiling field at a finer detail and nowhere else.
    @Test func aTilingSumStillTiles() {
        let fields = NoiseFields(seed: 7)
        for i in 0 ..< 40 {
            let u = Double(i) / 40, v = Double((i * 7) % 40) / 40
            #expect(fields.tilingFbm(u, v, octaves: 1) == fields.tilingNoise(u, v))
            #expect(abs(fields.tilingFbm(u + 1, v) - fields.tilingFbm(u, v)) < 1e-9)
            #expect(abs(fields.tilingFbm(u, v - 2) - fields.tilingFbm(u, v)) < 1e-9)
            var byHand = 0.0, weight = 0.0, amp = 1.0, f = 1.0
            for _ in 0 ..< 4 {
                byHand += amp * fields.tilingNoise(u, v, detail: 5 * f)
                weight += amp
                amp *= 0.5
                f *= 2
            }
            #expect(abs(fields.tilingFbm(u, v, detail: 5) - byHand / weight) < 1e-12)
        }
    }
}
