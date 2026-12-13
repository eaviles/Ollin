import Foundation

/// A small, fast, seedable PRNG (SplitMix64) backing `Sketch.random` /
/// `Sketch.randomSeed`. Lives on the `Sketch` instance rather than as global
/// mutable state. The default seed is entropy-based, so an unseeded sketch
/// varies per run; call `randomSeed(_:)` for reproducible output.
///
/// It's public so the seedable geometry generators (like `poissonDisk`) can be
/// driven reproducibly outside a `Sketch` too: hand one a seeded `SplitMix64`
/// and the same seed always yields the same result.
public struct SplitMix64: RandomNumberGenerator, Sendable {
    private var state: UInt64
    public init(seed: UInt64) { state = seed }
    public mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}

public extension Sketch {
    /// Seed the generator behind `random()` for reproducible runs: the same
    /// seed yields the same sequence. (Ollin's `random`/`noise` are their own
    /// implementations, so a seed reproduces Ollin's output.)
    func randomSeed(_ seed: Int) {
        rng = SplitMix64(seed: UInt64(bitPattern: Int64(seed)))
        recordedRandomSeed = seed
    }

    /// Seed *both* `random` and `noise` from one value, locking the whole
    /// sketch's randomness so it reproduces exactly. Use `randomSeed` or
    /// `noiseSeed` to reseed just one. This is also what picks the sketch's
    /// `variation`: calling it moves the whole run to that seed, whether from
    /// the sketch's own `setup()` or from a host navigating the seed space.
    func seed(_ seed: Int) {
        variation = seed
        randomSeed(seed)
        noiseSeed(seed)
    }

    /// A random `Double` in `0 ..< 1`.
    func random() -> Double { Double.random(in: 0 ..< 1, using: &rng) }

    /// A random `Double` from `0` up to `max` (the other way if `max` is negative).
    func random(_ max: Double) -> Double { random(0, max) }

    /// A random `Double` between `min` and `max` (order-independent).
    func random(_ min: Double, _ max: Double) -> Double {
        let lo = Swift.min(min, max), hi = Swift.max(min, max)
        guard lo < hi else { return lo }
        if (hi - lo).isFinite { return Double.random(in: lo ..< hi, using: &rng) }
        // A span wider than a Double holds (the two far ends of the range, or
        // an infinite bound) has no even draw of its own, and asking for one
        // stops the process. One draw in 0 ..< 1 placed between the two ends
        // answers instead: inside `lo ..< hi` for finite ends, and an
        // infinity or NaN when an end is infinite.
        let t = random()
        return lo * (1 - t) + hi * t
    }

    /// A random `Double` from a standard normal distribution (mean `0`, standard
    /// deviation `1`): most samples land within ±1, rarely past ±3. Each call
    /// takes one roll from the generator and keeps nothing between calls, so
    /// where the generator stands decides every value that follows, whatever
    /// other rolls come between.
    func randomGaussian() -> Double {
        // 52 bits and a half step: a probability strictly between 0 and 1
        // that a Double holds exactly, and the mirror image of the one the
        // complementary bits give.
        NormalCurve.quantile((Double(rng.next() >> 12) + 0.5) * 0x1p-52)
    }

    /// A random `Double` from a normal distribution with the given `mean` and
    /// `deviation` (standard deviation).
    func randomGaussian(mean: Double, deviation: Double) -> Double {
        mean + randomGaussian() * deviation
    }

    /// A random point inside `rect`, each coordinate uniform within the bounds.
    /// Handy for scattering: `randomVector(in: Rectangle(x: 0, y: 0, width: width, height: height))`.
    func randomVector(in rect: Rectangle) -> Vector2 {
        Vector2(random(rect.x, rect.x + rect.width),
                random(rect.y, rect.y + rect.height))
    }

    /// A random point in the annulus (ring) between `innerRadius` and
    /// `outerRadius`, centered on the origin, every part of the ring's area as
    /// likely as any other. Add a center to place it: e.g.
    /// `center + randomVector(innerRadius: 50, outerRadius: 100)`. An inner
    /// radius of `0` scatters over the whole disk.
    func randomVector(innerRadius: Double, outerRadius: Double) -> Vector2 {
        // Area grows with the square of the radius, so the roll is taken on
        // the square and rooted: a roll on the radius itself crowds the inner
        // edge, whose circle is the shorter one.
        let far = Swift.max(Swift.abs(innerRadius), Swift.abs(outerRadius))
        let near = Swift.min(Swift.abs(innerRadius), Swift.abs(outerRadius))
        let share = far > 0 ? near / far : 1   // a ring with no width takes no roll for its radius
        // The radius is held to the ring: the square of a small share can
        // round to zero, and its root can land a last place under the share.
        // The point is that radius along a unit direction, so its own length
        // sits within a few last places of the radius.
        let radius = Swift.min(Swift.max(far * random(share * share, 1).squareRoot(), near), far)
        let angle = random(.tau)
        return Vector2(cos(angle) * radius, sin(angle) * radius)
    }

    /// A random element of `choices`, each equally likely. The everyday
    /// palette pick: `fill(randomChoice(palette))`. Seeded like everything
    /// `random`, so `randomSeed` makes the picks reproducible. `choices` must
    /// not be empty.
    func randomChoice<T>(_ choices: [T]) -> T {
        precondition(!choices.isEmpty, "randomChoice needs at least one choice")
        return choices[Int.random(in: 0 ..< choices.count, using: &rng)]
    }

    /// A random element of `choices`, biased by `weights`: one non-negative
    /// weight per choice, in any scale (they need not sum to 1), and a choice
    /// weighted 0 is never picked. `randomChoice(palette, weights: [6, 3, 1])`
    /// picks the first color six times as often as the last.
    func randomChoice<T>(_ choices: [T], weights: [Double]) -> T {
        precondition(!choices.isEmpty, "randomChoice needs at least one choice")
        precondition(choices.count == weights.count,
                     "randomChoice needs one weight per choice")
        var weights = weights
        var total = weights.reduce(0, +)
        precondition(weights.allSatisfy { $0 >= 0 } && total > 0,
                     "randomChoice weights must be non-negative, with at least one above zero")
        // Weights whose sum a Double cannot hold, or whose sum sits below
        // the smallest normal number, where a roll lands on a handful of
        // steps and the shares come out wrong, are measured against the
        // largest of them first. An infinite weight outweighs every finite
        // one, the first of them when there are several.
        if !total.isFinite || total < Double.leastNormalMagnitude {
            if let certain = weights.firstIndex(where: { $0 == .infinity }) { return choices[certain] }
            let largest = weights.max() ?? 1
            weights = weights.map { $0 / largest }
            total = weights.reduce(0, +)
        }
        let roll = random(total)
        var cumulative = 0.0
        for (choice, weight) in zip(choices, weights) {
            cumulative += weight
            if roll < cumulative { return choice }
        }
        // Floating-point summation can leave the roll a hair past the last
        // threshold; land it on the final pickable choice.
        return choices[weights.lastIndex(where: { $0 > 0 })!]
    }

    /// The elements of `array` in a random order, drawn from the sketch's
    /// seeded generator, so a seeded shuffle reproduces. (An array's own
    /// `shuffled()` rolls the system's dice instead and differs every run.)
    func shuffled<T>(_ array: [T]) -> [T] {
        array.shuffled(using: &rng)
    }

    /// The sketch's own generator, for anything that takes a `using:`
    /// generator of its own. That is the whole standard library's randomness,
    /// and passing this is what keeps those calls on the sketch's seed:
    ///
    /// ```swift
    /// let pick = palette.randomElement(using: &randomness)
    /// let order = points.shuffled(using: &randomness)
    /// let roll = Int.random(in: 1 ... 6, using: &randomness)
    /// ```
    ///
    /// Written without `using:`, each of those rolls the system's dice and
    /// differs every run, which is the one quiet way a seeded sketch stops
    /// reproducing. It is also what the seedable generators take
    /// (`WaveFunctionCollapse.solve`, `LSystem.expanded`, `ShapeGrammar.run`,
    /// `WangTiles.fill`), so `variation` reaches them too.
    ///
    /// To *seed* it, call `randomSeed(_:)` or `seed(_:)`. Those also record
    /// the seed an export embeds in its recipe, where putting a generator
    /// here does not. This generator is all the sketch's rolls keep: every
    /// one of them, `randomGaussian()` included, reads it and nothing else,
    /// so a generator put here carries the whole sequence with it.
    ///
    /// A call handed `&randomness` rolls a copy and hands it back when it
    /// returns. A closure that call runs should not roll the sketch itself:
    /// both would start from the same place and repeat each other's values.
    var randomness: SplitMix64 {
        get { rng }
        set { rng = newValue }
    }
}

/// The standard normal curve, as the function a roll is put through to follow it.
enum NormalCurve {
    /// The value a standard normal falls below with probability `p`, for `p`
    /// strictly between 0 and 1. Three rational approximations cover the
    /// range (Wichura's algorithm AS 241, in its 16-digit form): one across
    /// the middle, in the squared distance from one half, and two for the
    /// tails, in the root of the tail probability's logarithm. The answer is
    /// good to about one part in 10^15, and a probability and its exact
    /// complement give a value and its negative.
    static func quantile(_ p: Double) -> Double {
        let q = p - 0.5
        guard abs(q) <= 0.425 else { return tail(q, p) }
        let r = 0.180625 - q * q
        let above = (((((((2.5090809287301226727e+3 * r + 3.3430575583588128105e+4) * r
            + 6.7265770927008700853e+4) * r + 4.5921953931549871457e+4) * r
            + 1.3731693765509461125e+4) * r + 1.9715909503065514427e+3) * r
            + 1.3314166789178437745e+2) * r + 3.3871328727963666080e+0)
        let below = (((((((5.2264952788528545610e+3 * r + 2.8729085735721942674e+4) * r
            + 3.9307895800092710610e+4) * r + 2.1213794301586595867e+4) * r
            + 5.3941960214247511077e+3) * r + 6.8718700749205790830e+2) * r
            + 4.2313330701600911252e+1) * r + 1)
        return q * above / below
    }

    /// The outer 15% of the curve, out of line so the middle stays short:
    /// the near tail down to a probability of e^-25, and the far tail past it.
    @inline(never)
    private static func tail(_ q: Double, _ p: Double) -> Double {
        var r = (-log(q < 0 ? p : 1 - p)).squareRoot()
        let above, below: Double
        if r <= 5 {
            r -= 1.6
            above = (((((((7.74545014278341407640e-4 * r + 2.27238449892691845833e-2) * r
                + 2.41780725177450611770e-1) * r + 1.27045825245236838258e+0) * r
                + 3.64784832476320460504e+0) * r + 5.76949722146069140550e+0) * r
                + 4.63033784615654529590e+0) * r + 1.42343711074968357734e+0)
            below = (((((((1.05075007164441684324e-9 * r + 5.47593808499534494600e-4) * r
                + 1.51986665636164571966e-2) * r + 1.48103976427480074590e-1) * r
                + 6.89767334985100004550e-1) * r + 1.67638483018380384940e+0) * r
                + 2.05319162663775882187e+0) * r + 1)
        } else {
            r -= 5
            above = (((((((2.01033439929228813265e-7 * r + 2.71155556874348757815e-5) * r
                + 1.24266094738807843860e-3) * r + 2.65321895265761230930e-2) * r
                + 2.96560571828504891230e-1) * r + 1.78482653991729133580e+0) * r
                + 5.46378491116411436990e+0) * r + 6.65790464350110377720e+0)
            below = (((((((2.04426310338993978564e-15 * r + 1.42151175831644588870e-7) * r
                + 1.84631831751005468180e-5) * r + 7.86869131145613259100e-4) * r
                + 1.48753612908506148525e-2) * r + 1.36929880922735805310e-1) * r
                + 5.99832206555887937690e-1) * r + 1)
        }
        return q < 0 ? -(above / below) : above / below
    }
}
