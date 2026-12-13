import Foundation

/// Seedable simplex noise (Ken Perlin's 2001 successor to his classic lattice
/// noise, implemented from Stefan Gustavson's description) backing
/// `Sketch.simplexNoise`. Where the classic field interpolates over squares,
/// simplex sums radial kernels over triangles (tetrahedra in 3D), so its grain
/// is more even in every direction, with none of the classic field's faint
/// axis-aligned bias. Output is contrast-calibrated and mapped like the Perlin
/// field's; a seed yields a reproducible field.
struct SimplexNoise: Sendable {
    /// The seed's tables, the ones the Perlin field reads (see `NoiseTables`).
    private(set) var tables: NoiseTables

    init(seed: UInt64) { tables = NoiseTables(seed: seed) }
    /// A field over tables already built (see `PerlinNoise.init(tables:)`).
    init(tables: NoiseTables) { self.tables = tables }
    mutating func reseed(_ seed: UInt64) { tables = NoiseTables(seed: seed) }

    /// The 12 gradient directions (the midpoints of a cube's edges), indexed by
    /// the corner hash. The standard set: even coverage, no axis favored.
    private static let grad3: [SIMD3<Double>] = [
        .init(1, 1, 0), .init(-1, 1, 0), .init(1, -1, 0), .init(-1, -1, 0),
        .init(1, 0, 1), .init(-1, 0, 1), .init(1, 0, -1), .init(-1, 0, -1),
        .init(0, 1, 1), .init(0, -1, 1), .init(0, 1, -1), .init(0, -1, -1),
    ]
    /// The gradient a hash picks, for the table `NoiseTables` decodes once a
    /// seed (a division per corner of every sample otherwise).
    static func gradient(of hash: Int) -> SIMD3<Double> { grad3[hash % 12] }

    /// Contrast gains: the raw kernel sums cluster inside `-1...1`, so each is
    /// stretched to fill black-to-white with only a few percent clipped at the
    /// extremes (the same calibration the Perlin field applies).
    private static let gain2 = 81.3
    private static let gain3 = 87.7

    /// Unsigned 2D simplex noise in `0...1`.
    func value(_ x: Double, _ y: Double) -> Double { (signedValue(x, y) + 1) / 2 }
    /// Unsigned 3D simplex noise in `0...1`.
    func value(_ x: Double, _ y: Double, _ z: Double) -> Double { (signedValue(x, y, z) + 1) / 2 }

    /// Signed 2D simplex noise in `-1...1`.
    ///
    /// Skew the plane so the triangular lattice becomes a square grid, find the
    /// cell and which of its two triangles holds the point, then sum a radial
    /// kernel times a hashed gradient at each of the three corners.
    func signedValue(_ x: Double, _ y: Double) -> Double {
        let f2 = 0.5 * (3.0.squareRoot() - 1)      // skew: square grid -> simplex
        let g2 = (3 - 3.0.squareRoot()) / 6        // unskew, back to the plane
        let s = (x + y) * f2
        let i = floor(x + s), j = floor(y + s)
        let t = (i + j) * g2
        let x0 = x - (i - t), y0 = y - (j - t)     // offsets from the near corner

        // Which triangle: lower (walk x first) or upper (walk y first).
        let i1 = x0 > y0 ? 1 : 0, j1 = 1 - i1
        let x1 = x0 - Double(i1) + g2, y1 = y0 - Double(j1) + g2
        let x2 = x0 - 1 + 2 * g2, y2 = y0 - 1 + 2 * g2

        let ii = PerlinNoise.cell(floored: i), jj = PerlinNoise.cell(floored: j)
        let n = tables.perm.withUnsafeBufferPointer { perm in
            tables.edgeGradients.withUnsafeBufferPointer { edge in
                corner2(x0, y0, edge[ii + perm[jj]])
                    + corner2(x1, y1, edge[ii + i1 + perm[jj + j1]])
                    + corner2(x2, y2, edge[ii + 1 + perm[jj + 1]])
            }
        }
        return Swift.max(-1, Swift.min(1, n * SimplexNoise.gain2))
    }

    /// Signed 3D simplex noise in `-1...1` (the 2D scheme one axis up: skew to
    /// a cubic grid, rank the offsets to pick one of the cell's six tetrahedra,
    /// sum the kernel at its four corners).
    func signedValue(_ x: Double, _ y: Double, _ z: Double) -> Double {
        let f3 = 1.0 / 3, g3 = 1.0 / 6
        let s = (x + y + z) * f3
        let i = floor(x + s), j = floor(y + s), k = floor(z + s)
        let t = (i + j + k) * g3
        let x0 = x - (i - t), y0 = y - (j - t), z0 = z - (k - t)

        // Rank the offsets: the descent order through the tetrahedron's corners.
        let i1: Int, j1: Int, k1: Int, i2: Int, j2: Int, k2: Int
        if x0 >= y0 {
            if y0 >= z0 { (i1, j1, k1, i2, j2, k2) = (1, 0, 0, 1, 1, 0) }
            else if x0 >= z0 { (i1, j1, k1, i2, j2, k2) = (1, 0, 0, 1, 0, 1) }
            else { (i1, j1, k1, i2, j2, k2) = (0, 0, 1, 1, 0, 1) }
        } else {
            if y0 < z0 { (i1, j1, k1, i2, j2, k2) = (0, 0, 1, 0, 1, 1) }
            else if x0 < z0 { (i1, j1, k1, i2, j2, k2) = (0, 1, 0, 0, 1, 1) }
            else { (i1, j1, k1, i2, j2, k2) = (0, 1, 0, 1, 1, 0) }
        }

        let x1 = x0 - Double(i1) + g3, y1 = y0 - Double(j1) + g3, z1 = z0 - Double(k1) + g3
        let x2 = x0 - Double(i2) + 2 * g3, y2 = y0 - Double(j2) + 2 * g3, z2 = z0 - Double(k2) + 2 * g3
        let x3 = x0 - 1 + 3 * g3, y3 = y0 - 1 + 3 * g3, z3 = z0 - 1 + 3 * g3

        let ii = PerlinNoise.cell(floored: i), jj = PerlinNoise.cell(floored: j), kk = PerlinNoise.cell(floored: k)
        let n = tables.perm.withUnsafeBufferPointer { perm in
            tables.edgeGradients.withUnsafeBufferPointer { edge in
                corner3(x0, y0, z0, edge[ii + perm[jj + perm[kk]]])
                    + corner3(x1, y1, z1, edge[ii + i1 + perm[jj + j1 + perm[kk + k1]]])
                    + corner3(x2, y2, z2, edge[ii + i2 + perm[jj + j2 + perm[kk + k2]]])
                    + corner3(x3, y3, z3, edge[ii + 1 + perm[jj + 1 + perm[kk + 1]]])
            }
        }
        return Swift.max(-1, Swift.min(1, n * SimplexNoise.gain3))
    }

    /// One corner's contribution: a radial falloff kernel (fourth power of
    /// `0.5 - distance squared`, zero beyond its ring) times the hashed
    /// gradient's pull. The kernel reaches zero exactly at the ring, so
    /// corners switch on and off with no seam.
    @inline(__always)
    private func corner2(_ x: Double, _ y: Double, _ g: SIMD3<Double>) -> Double {
        var t = 0.5 - x * x - y * y
        if t < 0 { return 0 }
        t *= t
        return t * t * (g.x * x + g.y * y)
    }

    @inline(__always)
    private func corner3(_ x: Double, _ y: Double, _ z: Double, _ g: SIMD3<Double>) -> Double {
        var t = 0.5 - x * x - y * y - z * z
        if t < 0 { return 0 }
        t *= t
        return t * t * (g.x * x + g.y * y + g.z * z)
    }
}

/// Seedable cellular noise (Steven Worley's texture basis) backing
/// `Sketch.worley`. Space is divided into unit cells, each holding one hashed
/// feature point; the value at a sample is the distance to the nearest point
/// (or the second nearest, or the gap between the two), which reads as organic
/// cells: stone, foam, cracked earth, water caustics.
struct WorleyNoise: Sendable {
    private var seed: UInt64

    init(seed: UInt64) { self.seed = seed }
    mutating func reseed(_ seed: UInt64) { self.seed = seed }

    /// The jitter a call asked for, held to `0...1`. One that is not a number
    /// reads as the default, fully organic, since it would otherwise put every
    /// feature point nowhere and the distance at infinity.
    static func jitter(_ jitter: Double) -> Double {
        jitter.isNaN ? 1 : min(max(jitter, 0), 1)
    }

    /// Distances to the nearest and second-nearest feature points in 2D.
    ///
    /// The search is exact. A feature point can sit anywhere in its cell, so
    /// the two nearest are almost always in the 3x3 cells around the sample,
    /// and now and then one is not: the second-nearest sits two cells away
    /// about once in 9,000 samples and the nearest itself about once in
    /// 480,000, and a search that stops at the 3x3 shows that as a seam, in
    /// the `.second` and `.border` readings above all. So the 3x3 is
    /// read first, and the ring of cells two away only when the
    /// second-nearest found is far enough out for a point there to beat it
    /// (`widened`). Three cells away is never needed: the second-nearest is
    /// always under 2, and nothing three cells off is.
    ///
    /// Squared distances are compared, and the two winners rooted at the end.
    /// The root keeps order, so these are the numbers a root per cell gives.
    func distances(_ x: Double, _ y: Double, jitter: Double) -> (Double, Double) {
        // A coordinate that is not a number has no nearest point, and the
        // answer says so: it is not a number either.
        guard x.isFinite, y.isFinite else { return (.nan, .nan) }
        let xi = floor(x), yi = floor(y)
        let fx = x - xi, fy = y - yi
        let cx = PerlinNoise.wholeCell(xi), cy = PerlinNoise.wholeCell(yi)
        var f1 = Double.infinity, f2 = Double.infinity
        for dy in -1...1 {
            for dx in -1...1 {
                let h = cellHash(cx + dx, cy + dy, 0)
                let px = Double(dx) + point01(h, 0, jitter) - fx
                let py = Double(dy) + point01(h, 1, jitter) - fy
                let d = px * px + py * py
                if d < f1 { f2 = f1; f1 = d } else if d < f2 { f2 = d }
            }
        }
        if f2 > Self.ringReach(jitter) { return widened(x, y, jitter, f1, f2) }
        return (f1.squareRoot(), f2.squareRoot())
    }

    /// Distances to the nearest and second-nearest feature points in 3D, by
    /// the same exact search: the 3x3x3 cells around the sample, then the
    /// shell two cells away when the second-nearest could be there. It is
    /// there about one sample in 30,000, and the nearest itself about one in
    /// 600,000.
    func distances(_ x: Double, _ y: Double, _ z: Double, jitter: Double) -> (Double, Double) {
        guard x.isFinite, y.isFinite, z.isFinite else { return (.nan, .nan) }
        let xi = floor(x), yi = floor(y), zi = floor(z)
        let fx = x - xi, fy = y - yi, fz = z - zi
        let cx = PerlinNoise.wholeCell(xi), cy = PerlinNoise.wholeCell(yi), cz = PerlinNoise.wholeCell(zi)
        var f1 = Double.infinity, f2 = Double.infinity
        for dz in -1...1 {
            for dy in -1...1 {
                for dx in -1...1 {
                    let h = cellHash(cx + dx, cy + dy, cz + dz)
                    let px = Double(dx) + point01(h, 0, jitter) - fx
                    let py = Double(dy) + point01(h, 1, jitter) - fy
                    let pz = Double(dz) + point01(h, 2, jitter) - fz
                    let d = px * px + py * py + pz * pz
                    if d < f1 { f2 = f1; f1 = d } else if d < f2 { f2 = d }
                }
            }
        }
        if f2 > Self.ringReach(jitter) { return widened(x, y, z, jitter, f1, f2) }
        return (f1.squareRoot(), f2.squareRoot())
    }

    /// The square of the least distance a feature point two cells away can
    /// be from a sample, wherever in its cell the sample sits. A point of the
    /// cell two to the right is at least `1 + low` off and a point of the
    /// cell two to the left at least `2 - high`, `low` and `high` being the
    /// ends of the span a cell's point keeps to. A second-nearest no farther
    /// than this cannot be beaten from the ring, so the ring is not read.
    /// Worked out with the arithmetic a point's own distance uses, so it
    /// never rounds above one.
    @inline(__always)
    private static func ringReach(_ jitter: Double) -> Double {
        let low = 0.5 + (0 - 0.5) * jitter, high = 0.5 + (1 - 0.5) * jitter
        let least = Swift.min((2 + low) - 1, -(-2 + high))
        return least * least
    }

    /// The 2D search carried on into the ring of cells two away, from the
    /// squared distances the 3x3 found. Each cell and row of the ring is
    /// skipped when its nearest possible point is no nearer than the
    /// second-nearest so far.
    ///
    /// It takes the sample and works the cell out again, and it is a call of
    /// its own: about two samples in a hundred come here, and anything the
    /// 3x3 loop would have to keep for this, or any of this inlined beside
    /// it, slows every sample that never does.
    @inline(never)
    private func widened(_ x: Double, _ y: Double, _ jitter: Double,
                         _ near1: Double, _ near2: Double) -> (Double, Double) {
        let xi = floor(x), yi = floor(y)
        let fx = x - xi, fy = y - yi
        let cx = PerlinNoise.wholeCell(xi), cy = PerlinNoise.wholeCell(yi)
        let nearX = Self.nearest(fx, jitter), nearY = Self.nearest(fy, jitter)
        var f1 = near1, f2 = near2
        for j in 0 ..< 5 {
            let rowNear = nearY[j]
            if rowNear >= f2 { continue }
            let dy = Self.offset(j)
            for i in 0 ..< 5 where i > 2 || j > 2 {
                if nearX[i] + rowNear >= f2 { continue }
                let dx = Self.offset(i)
                let h = cellHash(cx + dx, cy + dy, 0)
                let px = Double(dx) + point01(h, 0, jitter) - fx
                let py = Double(dy) + point01(h, 1, jitter) - fy
                let d = px * px + py * py
                if d < f1 { f2 = f1; f1 = d } else if d < f2 { f2 = d }
            }
        }
        return (f1.squareRoot(), f2.squareRoot())
    }

    /// The 3D search carried on into the shell of cells two away, the same
    /// way, with whole slabs skipped as well.
    @inline(never)
    private func widened(_ x: Double, _ y: Double, _ z: Double, _ jitter: Double,
                         _ near1: Double, _ near2: Double) -> (Double, Double) {
        let xi = floor(x), yi = floor(y), zi = floor(z)
        let fx = x - xi, fy = y - yi, fz = z - zi
        let cx = PerlinNoise.wholeCell(xi), cy = PerlinNoise.wholeCell(yi), cz = PerlinNoise.wholeCell(zi)
        let nearX = Self.nearest(fx, jitter), nearY = Self.nearest(fy, jitter), nearZ = Self.nearest(fz, jitter)
        var f1 = near1, f2 = near2
        for k in 0 ..< 5 {
            let slabNear = nearZ[k]
            if slabNear >= f2 { continue }
            let dz = Self.offset(k)
            for j in 0 ..< 5 {
                let rowNear = nearY[j]
                if rowNear + slabNear >= f2 { continue }
                let dy = Self.offset(j)
                for i in 0 ..< 5 where i > 2 || j > 2 || k > 2 {
                    // Summed in the order a point's own distance is, so a
                    // cell is never skipped on a rounding the point escapes.
                    if (nearX[i] + rowNear) + slabNear >= f2 { continue }
                    let dx = Self.offset(i)
                    let h = cellHash(cx + dx, cy + dy, cz + dz)
                    let px = Double(dx) + point01(h, 0, jitter) - fx
                    let py = Double(dy) + point01(h, 1, jitter) - fy
                    let pz = Double(dz) + point01(h, 2, jitter) - fz
                    let d = px * px + py * py + pz * pz
                    if d < f1 { f2 = f1; f1 = d } else if d < f2 { f2 = d }
                }
            }
        }
        return (f1.squareRoot(), f2.squareRoot())
    }

    /// The cell offsets the widened search visits along one axis, by index:
    /// 0, -1, 1, -2, 2. The first three are the 3x3's own, so an index past 2
    /// on any axis is a cell of the ring.
    @inline(__always)
    private static func offset(_ index: Int) -> Int {
        (index & 1 == 1 ? -1 : 1) * ((index + 1) >> 1)
    }

    /// Along one axis, the square of the least distance from a sample `f` of
    /// the way across its cell to any feature point of the cell `offset(i)`
    /// away, for the five offsets. A cell's point sits between `0.5 - jitter
    /// / 2` and `0.5 + jitter / 2` of the way across it, so this is the gap
    /// to that span. Each is worked out with the arithmetic a point's own
    /// distance uses, so it never rounds above a distance it bounds.
    @inline(__always)
    private static func nearest(_ f: Double, _ jitter: Double) -> SIMD8<Double> {
        let low = 0.5 + (0 - 0.5) * jitter, high = 0.5 + (1 - 0.5) * jitter
        let own = f < low ? low - f : (f > high ? high - f : 0)
        let before1 = -1 + high - f, after1 = 1 + low - f
        let before2 = -2 + high - f, after2 = 2 + low - f
        return SIMD8(own * own, before1 * before1, after1 * after1, before2 * before2, after2 * after2, 0, 0, 0)
    }

    /// One cell's feature-point coordinate on `axis`, `jitter` of the way from
    /// the cell center toward fully random placement (21 bits of the hash per
    /// axis, plenty of resolution for a position).
    func point01(_ hash: UInt64, _ axis: Int, _ jitter: Double) -> Double {
        let bits = (hash >> (21 * UInt64(axis))) & 0x1F_FFFF
        return 0.5 + (Self.unit(bits) - 0.5) * jitter
    }

    /// `bits / 0x1F_FFFF` for a 21-bit `bits`, rounded as the division rounds
    /// it, without dividing: a search places two or three coordinates in each
    /// of nine or twenty-seven cells, and a division for each is the slowest
    /// thing it would do.
    ///
    /// In binary the quotient is `bits` written over and over, 21 bits at a
    /// time. Three copies and one bit under them fill 64, and the conversion
    /// rounds those to the 53 a `Double` keeps. The bit under them stands for
    /// every copy past the third: it is set when the rounding reaches into the
    /// third copy (`bits` of 12 bits or more), where what follows is never
    /// zero and so never a tie, and it stays clear below that, where the three
    /// copies fit whole and the fourth begins with zeros.
    @inline(__always) static func unit(_ bits: UInt64) -> Double {
        let copies = bits &* 0x0000_0400_0020_0001
        let more: UInt64 = bits > 0x7FF ? 1 : 0
        return Double((copies << 1) | more) * 0x1p-64
    }

    /// A well-mixed 64-bit hash of a cell and the seed (odd-constant spreads
    /// per axis, then the SplitMix64 finalizer to decorrelate neighbors).
    ///
    /// Each negative coordinate adds a constant of its own (the fractional
    /// bits of the square roots of 2, 3, and 5). Without them a cell shares
    /// its key with the mirror cell that has two of its coordinates negated
    /// (in the plane, the cell opposite it through the origin) whenever those
    /// two end in the same number of zero bits, a third of the plane's cells:
    /// negating a coordinate negates its product, and two negated products
    /// exclusive-or to what the plain ones do. A cell with no negative
    /// coordinate takes no constant, and keeps the key it had. The term is one
    /// shift and one mask an axis, so a search works it out once a row.
    func cellHash(_ cx: Int, _ cy: Int, _ cz: Int) -> UInt64 {
        var h = seed
        h ^= UInt64(bitPattern: Int64(cx)) &* 0x9E37_79B9_7F4A_7C15
        h ^= UInt64(bitPattern: Int64(cy)) &* 0xC2B2_AE3D_27D4_EB4F
        h ^= UInt64(bitPattern: Int64(cz)) &* 0x1656_67B1_9E37_79F9
        h ^= UInt64(bitPattern: Int64(cx) >> 63) & 0x6A09_E667_F3BC_C908
        h ^= UInt64(bitPattern: Int64(cy) >> 63) & 0xBB67_AE85_84CA_A73B
        h ^= UInt64(bitPattern: Int64(cz) >> 63) & 0x3C6E_F372_FE94_F82B
        h ^= h >> 30
        h &*= 0xBF58_476D_1CE4_E5B9
        h ^= h >> 27
        h &*= 0x94D0_49BB_1331_11EB
        h ^= h >> 31
        return h
    }
}

/// Which reading `worley(...)` returns from its cell distances.
public enum WorleyFeature: Sendable {
    /// Distance to the nearest feature point: the classic cell field, dark at
    /// each cell's core and brightening toward its walls.
    case nearest
    /// Distance to the second-nearest point: a blunter, plateaued field that
    /// stays bright across cell interiors.
    case second
    /// The gap between the two (second minus nearest): zero exactly on the
    /// borders between cells, so low values trace the cell walls (threshold it
    /// for crack and vein line work).
    case border
}

// The variant family, on the value. `Sketch` forwards these too (below).
public extension NoiseFields {
    // MARK: Simplex noise

    /// 1D simplex noise at `x`, in `0...1`. A different flavor of the same
    /// idea as `noise()`: smooth, seeded, organic; its grain is more even in
    /// every direction (the classic field carries a faint bias along its grid
    /// axes), and its texture reads slightly crisper at the same scale. Same
    /// seed (`noiseSeed`), separate field, so the two do not correlate.
    func simplexNoise(_ x: Double) -> Double { simplex.value(x, 0) }
    /// 2D simplex noise at `(x, y)`, in `0...1` (see `simplexNoise(_:)`).
    func simplexNoise(_ x: Double, _ y: Double) -> Double { simplex.value(x, y) }
    /// 3D simplex noise at `(x, y, z)`, in `0...1` (see `simplexNoise(_:)`).
    func simplexNoise(_ x: Double, _ y: Double, _ z: Double) -> Double { simplex.value(x, y, z) }

    /// 1D signed simplex noise at `x`, in `-1...1` (see `simplexNoise(_:)`).
    func signedSimplexNoise(_ x: Double) -> Double { simplex.signedValue(x, 0) }
    /// 2D signed simplex noise at `(x, y)`, in `-1...1` (see `simplexNoise(_:)`).
    func signedSimplexNoise(_ x: Double, _ y: Double) -> Double { simplex.signedValue(x, y) }
    /// 3D signed simplex noise at `(x, y, z)`, in `-1...1` (see `simplexNoise(_:)`).
    func signedSimplexNoise(_ x: Double, _ y: Double, _ z: Double) -> Double { simplex.signedValue(x, y, z) }

    // MARK: Worley (cellular) noise

    /// 2D cellular noise at `(x, y)`: the distance to the nearest of a field
    /// of seeded feature points, one per unit cell, which shades space into
    /// organic cells (stone, foam, cracked earth). Roughly `0...1`: zero at
    /// each cell's core, rising toward its walls, occasionally a little above
    /// 1 where cells run sparse. `feature` picks the reading (see
    /// `WorleyFeature`); `jitter` runs the cells from a regular grid (0) to
    /// fully organic (1). Sample on scaled-down coordinates (`x * 0.01`) just
    /// like `noise()`; seeded by `noiseSeed`.
    func worley(_ x: Double, _ y: Double,
                feature: WorleyFeature = .nearest, jitter: Double = 1) -> Double {
        let (f1, f2) = worleyNoise.distances(x, y, jitter: WorleyNoise.jitter(jitter))
        return worleyReading(f1, f2, feature)
    }

    /// 3D cellular noise at `(x, y, z)` (see `worley(_:_:feature:jitter:)`).
    /// Drift `z` over time and the cells bubble and reform in place.
    func worley(_ x: Double, _ y: Double, _ z: Double,
                feature: WorleyFeature = .nearest, jitter: Double = 1) -> Double {
        let (f1, f2) = worleyNoise.distances(x, y, z, jitter: WorleyNoise.jitter(jitter))
        return worleyReading(f1, f2, feature)
    }

    private func worleyReading(_ f1: Double, _ f2: Double, _ feature: WorleyFeature) -> Double {
        switch feature {
        case .nearest: return f1
        case .second: return f2
        case .border: return f2 - f1
        }
    }
}

// The sketch's bare calls: each forwards to `noiseFields`.
public extension Sketch {
    /// 1D simplex noise at `x`, in `0...1`: smooth, seeded, even in every
    /// direction (see `NoiseFields.simplexNoise(_:)`).
    func simplexNoise(_ x: Double) -> Double { noiseFields.simplexNoise(x) }
    /// 2D simplex noise at `(x, y)`, in `0...1`.
    func simplexNoise(_ x: Double, _ y: Double) -> Double { noiseFields.simplexNoise(x, y) }
    /// 3D simplex noise at `(x, y, z)`, in `0...1`.
    func simplexNoise(_ x: Double, _ y: Double, _ z: Double) -> Double { noiseFields.simplexNoise(x, y, z) }
    /// 1D signed simplex noise at `x`, in `-1...1`.
    func signedSimplexNoise(_ x: Double) -> Double { noiseFields.signedSimplexNoise(x) }
    /// 2D signed simplex noise at `(x, y)`, in `-1...1`.
    func signedSimplexNoise(_ x: Double, _ y: Double) -> Double { noiseFields.signedSimplexNoise(x, y) }
    /// 3D signed simplex noise at `(x, y, z)`, in `-1...1`.
    func signedSimplexNoise(_ x: Double, _ y: Double, _ z: Double) -> Double { noiseFields.signedSimplexNoise(x, y, z) }

    /// 2D cellular noise at `(x, y)`: the distance to the nearest seeded
    /// feature point, which shades space into cells (see `NoiseFields.worley(_:_:feature:jitter:)`).
    func worley(_ x: Double, _ y: Double,
                feature: WorleyFeature = .nearest, jitter: Double = 1) -> Double {
        noiseFields.worley(x, y, feature: feature, jitter: jitter)
    }
    /// 3D cellular noise at `(x, y, z)`; drift `z` and the cells reform in place.
    func worley(_ x: Double, _ y: Double, _ z: Double,
                feature: WorleyFeature = .nearest, jitter: Double = 1) -> Double {
        noiseFields.worley(x, y, z, feature: feature, jitter: jitter)
    }
}
