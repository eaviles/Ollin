import Foundation

/// The tables one seed gives the two gradient fields, built once and held by
/// reference. A sketch's bare `noise(x, y)` reads its fields through a copy of
/// the value that holds them, and a copy costs one reference-count round trip
/// for every table inside it: with three tables in the value, a fifth of a
/// simplex sample. One object makes it one round trip, whatever the tables
/// number.
///
/// Every walk reads these unchecked. That is sound because the shape is fixed
/// here: 512 entries each, the shuffled values `0...255`, so the largest index
/// a walk forms (a cell, plus a table value, plus one) is 511.
final class NoiseTables: Sendable {
    /// A 0...255 permutation, doubled so lookups never need to wrap.
    let perm: [Int]
    /// The gradient a Perlin walk reads at a lattice corner, by the table
    /// index the corner hashes to. Working a direction out of the hash at
    /// every corner of every sample costs more than the rest of the sample,
    /// so the directions are decoded once a seed and a corner is one read.
    ///
    /// The direction under an index is the one a second shuffle of the values
    /// `0...255` names there, a shuffle of its own and not the table's. The
    /// Perlin lattice and the simplex lattice share corners in space (the
    /// origin, and every point `(i, -2i, i)`), and at those the two walks
    /// hash to one index. Named by the table's own value, a corner would
    /// give both fields one slope, and around it `noise` and `simplexNoise`
    /// would rise and fall together. Named by the table's value at any fixed
    /// distance from the index, the same would hold between one field and
    /// the other read that far away.
    let gradients: [SIMD3<Double>]
    /// The gradient a simplex walk reads: under index `i`, the direction the
    /// table's own value `perm[i]` names.
    let simplexGradients: [SIMD3<Double>]
    /// The gradient the line's own field reads at a whole number: +1 where
    /// the second shuffle's value under that cell is below 128, -1 where it
    /// is not, so half the cells of a line rise and half fall.
    ///
    /// One shuffle gives every cell of a line a value of its own, so the line
    /// hashes through nothing. It reads the second shuffle because the
    /// table's own values are the ones a simplex walk decodes, and a sign
    /// taken from one of those is the sign of a simplex corner's slope. It
    /// reads the value's half and not its low bit because the twelve
    /// directions alternate in x by that bit: where a Perlin walk lands on
    /// the entry the line reads, the two halves hold each direction's two
    /// signs in x equally often, and the low bit would name the sign.
    let lineGradients: [Double]

    init(seed: UInt64) {
        let (table, directions) = NoiseTables.shuffles(seed: seed)
        perm = table
        simplexGradients = table.map(NoiseTables.gradient(of:))
        gradients = directions.map(NoiseTables.gradient(of:))
        lineGradients = directions.map { $0 < 128 ? 1 : -1 }
    }

    /// A seed's two shuffles of the values `0...255`, each doubled, drawn one
    /// after the other from one generator: the table every walk hashes
    /// through, and the order that names a Perlin corner's direction.
    static func shuffles(seed: UInt64) -> (table: [Int], directions: [Int]) {
        var rng = SplitMix64(seed: seed)
        let table = PerlinNoise.permutation(using: &rng)
        return (table, PerlinNoise.permutation(using: &rng))
    }

    /// The twelve directions a corner can take: from the middle of a cube to
    /// the midpoint of each of its edges, so each has two parts of one and a
    /// part of zero. The four that lie flat in the plane `z = 0` come first.
    private static let edges: [SIMD3<Double>] = [
        .init(1, 1, 0), .init(-1, 1, 0), .init(1, -1, 0), .init(-1, -1, 0),
        .init(1, 0, 1), .init(-1, 0, 1), .init(1, 0, -1), .init(-1, 0, -1),
        .init(0, 1, 1), .init(0, -1, 1), .init(0, 1, -1), .init(0, -1, -1),
    ]

    /// The direction a hash picks: one of the twelve, by its remainder.
    ///
    /// A table value is `0...255`, and 256 is twenty-one twelves and four
    /// over, so the first four directions are named 22 times and the rest 21.
    /// Those four are the flat ones, which each count once for x and once for
    /// y: in the plane the two axes come out even (172 values each carry a
    /// part along x, and 172 along y), and in space z has 168. Padding the
    /// twelve to sixteen so the low four bits could pick one would be a
    /// cheaper decode, and it leans the field: the four repeats cannot count
    /// the same for three axes.
    static func gradient(of hash: Int) -> SIMD3<Double> { edges[hash % 12] }
}

/// Seedable improved-Perlin noise (Ken Perlin's reference algorithm) backing
/// `Sketch.noise` / `Sketch.noiseSeed`. Lives on the `Sketch` instance, not as
/// global state. Output is contrast-calibrated and mapped to `0...1`; a seed
/// yields a reproducible field.
struct PerlinNoise: Sendable {
    /// The seed's tables, shared by reference with the simplex field.
    private(set) var tables: NoiseTables

    init(seed: UInt64) { tables = NoiseTables(seed: seed) }
    /// A field over tables already built, so two fields seeded alike (this one
    /// and the simplex) share one set.
    init(tables: NoiseTables) { self.tables = tables }
    mutating func reseed(_ seed: UInt64) { tables = NoiseTables(seed: seed) }

    /// A 0...255 permutation shuffled deterministically by `seed`, then doubled
    /// so lookups never need to wrap. Shared with the simplex field (see
    /// NoiseVariants.swift), which hashes its lattice through the same table.
    static func permutation(seed: UInt64) -> [Int] {
        var rng = SplitMix64(seed: seed)
        return permutation(using: &rng)
    }

    /// The next 0...255 permutation `rng` gives, doubled.
    static func permutation(using rng: inout SplitMix64) -> [Int] {
        var p = Array(0...255)
        for i in stride(from: 255, to: 0, by: -1) {        // Fisher–Yates
            let j = Int(rng.next() % UInt64(i + 1))
            p.swapAt(i, j)
        }
        return p + p
    }

    /// Contrast gain applied to the raw Perlin value. Classic Perlin clusters
    /// near the middle of its range; ~2.0 spreads it to fill black-to-white, with
    /// only a few percent clipped at the extremes.
    private static let gain = 2.0

    /// The lattice cell a coordinate falls in, wrapped to the table's 256.
    /// Inside an `Int`'s range this is `Int(floor(x)) & 255` exactly, so every
    /// field keeps its bits; past it (a clock run for ages, a coordinate read
    /// from a file) the floor is wrapped while it is still a `Double`, since
    /// narrowing it first traps, and a coordinate that is not a number lands
    /// on cell 0.
    @inline(__always)
    static func cell(_ x: Double) -> Int { cell(floored: floor(x)) }

    /// `cell(_:)` for a coordinate already floored. The far case stays in
    /// line on purpose. As a call it would sit inside every walk's loop, and
    /// a call that is never taken still makes the walk keep its running
    /// values in the few registers a call preserves, which costs a layered
    /// sample a tenth of its time.
    @inline(__always)
    static func cell(floored f: Double) -> Int {
        if Swift.abs(f) < 9.0e18 { return Int(f) & 255 }
        guard f.isFinite else { return 0 }
        return Int(f - 256 * floor(f / 256)) & 255
    }

    /// The cell a floored coordinate names, as a whole number, for a field
    /// that hashes the cell itself and so has no table to wrap into (the
    /// cellular and Gabor fields). Strictly inside an `Int`'s range this is
    /// `Int(floored)` exactly, so every field keeps its bits. The bound is
    /// 2 to the 63rd on both sides: the largest `Double` under it is 1,024
    /// short of it, so a neighbor one cell either way never overflows. From
    /// there out the cell is wrapped while it is still a `Double`, and a
    /// coordinate that is not a number lands on cell 0, so no coordinate
    /// traps.
    @inline(__always)
    static func wholeCell(_ floored: Double) -> Int {
        if Swift.abs(floored) < 0x1p63 { return Int(floored) }
        guard floored.isFinite else { return 0 }
        return Int(floored.truncatingRemainder(dividingBy: 9.0e18))
    }

    /// Unsigned noise in `0...1` (contrast-calibrated to fill the range).
    func value(_ x: Double, _ y: Double, _ z: Double) -> Double {
        (signedValue(x, y, z) + 1) / 2
    }

    /// Signed noise in `-1...1`, contrast-calibrated to fill the range.
    func signedValue(_ x: Double, _ y: Double, _ z: Double) -> Double {
        Swift.max(-1, Swift.min(1, rawValue(x, y, z) * PerlinNoise.gain))
    }

    // MARK: The field before the clamp

    /// The signed 1D field with its contrast and nothing cut off. A line's
    /// field never leaves `-1...1`, so this is `signedValue(_:)` itself.
    func unclampedSignedValue(_ x: Double) -> Double {
        rawValue(x) * PerlinNoise.gain
    }

    /// The signed field with its contrast and nothing cut off: `signedValue`
    /// wherever that is inside `-1...1`, and past the ends where it rests on
    /// one (as far as about -2 and 2).
    func unclampedSignedValue(_ x: Double, _ y: Double, _ z: Double) -> Double {
        rawValue(x, y, z) * PerlinNoise.gain
    }

    /// The signed 4D field with its contrast and nothing cut off.
    func unclampedSignedValue(_ x: Double, _ y: Double, _ z: Double, _ w: Double) -> Double {
        rawValue(x, y, z, w) * PerlinNoise.gain4
    }

    /// The signed 5D field with its contrast and nothing cut off.
    func unclampedSignedValue(_ x: Double, _ y: Double, _ z: Double, _ w: Double, _ v: Double) -> Double {
        rawValue(x, y, z, w, v) * PerlinNoise.gain5
    }

    /// Unsigned 1D noise in `0...1`, the line's own field (see `rawValue(_:)`).
    func value(_ x: Double) -> Double {
        (signedValue(x) + 1) / 2
    }

    /// Signed 1D noise in `-1...1`, contrast-calibrated to fill the range.
    func signedValue(_ x: Double) -> Double {
        Swift.max(-1, Swift.min(1, rawValue(x) * PerlinNoise.gain))
    }

    /// Raw 1D gradient noise, in `-0.5...0.5`: a gradient of +1 or -1 at every
    /// whole number, read from the seed's line gradients, faded between
    /// neighbors.
    ///
    /// The 3D field read along its axis is not a 1D noise. At y = z = 0 four of
    /// the twelve gradient directions have no x component, so between two
    /// whole numbers that both drew one the curve is dead flat at its midline,
    /// one cell in nine, and it passes exactly through the midline at every
    /// whole number whatever the seed. A line has its own gradients, and on a
    /// line the cube-edge set collapses to the two signs, so none is ever
    /// zero: the curve never rests, and its range is the half the axis had at
    /// its best.
    private func rawValue(_ x: Double) -> Double {
        let xi = PerlinNoise.cell(x)
        let xf = x - floor(x)
        return tables.lineGradients.withUnsafeBufferPointer { sign in
            lerp(fade(xf), sign[xi] * xf, sign[xi + 1] * (xf - 1))
        }
    }

    /// Raw improved-Perlin value: roughly `[-1, 1]`, but concentrated near 0.
    ///
    /// The tables are read unchecked here and in every other walk, on a line
    /// or in five dimensions. Every index is inside them by construction: a
    /// cell is `0...255`, a table entry is `0...255`, so the largest index is
    /// 255 + 255 + 1, and every table holds 512. Checked, the reads are a
    /// third of a layered sample.
    private func rawValue(_ x: Double, _ y: Double, _ z: Double) -> Double {
        let xi = PerlinNoise.cell(x), yi = PerlinNoise.cell(y), zi = PerlinNoise.cell(z)
        let xf = x - floor(x), yf = y - floor(y), zf = z - floor(z)
        let u = fade(xf), v = fade(yf), w = fade(zf)

        return tables.perm.withUnsafeBufferPointer { perm in
            tables.gradients.withUnsafeBufferPointer { corner in
                let a = perm[xi] + yi, aa = perm[a] + zi, ab = perm[a + 1] + zi
                let b = perm[xi + 1] + yi, ba = perm[b] + zi, bb = perm[b + 1] + zi

                return lerp(w,
                    lerp(v,
                        lerp(u, pull(corner[aa], xf, yf, zf),         pull(corner[ba], xf - 1, yf, zf)),
                        lerp(u, pull(corner[ab], xf, yf - 1, zf),     pull(corner[bb], xf - 1, yf - 1, zf))),
                    lerp(v,
                        lerp(u, pull(corner[aa + 1], xf, yf, zf - 1),     pull(corner[ba + 1], xf - 1, yf, zf - 1)),
                        lerp(u, pull(corner[ab + 1], xf, yf - 1, zf - 1), pull(corner[bb + 1], xf - 1, yf - 1, zf - 1))))
            }
        }
    }

    // MARK: The plane z = 0

    /// Unsigned noise in the plane `z = 0`, in `0...1`: the number
    /// `value(x, y, 0)` gives, from the cell's lower face alone.
    func value(_ x: Double, _ y: Double) -> Double {
        (signedValue(x, y) + 1) / 2
    }

    /// Signed noise in the plane `z = 0`, in `-1...1`.
    func signedValue(_ x: Double, _ y: Double) -> Double {
        Swift.max(-1, Swift.min(1, rawValue(x, y) * PerlinNoise.gain))
    }

    /// The signed field in the plane `z = 0` with nothing cut off.
    func unclampedSignedValue(_ x: Double, _ y: Double) -> Double {
        rawValue(x, y) * PerlinNoise.gain
    }

    /// The raw value in the plane `z = 0`. At `z = 0` the cube's upper face
    /// carries no weight (the fade of 0 is 0), so the walk visits the four
    /// corners of the lower face and reads the same number the 3D walk does,
    /// at half the lookups.
    private func rawValue(_ x: Double, _ y: Double) -> Double {
        let xi = PerlinNoise.cell(x), yi = PerlinNoise.cell(y)
        let xf = x - floor(x), yf = y - floor(y)
        let u = fade(xf), v = fade(yf)

        return tables.perm.withUnsafeBufferPointer { perm in
            tables.gradients.withUnsafeBufferPointer { corner in
                let a = perm[xi] + yi, b = perm[xi + 1] + yi
                let g00 = corner[perm[a]],     g10 = corner[perm[b]]
                let g01 = corner[perm[a + 1]], g11 = corner[perm[b + 1]]

                return lerp(v,
                    lerp(u, g00.x * xf + g00.y * yf,       g10.x * (xf - 1) + g10.y * yf),
                    lerp(u, g01.x * xf + g01.y * (yf - 1), g11.x * (xf - 1) + g11.y * (yf - 1)))
            }
        }
    }

    /// The slope of the field in the plane `z = 0`, along `x` and `y`: what
    /// `gradient(x, y, 0)` gives, from the lower face alone.
    func gradient(_ x: Double, _ y: Double) -> SIMD2<Double> {
        let xi = PerlinNoise.cell(x), yi = PerlinNoise.cell(y)
        let xf = x - floor(x), yf = y - floor(y)
        let u = fade(xf), v = fade(yf)
        let du = fadeSlope(xf), dv = fadeSlope(yf)

        let (g00, g10, g01, g11) = tables.perm.withUnsafeBufferPointer { perm in
            tables.gradients.withUnsafeBufferPointer { corner in
                let a = perm[xi] + yi, b = perm[xi + 1] + yi
                return (corner[perm[a]], corner[perm[b]], corner[perm[a + 1]], corner[perm[b + 1]])
            }
        }
        let n00 = g00.x * xf + g00.y * yf,       n10 = g10.x * (xf - 1) + g10.y * yf
        let n01 = g01.x * xf + g01.y * (yf - 1), n11 = g11.x * (xf - 1) + g11.y * (yf - 1)

        let iu = 1 - u, iv = 1 - v
        let w00 = iu * iv, w10 = u * iv, w01 = iu * v, w11 = u * v
        var slope = SIMD2<Double>(g00.x, g00.y) * w00
        slope += SIMD2<Double>(g10.x, g10.y) * w10
        slope += SIMD2<Double>(g01.x, g01.y) * w01
        slope += SIMD2<Double>(g11.x, g11.y) * w11
        slope.x += du * ((n10 - n00) * iv + (n11 - n01) * v)
        slope.y += dv * ((n01 - n00) * iu + (n11 - n10) * u)
        return slope * (PerlinNoise.gain / 2)
    }

    // MARK: The field with its slope

    /// The slope of the field at `(x, y, z)`, worked out in closed form
    /// rather than by sampling the field on either side. The curl forms read
    /// this: a curl needs six partial derivatives, and a difference per
    /// derivative costs two evaluations each, where one pass through the
    /// lattice gives all three slopes at once.
    ///
    /// It is the slope of the field with nothing cut off, the one
    /// `noise(x, y, z, clamped: false)` reads: `0...1` scale, gain applied,
    /// no clamp. Where `noise` sits flat on an end of its range its own slope
    /// is zero, and a flow made from that stands still there, a few points in
    /// a hundred. The field under the clamp goes on sloping across those
    /// areas, so a flow made from this has no such patches.
    func gradient(_ x: Double, _ y: Double, _ z: Double) -> SIMD3<Double> {
        rawValueAndGradient(x, y, z).1 * (PerlinNoise.gain / 2)
    }

    /// The raw value and its gradient, from one walk of the cell's eight
    /// corners. The interpolation is trilinear in the faded offsets, so its
    /// derivative along an axis has two parts: the same interpolation over the
    /// corner gradients' components (the dot products' own slopes), plus the
    /// fade curve's slope times the difference the interpolation takes across
    /// that axis.
    private func rawValueAndGradient(_ x: Double, _ y: Double, _ z: Double) -> (Double, SIMD3<Double>) {
        let xi = PerlinNoise.cell(x), yi = PerlinNoise.cell(y), zi = PerlinNoise.cell(z)
        let xf = x - floor(x), yf = y - floor(y), zf = z - floor(z)
        let u = fade(xf), v = fade(yf), w = fade(zf)
        let du = fadeSlope(xf), dv = fadeSlope(yf), dw = fadeSlope(zf)

        // The corner gradients, and each one's pull at the sample point.
        let (g000, g100, g010, g110, g001, g101, g011, g111) = tables.perm.withUnsafeBufferPointer { perm in
            tables.gradients.withUnsafeBufferPointer { corner in
                let a = perm[xi] + yi, aa = perm[a] + zi, ab = perm[a + 1] + zi
                let b = perm[xi + 1] + yi, ba = perm[b] + zi, bb = perm[b + 1] + zi
                return (corner[aa], corner[ba], corner[ab], corner[bb],
                        corner[aa + 1], corner[ba + 1], corner[ab + 1], corner[bb + 1])
            }
        }
        let n000 = g000.x * xf + g000.y * yf + g000.z * zf
        let n100 = g100.x * (xf - 1) + g100.y * yf + g100.z * zf
        let n010 = g010.x * xf + g010.y * (yf - 1) + g010.z * zf
        let n110 = g110.x * (xf - 1) + g110.y * (yf - 1) + g110.z * zf
        let n001 = g001.x * xf + g001.y * yf + g001.z * (zf - 1)
        let n101 = g101.x * (xf - 1) + g101.y * yf + g101.z * (zf - 1)
        let n011 = g011.x * xf + g011.y * (yf - 1) + g011.z * (zf - 1)
        let n111 = g111.x * (xf - 1) + g111.y * (yf - 1) + g111.z * (zf - 1)

        // Trilinear weights, once, shared by the value and every slope.
        let w000 = (1 - u) * (1 - v) * (1 - w), w100 = u * (1 - v) * (1 - w)
        let w010 = (1 - u) * v * (1 - w),       w110 = u * v * (1 - w)
        let w001 = (1 - u) * (1 - v) * w,       w101 = u * (1 - v) * w
        let w011 = (1 - u) * v * w,             w111 = u * v * w

        let value = n000 * w000 + n100 * w100 + n010 * w010 + n110 * w110
                  + n001 * w001 + n101 * w101 + n011 * w011 + n111 * w111
        // Summed a term at a time, in this order: one expression of eight
        // vector products is more than a release toolchain will type-check.
        var gradient: SIMD3<Double> = g000 * w000
        gradient += g100 * w100
        gradient += g010 * w010
        gradient += g110 * w110
        gradient += g001 * w001
        gradient += g101 * w101
        gradient += g011 * w011
        gradient += g111 * w111
        // The fade's own slope along each axis, weighted by the other two.
        let iu = 1 - u, iv = 1 - v, iw = 1 - w
        let x00: Double = (n100 - n000) * iv * iw
        let x10: Double = (n110 - n010) * v * iw
        let x01: Double = (n101 - n001) * iv * w
        let x11: Double = (n111 - n011) * v * w
        gradient.x += du * (x00 + x10 + x01 + x11)
        let y00: Double = (n010 - n000) * iu * iw
        let y10: Double = (n110 - n100) * u * iw
        let y01: Double = (n011 - n001) * iu * w
        let y11: Double = (n111 - n101) * u * w
        gradient.y += dv * (y00 + y10 + y01 + y11)
        let z00: Double = (n001 - n000) * iu * iv
        let z10: Double = (n101 - n100) * u * iv
        let z01: Double = (n011 - n010) * iu * v
        let z11: Double = (n111 - n110) * u * v
        gradient.z += dw * (z00 + z10 + z01 + z11)
        return (value, gradient)
    }

    // MARK: 4D lattice (for looping noise)

    /// Contrast gain for the 4D lattice, calibrated empirically so the spread
    /// and clipped fraction match the 3D field's feel (the 4D gradients sum
    /// three components, so the raw spread comes out close to 3D's).
    private static let gain4 = 1.9

    /// Unsigned 4D noise in `0...1` (contrast-calibrated to fill the range).
    func value(_ x: Double, _ y: Double, _ z: Double, _ w: Double) -> Double {
        (signedValue(x, y, z, w) + 1) / 2
    }

    /// Signed 4D noise in `-1...1`, contrast-calibrated to fill the range.
    func signedValue(_ x: Double, _ y: Double, _ z: Double, _ w: Double) -> Double {
        Swift.max(-1, Swift.min(1, rawValue(x, y, z, w) * PerlinNoise.gain4))
    }

    /// Raw classic-Perlin value on the 4D lattice: the 3D scheme extended one
    /// axis (16 hypercube corners, the standard 32-direction gradient set).
    private func rawValue(_ x: Double, _ y: Double, _ z: Double, _ w: Double) -> Double {
        let xi = PerlinNoise.cell(x), yi = PerlinNoise.cell(y)
        let zi = PerlinNoise.cell(z), wi = PerlinNoise.cell(w)
        let xf = x - floor(x), yf = y - floor(y), zf = z - floor(z), wf = w - floor(w)
        let u = fade(xf), v = fade(yf), s = fade(zf), t = fade(wf)

        return tables.perm.withUnsafeBufferPointer { perm in
        let a = perm[xi] + yi, b = perm[xi + 1] + yi
        let aa = perm[a] + zi, ab = perm[a + 1] + zi
        let ba = perm[b] + zi, bb = perm[b + 1] + zi
        let aaa = perm[aa] + wi, aab = perm[aa + 1] + wi
        let aba = perm[ab] + wi, abb = perm[ab + 1] + wi
        let baa = perm[ba] + wi, bab = perm[ba + 1] + wi
        let bba = perm[bb] + wi, bbb = perm[bb + 1] + wi

        let n0 = lerp(s,
            lerp(v,
                lerp(u, grad(perm[aaa], xf, yf, zf, wf),         grad(perm[baa], xf - 1, yf, zf, wf)),
                lerp(u, grad(perm[aba], xf, yf - 1, zf, wf),     grad(perm[bba], xf - 1, yf - 1, zf, wf))),
            lerp(v,
                lerp(u, grad(perm[aab], xf, yf, zf - 1, wf),     grad(perm[bab], xf - 1, yf, zf - 1, wf)),
                lerp(u, grad(perm[abb], xf, yf - 1, zf - 1, wf), grad(perm[bbb], xf - 1, yf - 1, zf - 1, wf))))
        let n1 = lerp(s,
            lerp(v,
                lerp(u, grad(perm[aaa + 1], xf, yf, zf, wf - 1),         grad(perm[baa + 1], xf - 1, yf, zf, wf - 1)),
                lerp(u, grad(perm[aba + 1], xf, yf - 1, zf, wf - 1),     grad(perm[bba + 1], xf - 1, yf - 1, zf, wf - 1))),
            lerp(v,
                lerp(u, grad(perm[aab + 1], xf, yf, zf - 1, wf - 1),     grad(perm[bab + 1], xf - 1, yf, zf - 1, wf - 1)),
                lerp(u, grad(perm[abb + 1], xf, yf - 1, zf - 1, wf - 1), grad(perm[bbb + 1], xf - 1, yf - 1, zf - 1, wf - 1))))
        return lerp(t, n0, n1)
        }
    }

    // MARK: 5D lattice (for looping 3D noise)

    /// Contrast gain for the 5D lattice, calibrated the way `gain4` was: on
    /// 400,000 samples its signed spread matches the 3D field's at its own
    /// gain (a standard deviation of 0.520 against 0.522, with 6.4% of the
    /// samples clipped against 6.0%).
    static let gain5 = 1.8

    /// Unsigned 5D noise in `0...1` (contrast-calibrated to fill the range).
    func value(_ x: Double, _ y: Double, _ z: Double, _ w: Double, _ v: Double) -> Double {
        (signedValue(x, y, z, w, v) + 1) / 2
    }

    /// Signed 5D noise in `-1...1`, contrast-calibrated to fill the range.
    func signedValue(_ x: Double, _ y: Double, _ z: Double, _ w: Double, _ v: Double) -> Double {
        Swift.max(-1, Swift.min(1, rawValue(x, y, z, w, v) * PerlinNoise.gain5))
    }

    /// Raw classic-Perlin value on the 5D lattice: the 4D scheme extended one
    /// more axis (32 corners). The corners are hashed through the table one
    /// axis at a time, so corners that share their low coordinates share the
    /// lookups, and blended one axis at a time in the same order.
    private func rawValue(_ x: Double, _ y: Double, _ z: Double, _ w: Double, _ v: Double) -> Double {
        let xi = PerlinNoise.cell(x), yi = PerlinNoise.cell(y), zi = PerlinNoise.cell(z)
        let wi = PerlinNoise.cell(w), vi = PerlinNoise.cell(v)
        let f = SIMD8<Double>(x - floor(x), y - floor(y), z - floor(z), w - floor(w), v - floor(v), 0, 0, 0)
        return tables.perm.withUnsafeBufferPointer { perm in
          withUnsafeTemporaryAllocation(of: Int.self, capacity: 32) { hash in
            withUnsafeTemporaryAllocation(of: Double.self, capacity: 32) { corner in
                // Bit k of a corner's index says whether it sits at the far side
                // of axis k (x first). Each level hashes from the one before.
                hash[0] = perm[xi]
                hash[1] = perm[xi + 1]
                let cells = (yi, zi, wi, vi)
                var count = 2
                for axis in 0..<4 {
                    let base: Int
                    switch axis {
                    case 0: base = cells.0
                    case 1: base = cells.1
                    case 2: base = cells.2
                    default: base = cells.3
                    }
                    for k in stride(from: count * 2 - 1, through: 0, by: -1) {
                        hash[k] = perm[hash[k & (count - 1)] + base + (k >= count ? 1 : 0)]
                    }
                    count *= 2
                }
                for k in 0..<32 {
                    let step = SIMD8<Double>(Double(k & 1), Double((k >> 1) & 1), Double((k >> 2) & 1),
                                             Double((k >> 3) & 1), Double((k >> 4) & 1), 0, 0, 0)
                    corner[k] = grad(hash[k], f - step)
                }
                var width = 32
                for axis in 0..<5 {
                    let t = fade(f[axis])
                    width /= 2
                    for k in 0..<width {
                        corner[k] = lerp(t, corner[2 * k], corner[2 * k + 1])
                    }
                }
                return corner[0]
            }
          }
        }
    }

    /// The 5D gradient: one of the 80 directions with a zero component and four
    /// unit components, signed. The table's value picks the zero axis by its
    /// high part (51 or 52 values each) and the four signs by its low bits.
    private func grad(_ hash: Int, _ d: SIMD8<Double>) -> Double {
        let h = hash & 255
        let skip = (h * 5) >> 8
        var sum = 0.0
        var bit = 0
        for axis in 0..<5 where axis != skip {
            sum += (h >> bit) & 1 == 0 ? d[axis] : -d[axis]
            bit += 1
        }
        return sum
    }

    private func fade(_ t: Double) -> Double { t * t * t * (t * (t * 6 - 15) + 10) }
    /// The fade curve's derivative, `30 t^2 (t - 1)^2`.
    private func fadeSlope(_ t: Double) -> Double { 30 * t * t * (t - 1) * (t - 1) }
    private func lerp(_ t: Double, _ a: Double, _ b: Double) -> Double { a + t * (b - a) }
    /// One corner's pull at an offset from it: its gradient dotted with the
    /// offset.
    @inline(__always)
    private func pull(_ g: SIMD3<Double>, _ x: Double, _ y: Double, _ z: Double) -> Double {
        g.x * x + g.y * y + g.z * z
    }
    /// The 4D gradient: the low 5 hash bits pick one of the 32 standard
    /// directions (a zero component and three unit components, signed).
    private func grad(_ hash: Int, _ x: Double, _ y: Double, _ z: Double, _ t: Double) -> Double {
        let h = hash & 31
        let u = h < 24 ? x : y
        let v = h < 16 ? y : z
        let w = h < 8 ? z : t
        return ((h & 1) == 0 ? u : -u) + ((h & 2) == 0 ? v : -v) + ((h & 4) == 0 ? w : -w)
    }
}

// The classic family, on the value. `Sketch` forwards every one of these (below),
// so the bare `noise(x, y)` and `noiseFields.noise(x, y)` are one number.
public extension NoiseFields {
    /// 1D Perlin noise at `x`, in `0...1`.
    func noise(_ x: Double) -> Double { perlin.value(x) }
    /// 2D Perlin noise at `(x, y)`, in `0...1`.
    func noise(_ x: Double, _ y: Double) -> Double { perlin.value(x, y) }
    /// 3D Perlin noise at `(x, y, z)`, in `0...1`.
    func noise(_ x: Double, _ y: Double, _ z: Double) -> Double { perlin.value(x, y, z) }

    /// 1D signed Perlin noise at `x`, in `-1...1`.
    func signedNoise(_ x: Double) -> Double { perlin.signedValue(x) }
    /// 2D signed Perlin noise at `(x, y)`, in `-1...1`.
    func signedNoise(_ x: Double, _ y: Double) -> Double { perlin.signedValue(x, y) }
    /// 3D signed Perlin noise at `(x, y, z)`, in `-1...1`.
    func signedNoise(_ x: Double, _ y: Double, _ z: Double) -> Double { perlin.signedValue(x, y, z) }

    // MARK: Looping noise

    /// Noise that loops: as `loop` runs `0...1` the sample tours a closed
    /// circle through the field and lands exactly where it started, so a value
    /// driven by `loop: loopProgress(over: 6)` drifts organically forever and
    /// still closes a seamless 6-second export. A time input that only grows
    /// (`noise(time)`) can never do this. `radius` sets how much of the field
    /// one lap tours: bigger laps change more.
    func noise(loop: Double, radius: Double = 1) -> Double {
        let (cx, cy) = loopPoint(loop, radius)
        return perlin.value(cx, cy)
    }
    /// 1D noise at `x` that loops as `loop` runs `0...1` (see `noise(loop:radius:)`).
    /// For a wave on a ring that meets itself, feed the angle: `noise(r, loop: angle / .tau)`.
    func noise(_ x: Double, loop: Double, radius: Double = 1) -> Double {
        let (cx, cy) = loopPoint(loop, radius)
        return perlin.value(x, cx, cy)
    }
    /// 2D noise at `(x, y)` that loops as `loop` runs `0...1`: a whole field
    /// that drifts and returns home each lap (see `noise(loop:radius:)`).
    func noise(_ x: Double, _ y: Double, loop: Double, radius: Double = 1) -> Double {
        let (cx, cy) = loopPoint(loop, radius)
        return perlin.value(x, y, cx, cy)
    }
    /// 3D noise at `(x, y, z)` that loops as `loop` runs `0...1`: a whole
    /// volume (a point cloud's drift, a cloud's density) that changes and
    /// returns home each lap (see `noise(loop:radius:)`). It is read off a
    /// five-axis field, three for the point and two for the circle the lap
    /// tours, so nothing is blended and the field keeps one character all lap.
    func noise(_ x: Double, _ y: Double, _ z: Double, loop: Double, radius: Double = 1) -> Double {
        let (cx, cy) = loopPoint(loop, radius)
        return perlin.value(x, y, z, cx, cy)
    }

    /// Signed looping noise in `-1...1` (see `noise(loop:radius:)`).
    func signedNoise(loop: Double, radius: Double = 1) -> Double {
        let (cx, cy) = loopPoint(loop, radius)
        return perlin.signedValue(cx, cy)
    }
    /// 1D signed looping noise in `-1...1` (see `noise(_:loop:radius:)`).
    func signedNoise(_ x: Double, loop: Double, radius: Double = 1) -> Double {
        let (cx, cy) = loopPoint(loop, radius)
        return perlin.signedValue(x, cx, cy)
    }
    /// 2D signed looping noise in `-1...1` (see `noise(_:_:loop:radius:)`).
    func signedNoise(_ x: Double, _ y: Double, loop: Double, radius: Double = 1) -> Double {
        let (cx, cy) = loopPoint(loop, radius)
        return perlin.signedValue(x, y, cx, cy)
    }
    /// 3D signed looping noise in `-1...1` (see `noise(_:_:_:loop:radius:)`).
    func signedNoise(_ x: Double, _ y: Double, _ z: Double, loop: Double, radius: Double = 1) -> Double {
        let (cx, cy) = loopPoint(loop, radius)
        return perlin.signedValue(x, y, z, cx, cy)
    }

    // MARK: Noise with nothing cut off

    /// 1D Perlin noise at `x`, with a say over the clamp. A line's field
    /// never leaves `0...1`, so both answers are `noise(x)`; the label is
    /// here so a sketch can write one call for every dimension.
    func noise(_ x: Double, clamped: Bool) -> Double {
        clamped ? perlin.value(x) : (perlin.unclampedSignedValue(x) + 1) / 2
    }
    /// 2D Perlin noise at `(x, y)`, with a say over the clamp.
    ///
    /// `noise` stretches its field to fill `0...1` and cuts off what runs
    /// past, so about 4 reads in 100 sit exactly on 0 or on 1, and a curve
    /// drawn from them runs flat there. With `clamped: false` nothing is cut:
    /// the value equals `noise(x, y)` wherever that is strictly between its
    /// ends, and where `noise` rests on an end this one keeps going, rarely
    /// as far as -0.5 and 1.5. With `clamped: true` it is `noise(x, y)`.
    ///
    /// ```swift
    /// let lift = noise(x * 0.01, y * 0.01, clamped: false)   // nothing cut off
    /// let held = 0.5 + (lift - 0.5) / 2                      // back inside 0...1
    /// ```
    func noise(_ x: Double, _ y: Double, clamped: Bool) -> Double {
        clamped ? perlin.value(x, y) : (perlin.unclampedSignedValue(x, y) + 1) / 2
    }
    /// 3D Perlin noise at `(x, y, z)`, with a say over the clamp (see
    /// `noise(_:_:clamped:)`). About 6 reads in 100 of the clamped field rest
    /// on an end.
    func noise(_ x: Double, _ y: Double, _ z: Double, clamped: Bool) -> Double {
        clamped ? perlin.value(x, y, z) : (perlin.unclampedSignedValue(x, y, z) + 1) / 2
    }

    /// 1D signed Perlin noise at `x`, with a say over the clamp. A line's
    /// field never leaves `-1...1`, so both answers are `signedNoise(x)`.
    func signedNoise(_ x: Double, clamped: Bool) -> Double {
        clamped ? perlin.signedValue(x) : perlin.unclampedSignedValue(x)
    }
    /// 2D signed Perlin noise at `(x, y)`, with a say over the clamp: with
    /// `clamped: false` it equals `signedNoise(x, y)` wherever that is
    /// strictly inside `-1...1`, and runs past the ends where that one rests,
    /// rarely as far as -2 and 2 (see `noise(_:_:clamped:)`).
    func signedNoise(_ x: Double, _ y: Double, clamped: Bool) -> Double {
        clamped ? perlin.signedValue(x, y) : perlin.unclampedSignedValue(x, y)
    }
    /// 3D signed Perlin noise at `(x, y, z)`, with a say over the clamp (see
    /// `signedNoise(_:_:clamped:)`).
    func signedNoise(_ x: Double, _ y: Double, _ z: Double, clamped: Bool) -> Double {
        clamped ? perlin.signedValue(x, y, z) : perlin.unclampedSignedValue(x, y, z)
    }

    /// Looping noise with a say over the clamp (see `noise(loop:radius:)` and
    /// `noise(_:_:clamped:)`). A lap still closes: the field is the same one,
    /// read before the cut.
    func noise(loop: Double, radius: Double = 1, clamped: Bool) -> Double {
        (signedNoise(loop: loop, radius: radius, clamped: clamped) + 1) / 2
    }
    /// 1D looping noise at `x` with a say over the clamp.
    func noise(_ x: Double, loop: Double, radius: Double = 1, clamped: Bool) -> Double {
        (signedNoise(x, loop: loop, radius: radius, clamped: clamped) + 1) / 2
    }
    /// 2D looping noise at `(x, y)` with a say over the clamp.
    func noise(_ x: Double, _ y: Double, loop: Double, radius: Double = 1, clamped: Bool) -> Double {
        (signedNoise(x, y, loop: loop, radius: radius, clamped: clamped) + 1) / 2
    }
    /// 3D looping noise at `(x, y, z)` with a say over the clamp.
    func noise(_ x: Double, _ y: Double, _ z: Double, loop: Double, radius: Double = 1, clamped: Bool) -> Double {
        (signedNoise(x, y, z, loop: loop, radius: radius, clamped: clamped) + 1) / 2
    }

    /// Signed looping noise with a say over the clamp (see
    /// `signedNoise(loop:radius:)` and `signedNoise(_:_:clamped:)`). This is
    /// the form for a position that should drift all lap and never rest at
    /// the end of its range.
    func signedNoise(loop: Double, radius: Double = 1, clamped: Bool) -> Double {
        let (cx, cy) = loopPoint(loop, radius)
        return clamped ? perlin.signedValue(cx, cy) : perlin.unclampedSignedValue(cx, cy)
    }
    /// 1D signed looping noise at `x` with a say over the clamp.
    func signedNoise(_ x: Double, loop: Double, radius: Double = 1, clamped: Bool) -> Double {
        let (cx, cy) = loopPoint(loop, radius)
        return clamped ? perlin.signedValue(x, cx, cy) : perlin.unclampedSignedValue(x, cx, cy)
    }
    /// 2D signed looping noise at `(x, y)` with a say over the clamp.
    func signedNoise(_ x: Double, _ y: Double, loop: Double, radius: Double = 1, clamped: Bool) -> Double {
        let (cx, cy) = loopPoint(loop, radius)
        return clamped ? perlin.signedValue(x, y, cx, cy) : perlin.unclampedSignedValue(x, y, cx, cy)
    }
    /// 3D signed looping noise at `(x, y, z)` with a say over the clamp.
    func signedNoise(_ x: Double, _ y: Double, _ z: Double, loop: Double, radius: Double = 1, clamped: Bool) -> Double {
        let (cx, cy) = loopPoint(loop, radius)
        return clamped ? perlin.signedValue(x, y, z, cx, cy) : perlin.unclampedSignedValue(x, y, z, cx, cy)
    }

    // MARK: Layered noise (fbm)

    /// 1D fractal (layered) noise in `0...1`: `octaves` samples of the field,
    /// each octave `lacunarity`× smaller in feature size and `gain`× lighter in
    /// weight, normalized so the sum stays in `0...1`. One call for the
    /// shape-plus-detail layering you'd otherwise sum by hand; `octaves: 1` is
    /// exactly `noise(x)`.
    func fbm(_ x: Double, octaves: Int = 4, gain: Double = 0.5, lacunarity: Double = 2) -> Double {
        fbmSum(octaves, gain, lacunarity) { f, at in perlin.value(x * f + at.x) }
    }
    /// 2D fractal noise at `(x, y)`, in `0...1` (see `fbm(_:octaves:gain:lacunarity:)`).
    /// At its default settings this is the shader library's `fbm(float2)`, and
    /// the 3D form its `fbm(float3)`.
    func fbm(_ x: Double, _ y: Double, octaves: Int = 4, gain: Double = 0.5, lacunarity: Double = 2) -> Double {
        fbmSum(octaves, gain, lacunarity) { f, at in perlin.value(x * f + at.x, y * f + at.y) }
    }
    /// 3D fractal noise at `(x, y, z)`, in `0...1` (see `fbm(_:octaves:gain:lacunarity:)`).
    func fbm(_ x: Double, _ y: Double, _ z: Double, octaves: Int = 4, gain: Double = 0.5, lacunarity: Double = 2) -> Double {
        fbmSum(octaves, gain, lacunarity) { f, at in perlin.value(x * f + at.x, y * f + at.y, z * f + at.z) }
    }
    /// 2D fractal noise that loops as `loop` runs `0...1`: every octave tours
    /// its own closed circle, so the layered field drifts and returns home each
    /// lap (see `noise(_:_:loop:radius:)`).
    func fbm(_ x: Double, _ y: Double, loop: Double, radius: Double = 1,
             octaves: Int = 4, gain: Double = 0.5, lacunarity: Double = 2) -> Double {
        fbmSum(octaves, gain, lacunarity) { f, at in
            let (cx, cy) = loopPoint(loop, radius * f)
            return perlin.value(x * f + at.x, y * f + at.y, cx, cy)
        }
    }
    /// 3D fractal noise that loops as `loop` runs `0...1`: every octave tours
    /// its own closed circle, so the layered volume drifts and returns home
    /// each lap (see `noise(_:_:_:loop:radius:)`).
    func fbm(_ x: Double, _ y: Double, _ z: Double, loop: Double, radius: Double = 1,
             octaves: Int = 4, gain: Double = 0.5, lacunarity: Double = 2) -> Double {
        fbmSum(octaves, gain, lacunarity) { f, at in
            let (cx, cy) = loopPoint(loop, radius * f)
            return perlin.value(x * f + at.x, y * f + at.y, z * f + at.z, cx, cy)
        }
    }

    /// Signed 1D fractal noise in `-1...1` (see `fbm(_:octaves:gain:lacunarity:)`).
    func signedFbm(_ x: Double, octaves: Int = 4, gain: Double = 0.5, lacunarity: Double = 2) -> Double {
        fbm(x, octaves: octaves, gain: gain, lacunarity: lacunarity) * 2 - 1
    }
    /// Signed 2D fractal noise in `-1...1` (see `fbm(_:_:octaves:gain:lacunarity:)`).
    func signedFbm(_ x: Double, _ y: Double, octaves: Int = 4, gain: Double = 0.5, lacunarity: Double = 2) -> Double {
        fbm(x, y, octaves: octaves, gain: gain, lacunarity: lacunarity) * 2 - 1
    }
    /// Signed 3D fractal noise in `-1...1` (see `fbm(_:_:_:octaves:gain:lacunarity:)`).
    func signedFbm(_ x: Double, _ y: Double, _ z: Double, octaves: Int = 4, gain: Double = 0.5, lacunarity: Double = 2) -> Double {
        fbm(x, y, z, octaves: octaves, gain: gain, lacunarity: lacunarity) * 2 - 1
    }
    /// Signed 2D looping fractal noise in `-1...1` (see `fbm(_:_:loop:radius:octaves:gain:lacunarity:)`).
    func signedFbm(_ x: Double, _ y: Double, loop: Double, radius: Double = 1,
                   octaves: Int = 4, gain: Double = 0.5, lacunarity: Double = 2) -> Double {
        fbm(x, y, loop: loop, radius: radius, octaves: octaves, gain: gain, lacunarity: lacunarity) * 2 - 1
    }
    /// Signed 3D looping fractal noise in `-1...1` (see `fbm(_:_:_:loop:radius:octaves:gain:lacunarity:)`).
    func signedFbm(_ x: Double, _ y: Double, _ z: Double, loop: Double, radius: Double = 1,
                   octaves: Int = 4, gain: Double = 0.5, lacunarity: Double = 2) -> Double {
        fbm(x, y, z, loop: loop, radius: radius, octaves: octaves, gain: gain, lacunarity: lacunarity) * 2 - 1
    }

    // MARK: Tiling noise

    /// 2D noise that tiles. As `u` and `v` each run `0...1` the sample tours a
    /// closed circle in *both* directions, so the field meets itself at every
    /// edge and a picture drawn from it repeats with no seam.
    ///
    /// This is what a picture wants whenever it will be repeated, and the case
    /// that catches people out is a projected one: `triplanarTextured(_:)`
    /// repeats its picture across the whole surface, so an ordinary
    /// `fbm(u * 8, v * 8)` map draws a straight line wherever the picture wraps.
    /// The mismatch is loudest in a normal map, where the two sides of the join
    /// light differently and the line reads as a crease.
    ///
    /// `detail` is roughly how many features fit across one tile, so it reads
    /// as the frequency you would otherwise multiply into the coordinates: a
    /// map written `fbm(u * 8, v * 8)` becomes `tilingFbm(u, v, detail: 8)` and
    /// keeps its grain.
    ///
    /// ```swift
    /// // filling a map, one texel at a time
    /// let u = (Double(x) + 0.5) / 512, v = (Double(y) + 0.5) / 512
    /// let shade = Color(white: tilingFbm(u, v, detail: 5, octaves: 5))
    /// ```
    ///
    /// Under the hood both directions use the 4D construction the looping
    /// forms use for time, spent on space twice instead.
    func tilingNoise(_ u: Double, _ v: Double, detail: Double = 4) -> Double {
        let (ux, uy) = tilePoint(u, detail)
        let (vx, vy) = tilePoint(v, detail)
        return perlin.value(ux, uy, vx, vy)
    }
    /// 2D signed tiling noise in `-1...1` (see `tilingNoise(_:_:detail:)`).
    func signedTilingNoise(_ u: Double, _ v: Double, detail: Double = 4) -> Double {
        let (ux, uy) = tilePoint(u, detail)
        let (vx, vy) = tilePoint(v, detail)
        return perlin.signedValue(ux, uy, vx, vy)
    }
    /// 2D fractal noise that tiles: every octave tours its own pair of closed
    /// circles, so the layered field still meets itself at every edge (see
    /// `tilingNoise(_:_:detail:)`).
    func tilingFbm(_ u: Double, _ v: Double, detail: Double = 4,
                   octaves: Int = 4, gain: Double = 0.5, lacunarity: Double = 2) -> Double {
        fbmSum(octaves, gain, lacunarity) { f, _ in
            let (ux, uy) = tilePoint(u, detail * f)
            let (vx, vy) = tilePoint(v, detail * f)
            return perlin.value(ux, uy, vx, vy)
        }
    }
    /// 2D signed tiling fractal noise in `-1...1` (see
    /// `tilingFbm(_:_:detail:octaves:gain:lacunarity:)`).
    func signedTilingFbm(_ u: Double, _ v: Double, detail: Double = 4,
                         octaves: Int = 4, gain: Double = 0.5, lacunarity: Double = 2) -> Double {
        tilingFbm(u, v, detail: detail, octaves: octaves, gain: gain, lacunarity: lacunarity) * 2 - 1
    }

    // MARK: Ridged and turbulence fbm

    /// 1D ridged fractal noise in `0...1`: fbm's mountainous sibling. Each
    /// octave folds the signed field into sharp creases (one minus the
    /// absolute value, squared), and an octave only contributes where the one
    /// below it was strong, so detail gathers on the ridge lines instead of
    /// filling the valleys (the multifractal feedback that makes terrain read
    /// as terrain). Same parameters as `fbm`; bright values are the ridges.
    func ridgedFbm(_ x: Double, octaves: Int = 4, gain: Double = 0.5, lacunarity: Double = 2) -> Double {
        ridgedSum(octaves, gain, lacunarity) { f, at in perlin.signedValue(x * f + at.x) }
    }
    /// 2D ridged fractal noise at `(x, y)`, in `0...1` (see `ridgedFbm(_:octaves:gain:lacunarity:)`).
    func ridgedFbm(_ x: Double, _ y: Double, octaves: Int = 4, gain: Double = 0.5, lacunarity: Double = 2) -> Double {
        ridgedSum(octaves, gain, lacunarity) { f, at in perlin.signedValue(x * f + at.x, y * f + at.y) }
    }
    /// 3D ridged fractal noise at `(x, y, z)`, in `0...1` (see `ridgedFbm(_:octaves:gain:lacunarity:)`).
    func ridgedFbm(_ x: Double, _ y: Double, _ z: Double, octaves: Int = 4, gain: Double = 0.5, lacunarity: Double = 2) -> Double {
        ridgedSum(octaves, gain, lacunarity) { f, at in perlin.signedValue(x * f + at.x, y * f + at.y, z * f + at.z) }
    }
    /// 2D ridged fractal noise that loops as `loop` runs `0...1` (see
    /// `fbm(_:_:loop:radius:octaves:gain:lacunarity:)` for the loop mechanics).
    func ridgedFbm(_ x: Double, _ y: Double, loop: Double, radius: Double = 1,
                   octaves: Int = 4, gain: Double = 0.5, lacunarity: Double = 2) -> Double {
        ridgedSum(octaves, gain, lacunarity) { f, at in
            let (cx, cy) = loopPoint(loop, radius * f)
            return perlin.signedValue(x * f + at.x, y * f + at.y, cx, cy)
        }
    }
    /// 3D ridged fractal noise that loops as `loop` runs `0...1` (see
    /// `fbm(_:_:_:loop:radius:octaves:gain:lacunarity:)` for the loop mechanics).
    func ridgedFbm(_ x: Double, _ y: Double, _ z: Double, loop: Double, radius: Double = 1,
                   octaves: Int = 4, gain: Double = 0.5, lacunarity: Double = 2) -> Double {
        ridgedSum(octaves, gain, lacunarity) { f, at in
            let (cx, cy) = loopPoint(loop, radius * f)
            return perlin.signedValue(x * f + at.x, y * f + at.y, z * f + at.z, cx, cy)
        }
    }

    /// 1D turbulence in `0...1`: fbm over the folded field (each octave takes
    /// the absolute value of the signed noise), so instead of rolling hills the
    /// layers pile into billows with creased seams, the classic basis for
    /// clouds, smoke, and marble. Same parameters as `fbm`.
    func turbulence(_ x: Double, octaves: Int = 4, gain: Double = 0.5, lacunarity: Double = 2) -> Double {
        fbmSum(octaves, gain, lacunarity) { f, at in Swift.abs(perlin.signedValue(x * f + at.x)) }
    }
    /// 2D turbulence at `(x, y)`, in `0...1` (see `turbulence(_:octaves:gain:lacunarity:)`).
    func turbulence(_ x: Double, _ y: Double, octaves: Int = 4, gain: Double = 0.5, lacunarity: Double = 2) -> Double {
        fbmSum(octaves, gain, lacunarity) { f, at in Swift.abs(perlin.signedValue(x * f + at.x, y * f + at.y)) }
    }
    /// 3D turbulence at `(x, y, z)`, in `0...1` (see `turbulence(_:octaves:gain:lacunarity:)`).
    func turbulence(_ x: Double, _ y: Double, _ z: Double, octaves: Int = 4, gain: Double = 0.5, lacunarity: Double = 2) -> Double {
        fbmSum(octaves, gain, lacunarity) { f, at in
            Swift.abs(perlin.signedValue(x * f + at.x, y * f + at.y, z * f + at.z))
        }
    }
    /// 2D turbulence that loops as `loop` runs `0...1` (see
    /// `fbm(_:_:loop:radius:octaves:gain:lacunarity:)` for the loop mechanics).
    func turbulence(_ x: Double, _ y: Double, loop: Double, radius: Double = 1,
                    octaves: Int = 4, gain: Double = 0.5, lacunarity: Double = 2) -> Double {
        fbmSum(octaves, gain, lacunarity) { f, at in
            let (cx, cy) = loopPoint(loop, radius * f)
            return Swift.abs(perlin.signedValue(x * f + at.x, y * f + at.y, cx, cy))
        }
    }
    /// 3D turbulence that loops as `loop` runs `0...1` (see
    /// `fbm(_:_:_:loop:radius:octaves:gain:lacunarity:)` for the loop mechanics).
    func turbulence(_ x: Double, _ y: Double, _ z: Double, loop: Double, radius: Double = 1,
                    octaves: Int = 4, gain: Double = 0.5, lacunarity: Double = 2) -> Double {
        fbmSum(octaves, gain, lacunarity) { f, at in
            let (cx, cy) = loopPoint(loop, radius * f)
            return Swift.abs(perlin.signedValue(x * f + at.x, y * f + at.y, z * f + at.z, cx, cy))
        }
    }

    // MARK: Domain warping

    /// 2D fbm sampled through two rounds of self-displacement: the field warps
    /// its own coordinates, then warps them again, which smears the layers into
    /// the flowing marble-and-cloud look no amount of plain layering produces.
    /// `warp` scales the displacement: 0 is exactly `fbm(x, y)`, 1 the classic
    /// strength, and beyond 1 the field tears into churn. The other parameters pass
    /// through to the underlying `fbm`.
    func warpedFbm(_ x: Double, _ y: Double, warp: Double = 1,
                   octaves: Int = 4, gain: Double = 0.5, lacunarity: Double = 2) -> Double {
        func layer(_ px: Double, _ py: Double) -> Double {
            fbm(px, py, octaves: octaves, gain: gain, lacunarity: lacunarity)
        }
        // No warp displaces nothing, so the four layers that would have
        // displaced it are not read.
        if warp == 0 { return layer(x, y) }
        let k = 4 * warp
        let qx = layer(x, y), qy = layer(x + 5.2, y + 1.3)
        let rx = layer(x + k * qx + 1.7, y + k * qy + 9.2)
        let ry = layer(x + k * qx + 8.3, y + k * qy + 2.8)
        return layer(x + k * rx, y + k * ry)
    }
    /// 2D warped fbm that loops as `loop` runs `0...1`: every layer of the
    /// warp tours the same closed circle, so the whole churning field drifts
    /// and returns home each lap (see `noise(loop:radius:)`).
    func warpedFbm(_ x: Double, _ y: Double, warp: Double = 1, loop: Double, radius: Double = 1,
                   octaves: Int = 4, gain: Double = 0.5, lacunarity: Double = 2) -> Double {
        func layer(_ px: Double, _ py: Double) -> Double {
            fbm(px, py, loop: loop, radius: radius, octaves: octaves, gain: gain, lacunarity: lacunarity)
        }
        if warp == 0 { return layer(x, y) }
        let k = 4 * warp
        let qx = layer(x, y), qy = layer(x + 5.2, y + 1.3)
        let rx = layer(x + k * qx + 1.7, y + k * qy + 9.2)
        let ry = layer(x + k * qx + 8.3, y + k * qy + 2.8)
        return layer(x + k * rx, y + k * ry)
    }

    /// The ridged accumulator: each octave's signed sample folds into a crease
    /// ((1 - |n|) squared), attenuated by how strong the previous octave's
    /// crease was (clamped at twice its value), summed under the same
    /// gain-per-octave weights as `fbmSum` and normalized to `0...1`. Each
    /// layer reads at its own place (see `LayerPlace`).
    private func ridgedSum(_ octaves: Int, _ gain: Double, _ lacunarity: Double,
                           _ sample: (_ frequency: Double, _ place: LayerPlace) -> Double) -> Double {
        let gain = Swift.max(0, gain)
        var sum = 0.0, weight = 0.0
        var amp = 1.0, frequency = 1.0, feedback = 1.0, layer = 0.0
        for _ in 0..<NoiseFields.layers(octaves) {
            // A layer with no weight adds nothing, and neither does any after
            // it. One that would carry the total weight past a Double (a gain
            // above 1 over many layers) ends the sum too, since the division
            // below would otherwise be by infinity.
            let total = weight + amp
            guard amp > 0, total.isFinite else { break }
            var signal = 1 - Swift.abs(sample(frequency, LayerPlace(layer: layer)))
            signal *= signal
            signal *= feedback
            sum += signal * amp
            weight = total
            feedback = Swift.min(Swift.max(signal * 2, 0), 1)
            amp *= gain
            frequency *= lacunarity
            layer += 1
        }
        return sum / weight
    }

    /// The point `loop` of the way around the sampling circle. `loop` wraps
    /// first (so 0 and 1 are the same point, exactly, and any lap closes), and
    /// the circle is centered off the integer lattice, where a lattice noise
    /// is livelier.
    private func loopPoint(_ loop: Double, _ radius: Double) -> (Double, Double) {
        let angle = fract(loop) * .tau
        return (0.5 + cos(angle) * radius, 0.5 + sin(angle) * radius)
    }

    /// A point on the circle one *tile* tours (see `tilingNoise(_:_:detail:)`).
    /// `detail` is the field distance the tile covers, so it becomes the
    /// circle's circumference rather than its radius, and the caller's number
    /// reads as a frequency: `detail: 8` tours the same 8 units of field that
    /// `fbm(u * 8, ...)` walks in a straight line.
    private func tilePoint(_ t: Double, _ detail: Double) -> (Double, Double) {
        loopPoint(t, detail / .tau)
    }

    /// How many layers a layered form sums for `octaves`: at least one, and
    /// no more than 256. Past that a layer's frequency has long outrun what a
    /// `Double` coordinate can tell apart, and a count read from a bad value
    /// (a parameter gone to a billion) would otherwise hold the frame for as
    /// long as it takes to walk it.
    internal static func layers(_ octaves: Int) -> Int { Swift.min(Swift.max(1, octaves), 256) }

    /// Where one layer of a layered sum reads the field, added to the layer's
    /// own scaled coordinates: layer `k` (the first is 0) sits `k` steps of
    /// `(31.416, 47.853, 12.679)` along.
    ///
    /// A gradient field is zero at every lattice point, and with each layer
    /// twice as fine as the last a whole-number point is a lattice point of
    /// every layer at once. Unmoved, the sum is exactly its middle value at
    /// every whole-number point, and around the origin every layer leans on
    /// the same corner. The step has a fraction on every axis, so a layer past
    /// the first is off the lattice wherever the first is on it, and a whole
    /// part of some tens of cells, so two layers read cells far apart
    /// everywhere but around the one point where their places meet. The
    /// first layer stays where it is: one layer is the field itself.
    ///
    /// The layers are moved and never turned, so each axis stays the caller's
    /// own: one that carries time, or one stretched on purpose, reads the
    /// same way in every layer.
    ///
    /// Three plain numbers on purpose: held as one SIMD value, moving a
    /// number in and out of its lanes costs a layered sample a tenth of its
    /// time.
    internal struct LayerPlace {
        var x: Double, y: Double, z: Double

        @inline(__always)
        init(layer: Double) {
            x = layer * 31.416; y = layer * 47.853; z = layer * 12.679
        }
    }

    /// The shared fbm accumulator: sums `octaves` samples, each taken at a
    /// `lacunarity`× higher frequency (the multiplier handed to `sample`) with
    /// a `gain`× lighter weight, normalized by the total weight so the result
    /// stays in `0...1`. `sample` is also handed the layer's place, which a
    /// form adds to its scaled x, y, and z (see `LayerPlace`). The tiling
    /// form has none of the three, each layer touring circles of its own
    /// size, and adds nothing.
    private func fbmSum(_ octaves: Int, _ gain: Double, _ lacunarity: Double,
                        _ sample: (_ frequency: Double, _ place: LayerPlace) -> Double) -> Double {
        let gain = Swift.max(0, gain)
        var sum = 0.0, weight = 0.0, amp = 1.0, frequency = 1.0, layer = 0.0
        for _ in 0..<NoiseFields.layers(octaves) {
            // The same two ends as the ridged sum: no weight left, or a total
            // weight a Double cannot hold.
            let total = weight + amp
            guard amp > 0, total.isFinite else { break }
            sum += amp * sample(frequency, LayerPlace(layer: layer))
            weight = total
            amp *= gain
            frequency *= lacunarity
            layer += 1
        }
        return sum / weight
    }

    /// A divergence-free 2D flow vector at `(x, y)`: the curl of the Perlin
    /// field. Because it has no sources or sinks, it reads as smooth, swirling
    /// flow, which makes it the go-to for flow fields. The returned `Vector2`
    /// points along the flow; take `.normalized` for just the direction. Sample
    /// on scaled-down coordinates (e.g. `x * 0.003`) for broad, gentle swirls.
    ///
    /// The field it turns is `noise` before its clamp (`clamped: false`), so
    /// the flow has no patches where it stands still: across the areas where
    /// `noise` sits flat on an end of its range, the field under the clamp
    /// goes on sloping. The flow rests only where that field is level, at
    /// single points and now and then along a short line through a cell.
    func curlNoise(_ x: Double, _ y: Double) -> Vector2 {
        let slope = perlin.gradient(x, y)
        return Vector2(slope.y, -slope.x)   // gradient rotated 90° = curl of a 2D field
    }
    /// `curlNoise` sampled at the point `p`.
    func curlNoise(_ p: Vector2) -> Vector2 { curlNoise(p.x, p.y) }

    /// A divergence-free 3D flow vector at `(x, y, z)`: the curl of a vector
    /// potential made of three copies of the Perlin field, each read at its own
    /// offset. The same construction as the 2D form one dimension up, and the
    /// same promise: the flow only ever swirls, never gathers or drains, so
    /// points carried by it stay evenly spread, and geometry bent by it bends
    /// as if a fluid had passed through. Not normalized, like the 2D form; take
    /// `.normalized` for the direction alone, and scale the coordinates down
    /// (`p * 0.5` on a scene a few units across) for broad, gentle swirls.
    ///
    /// ```swift
    /// let bent = p + curlNoise(p * 0.5) * 0.3       // nudge a vertex along the flow
    /// ```
    func curlNoise(_ x: Double, _ y: Double, _ z: Double) -> Vector3 {
        let a = perlin.gradient(x, y, z)
        let b = perlin.gradient(x + 31.4, y - 47.2, z + 12.9)
        let c = perlin.gradient(x - 71.1, y + 23.6, z - 58.3)
        // ∇ × (ψa, ψb, ψc), each component a difference of two partials.
        return Vector3(c.y - b.z, a.z - c.x, b.x - a.y)
    }
    /// `curlNoise` sampled at the point `p`.
    func curlNoise(_ p: Vector3) -> Vector3 { curlNoise(p.x, p.y, p.z) }
}

// The sketch's bare calls: each forwards to `noiseFields`, the value under them.
public extension Sketch {
    /// Seed the noise fields (`noise()`, `simplexNoise()`, `worley()`, and the
    /// fbm family) for reproducible runs.
    func noiseSeed(_ seed: Int) {
        noiseFields.reseed(seed)
        recordedNoiseSeed = seed
    }

    /// 1D Perlin noise at `x`, in `0...1` (see `NoiseFields`).
    func noise(_ x: Double) -> Double { noiseFields.noise(x) }
    /// 2D Perlin noise at `(x, y)`, in `0...1`.
    func noise(_ x: Double, _ y: Double) -> Double { noiseFields.noise(x, y) }
    /// 3D Perlin noise at `(x, y, z)`, in `0...1`.
    func noise(_ x: Double, _ y: Double, _ z: Double) -> Double { noiseFields.noise(x, y, z) }

    /// 1D signed Perlin noise at `x`, in `-1...1`.
    func signedNoise(_ x: Double) -> Double { noiseFields.signedNoise(x) }
    /// 2D signed Perlin noise at `(x, y)`, in `-1...1`.
    func signedNoise(_ x: Double, _ y: Double) -> Double { noiseFields.signedNoise(x, y) }
    /// 3D signed Perlin noise at `(x, y, z)`, in `-1...1`.
    func signedNoise(_ x: Double, _ y: Double, _ z: Double) -> Double { noiseFields.signedNoise(x, y, z) }

    /// Noise that loops as `loop` runs `0...1`, touring a closed circle through
    /// the field so a lap lands where it started (see `NoiseFields.noise(loop:radius:)`).
    func noise(loop: Double, radius: Double = 1) -> Double { noiseFields.noise(loop: loop, radius: radius) }
    /// 1D noise at `x` that loops as `loop` runs `0...1`.
    func noise(_ x: Double, loop: Double, radius: Double = 1) -> Double {
        noiseFields.noise(x, loop: loop, radius: radius)
    }
    /// 2D noise at `(x, y)` that loops as `loop` runs `0...1`.
    func noise(_ x: Double, _ y: Double, loop: Double, radius: Double = 1) -> Double {
        noiseFields.noise(x, y, loop: loop, radius: radius)
    }
    /// 3D noise at `(x, y, z)` that loops as `loop` runs `0...1`.
    func noise(_ x: Double, _ y: Double, _ z: Double, loop: Double, radius: Double = 1) -> Double {
        noiseFields.noise(x, y, z, loop: loop, radius: radius)
    }
    /// Signed looping noise in `-1...1` (see `noise(loop:radius:)`).
    func signedNoise(loop: Double, radius: Double = 1) -> Double {
        noiseFields.signedNoise(loop: loop, radius: radius)
    }
    /// 1D signed looping noise in `-1...1`.
    func signedNoise(_ x: Double, loop: Double, radius: Double = 1) -> Double {
        noiseFields.signedNoise(x, loop: loop, radius: radius)
    }
    /// 2D signed looping noise in `-1...1`.
    func signedNoise(_ x: Double, _ y: Double, loop: Double, radius: Double = 1) -> Double {
        noiseFields.signedNoise(x, y, loop: loop, radius: radius)
    }
    /// 3D signed looping noise in `-1...1`.
    func signedNoise(_ x: Double, _ y: Double, _ z: Double, loop: Double, radius: Double = 1) -> Double {
        noiseFields.signedNoise(x, y, z, loop: loop, radius: radius)
    }

    /// 1D Perlin noise at `x`, with a say over the clamp; a line's field never
    /// leaves `0...1`, so both answers are `noise(x)`.
    func noise(_ x: Double, clamped: Bool) -> Double { noiseFields.noise(x, clamped: clamped) }
    /// 2D Perlin noise at `(x, y)`. With `clamped: false` nothing is cut off:
    /// the value equals `noise(x, y)` wherever that is strictly between 0 and
    /// 1, and where `noise` rests on an end (about 4 reads in 100) this one
    /// keeps going, rarely as far as -0.5 and 1.5, so the clamp flattens no
    /// part of a curve drawn from it (see `NoiseFields.noise(_:_:clamped:)`).
    func noise(_ x: Double, _ y: Double, clamped: Bool) -> Double { noiseFields.noise(x, y, clamped: clamped) }
    /// 3D Perlin noise at `(x, y, z)`, with a say over the clamp.
    func noise(_ x: Double, _ y: Double, _ z: Double, clamped: Bool) -> Double {
        noiseFields.noise(x, y, z, clamped: clamped)
    }
    /// 1D signed Perlin noise at `x`, with a say over the clamp; a line's
    /// field never leaves `-1...1`.
    func signedNoise(_ x: Double, clamped: Bool) -> Double { noiseFields.signedNoise(x, clamped: clamped) }
    /// 2D signed Perlin noise at `(x, y)`: with `clamped: false`, rarely as
    /// far as -2 and 2 where `signedNoise(x, y)` rests on an end.
    func signedNoise(_ x: Double, _ y: Double, clamped: Bool) -> Double {
        noiseFields.signedNoise(x, y, clamped: clamped)
    }
    /// 3D signed Perlin noise at `(x, y, z)`, with a say over the clamp.
    func signedNoise(_ x: Double, _ y: Double, _ z: Double, clamped: Bool) -> Double {
        noiseFields.signedNoise(x, y, z, clamped: clamped)
    }
    /// Looping noise with a say over the clamp (see `noise(loop:radius:)`).
    func noise(loop: Double, radius: Double = 1, clamped: Bool) -> Double {
        noiseFields.noise(loop: loop, radius: radius, clamped: clamped)
    }
    /// 1D looping noise at `x` with a say over the clamp.
    func noise(_ x: Double, loop: Double, radius: Double = 1, clamped: Bool) -> Double {
        noiseFields.noise(x, loop: loop, radius: radius, clamped: clamped)
    }
    /// 2D looping noise at `(x, y)` with a say over the clamp.
    func noise(_ x: Double, _ y: Double, loop: Double, radius: Double = 1, clamped: Bool) -> Double {
        noiseFields.noise(x, y, loop: loop, radius: radius, clamped: clamped)
    }
    /// 3D looping noise at `(x, y, z)` with a say over the clamp.
    func noise(_ x: Double, _ y: Double, _ z: Double, loop: Double, radius: Double = 1, clamped: Bool) -> Double {
        noiseFields.noise(x, y, z, loop: loop, radius: radius, clamped: clamped)
    }
    /// Signed looping noise with a say over the clamp: the form for a
    /// position that should drift all lap and never rest at an end.
    func signedNoise(loop: Double, radius: Double = 1, clamped: Bool) -> Double {
        noiseFields.signedNoise(loop: loop, radius: radius, clamped: clamped)
    }
    /// 1D signed looping noise at `x` with a say over the clamp.
    func signedNoise(_ x: Double, loop: Double, radius: Double = 1, clamped: Bool) -> Double {
        noiseFields.signedNoise(x, loop: loop, radius: radius, clamped: clamped)
    }
    /// 2D signed looping noise at `(x, y)` with a say over the clamp.
    func signedNoise(_ x: Double, _ y: Double, loop: Double, radius: Double = 1, clamped: Bool) -> Double {
        noiseFields.signedNoise(x, y, loop: loop, radius: radius, clamped: clamped)
    }
    /// 3D signed looping noise at `(x, y, z)` with a say over the clamp.
    func signedNoise(_ x: Double, _ y: Double, _ z: Double, loop: Double, radius: Double = 1, clamped: Bool) -> Double {
        noiseFields.signedNoise(x, y, z, loop: loop, radius: radius, clamped: clamped)
    }

    /// 1D fractal (layered) noise in `0...1` (see `NoiseFields.fbm(_:octaves:gain:lacunarity:)`).
    func fbm(_ x: Double, octaves: Int = 4, gain: Double = 0.5, lacunarity: Double = 2) -> Double {
        noiseFields.fbm(x, octaves: octaves, gain: gain, lacunarity: lacunarity)
    }
    /// 2D fractal noise at `(x, y)`, in `0...1`.
    func fbm(_ x: Double, _ y: Double, octaves: Int = 4, gain: Double = 0.5, lacunarity: Double = 2) -> Double {
        noiseFields.fbm(x, y, octaves: octaves, gain: gain, lacunarity: lacunarity)
    }
    /// 3D fractal noise at `(x, y, z)`, in `0...1`.
    func fbm(_ x: Double, _ y: Double, _ z: Double, octaves: Int = 4, gain: Double = 0.5, lacunarity: Double = 2) -> Double {
        noiseFields.fbm(x, y, z, octaves: octaves, gain: gain, lacunarity: lacunarity)
    }
    /// 2D fractal noise that loops as `loop` runs `0...1`.
    func fbm(_ x: Double, _ y: Double, loop: Double, radius: Double = 1,
             octaves: Int = 4, gain: Double = 0.5, lacunarity: Double = 2) -> Double {
        noiseFields.fbm(x, y, loop: loop, radius: radius, octaves: octaves, gain: gain, lacunarity: lacunarity)
    }
    /// 3D fractal noise that loops as `loop` runs `0...1`.
    func fbm(_ x: Double, _ y: Double, _ z: Double, loop: Double, radius: Double = 1,
             octaves: Int = 4, gain: Double = 0.5, lacunarity: Double = 2) -> Double {
        noiseFields.fbm(x, y, z, loop: loop, radius: radius, octaves: octaves, gain: gain, lacunarity: lacunarity)
    }
    /// Signed 1D fractal noise in `-1...1`.
    func signedFbm(_ x: Double, octaves: Int = 4, gain: Double = 0.5, lacunarity: Double = 2) -> Double {
        noiseFields.signedFbm(x, octaves: octaves, gain: gain, lacunarity: lacunarity)
    }
    /// Signed 2D fractal noise in `-1...1`.
    func signedFbm(_ x: Double, _ y: Double, octaves: Int = 4, gain: Double = 0.5, lacunarity: Double = 2) -> Double {
        noiseFields.signedFbm(x, y, octaves: octaves, gain: gain, lacunarity: lacunarity)
    }
    /// Signed 3D fractal noise in `-1...1`.
    func signedFbm(_ x: Double, _ y: Double, _ z: Double, octaves: Int = 4, gain: Double = 0.5, lacunarity: Double = 2) -> Double {
        noiseFields.signedFbm(x, y, z, octaves: octaves, gain: gain, lacunarity: lacunarity)
    }
    /// Signed 2D looping fractal noise in `-1...1`.
    func signedFbm(_ x: Double, _ y: Double, loop: Double, radius: Double = 1,
                   octaves: Int = 4, gain: Double = 0.5, lacunarity: Double = 2) -> Double {
        noiseFields.signedFbm(x, y, loop: loop, radius: radius, octaves: octaves, gain: gain, lacunarity: lacunarity)
    }
    /// Signed 3D looping fractal noise in `-1...1`.
    func signedFbm(_ x: Double, _ y: Double, _ z: Double, loop: Double, radius: Double = 1,
                   octaves: Int = 4, gain: Double = 0.5, lacunarity: Double = 2) -> Double {
        noiseFields.signedFbm(x, y, z, loop: loop, radius: radius, octaves: octaves, gain: gain, lacunarity: lacunarity)
    }

    /// 2D noise that tiles: the field meets itself at every edge as `u` and `v`
    /// run `0...1` (see `NoiseFields.tilingNoise(_:_:detail:)`).
    func tilingNoise(_ u: Double, _ v: Double, detail: Double = 4) -> Double {
        noiseFields.tilingNoise(u, v, detail: detail)
    }
    /// 2D signed tiling noise in `-1...1`.
    func signedTilingNoise(_ u: Double, _ v: Double, detail: Double = 4) -> Double {
        noiseFields.signedTilingNoise(u, v, detail: detail)
    }
    /// 2D fractal noise that tiles.
    func tilingFbm(_ u: Double, _ v: Double, detail: Double = 4,
                   octaves: Int = 4, gain: Double = 0.5, lacunarity: Double = 2) -> Double {
        noiseFields.tilingFbm(u, v, detail: detail, octaves: octaves, gain: gain, lacunarity: lacunarity)
    }
    /// 2D signed tiling fractal noise in `-1...1`.
    func signedTilingFbm(_ u: Double, _ v: Double, detail: Double = 4,
                         octaves: Int = 4, gain: Double = 0.5, lacunarity: Double = 2) -> Double {
        noiseFields.signedTilingFbm(u, v, detail: detail, octaves: octaves, gain: gain, lacunarity: lacunarity)
    }

    /// 1D ridged fractal noise in `0...1`: creases as bright lines, detail on
    /// the crests (see `NoiseFields.ridgedFbm(_:octaves:gain:lacunarity:)`).
    func ridgedFbm(_ x: Double, octaves: Int = 4, gain: Double = 0.5, lacunarity: Double = 2) -> Double {
        noiseFields.ridgedFbm(x, octaves: octaves, gain: gain, lacunarity: lacunarity)
    }
    /// 2D ridged fractal noise at `(x, y)`, in `0...1`.
    func ridgedFbm(_ x: Double, _ y: Double, octaves: Int = 4, gain: Double = 0.5, lacunarity: Double = 2) -> Double {
        noiseFields.ridgedFbm(x, y, octaves: octaves, gain: gain, lacunarity: lacunarity)
    }
    /// 3D ridged fractal noise at `(x, y, z)`, in `0...1`.
    func ridgedFbm(_ x: Double, _ y: Double, _ z: Double, octaves: Int = 4, gain: Double = 0.5, lacunarity: Double = 2) -> Double {
        noiseFields.ridgedFbm(x, y, z, octaves: octaves, gain: gain, lacunarity: lacunarity)
    }
    /// 2D ridged fractal noise that loops as `loop` runs `0...1`.
    func ridgedFbm(_ x: Double, _ y: Double, loop: Double, radius: Double = 1,
                   octaves: Int = 4, gain: Double = 0.5, lacunarity: Double = 2) -> Double {
        noiseFields.ridgedFbm(x, y, loop: loop, radius: radius, octaves: octaves, gain: gain, lacunarity: lacunarity)
    }
    /// 3D ridged fractal noise that loops as `loop` runs `0...1`.
    func ridgedFbm(_ x: Double, _ y: Double, _ z: Double, loop: Double, radius: Double = 1,
                   octaves: Int = 4, gain: Double = 0.5, lacunarity: Double = 2) -> Double {
        noiseFields.ridgedFbm(x, y, z, loop: loop, radius: radius, octaves: octaves, gain: gain, lacunarity: lacunarity)
    }
    /// 1D turbulence in `0...1`: layered folded noise, billows with creased
    /// seams (see `NoiseFields.turbulence(_:octaves:gain:lacunarity:)`).
    func turbulence(_ x: Double, octaves: Int = 4, gain: Double = 0.5, lacunarity: Double = 2) -> Double {
        noiseFields.turbulence(x, octaves: octaves, gain: gain, lacunarity: lacunarity)
    }
    /// 2D turbulence at `(x, y)`, in `0...1`.
    func turbulence(_ x: Double, _ y: Double, octaves: Int = 4, gain: Double = 0.5, lacunarity: Double = 2) -> Double {
        noiseFields.turbulence(x, y, octaves: octaves, gain: gain, lacunarity: lacunarity)
    }
    /// 3D turbulence at `(x, y, z)`, in `0...1`.
    func turbulence(_ x: Double, _ y: Double, _ z: Double, octaves: Int = 4, gain: Double = 0.5, lacunarity: Double = 2) -> Double {
        noiseFields.turbulence(x, y, z, octaves: octaves, gain: gain, lacunarity: lacunarity)
    }
    /// 2D turbulence that loops as `loop` runs `0...1`.
    func turbulence(_ x: Double, _ y: Double, loop: Double, radius: Double = 1,
                    octaves: Int = 4, gain: Double = 0.5, lacunarity: Double = 2) -> Double {
        noiseFields.turbulence(x, y, loop: loop, radius: radius, octaves: octaves, gain: gain, lacunarity: lacunarity)
    }
    /// 3D turbulence that loops as `loop` runs `0...1`.
    func turbulence(_ x: Double, _ y: Double, _ z: Double, loop: Double, radius: Double = 1,
                    octaves: Int = 4, gain: Double = 0.5, lacunarity: Double = 2) -> Double {
        noiseFields.turbulence(x, y, z, loop: loop, radius: radius, octaves: octaves, gain: gain, lacunarity: lacunarity)
    }

    /// 2D domain-warped fbm: the field displaces its own coordinates, twice
    /// over (see `NoiseFields.warpedFbm(_:_:warp:octaves:gain:lacunarity:)`).
    func warpedFbm(_ x: Double, _ y: Double, warp: Double = 1,
                   octaves: Int = 4, gain: Double = 0.5, lacunarity: Double = 2) -> Double {
        noiseFields.warpedFbm(x, y, warp: warp, octaves: octaves, gain: gain, lacunarity: lacunarity)
    }
    /// 2D warped fbm that loops as `loop` runs `0...1`.
    func warpedFbm(_ x: Double, _ y: Double, warp: Double = 1, loop: Double, radius: Double = 1,
                   octaves: Int = 4, gain: Double = 0.5, lacunarity: Double = 2) -> Double {
        noiseFields.warpedFbm(x, y, warp: warp, loop: loop, radius: radius,
                              octaves: octaves, gain: gain, lacunarity: lacunarity)
    }

    /// A divergence-free 2D flow vector at `(x, y)`, the curl of the Perlin
    /// field (see `NoiseFields.curlNoise(_:_:)`).
    func curlNoise(_ x: Double, _ y: Double) -> Vector2 { noiseFields.curlNoise(x, y) }
    /// `curlNoise` sampled at the point `p`.
    func curlNoise(_ p: Vector2) -> Vector2 { noiseFields.curlNoise(p) }
    /// A divergence-free 3D flow vector at `(x, y, z)`, the curl of three offset
    /// copies of the field (see `NoiseFields.curlNoise(_:_:_:)`).
    func curlNoise(_ x: Double, _ y: Double, _ z: Double) -> Vector3 { noiseFields.curlNoise(x, y, z) }
    /// `curlNoise` sampled at the point `p`.
    func curlNoise(_ p: Vector3) -> Vector3 { noiseFields.curlNoise(p) }
}
