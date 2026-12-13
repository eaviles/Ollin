import Testing
import Foundation
@testable import Ollin

/// The seeded choice helpers: reproducibility under a seed, weight semantics
/// (zero never picked, bias holds), and the shuffle being a true permutation.
@Suite
@MainActor
struct RandomTests {

    @Test func seededChoicesReproduce() {
        let a = Sketch(), b = Sketch()
        a.randomSeed(42)
        b.randomSeed(42)
        let items = ["ink", "coral", "gold", "teal"]
        for _ in 0..<50 {
            #expect(a.randomChoice(items) == b.randomChoice(items))
        }
        for _ in 0..<50 {
            #expect(a.randomChoice(items, weights: [6, 3, 1, 0.5])
                == b.randomChoice(items, weights: [6, 3, 1, 0.5]))
        }
        #expect(a.shuffled(items) == b.shuffled(items))
    }

    @Test func uniformChoiceReachesEveryElement() {
        let sketch = Sketch()
        sketch.randomSeed(7)
        let items = [0, 1, 2, 3]
        var seen = Set<Int>()
        for _ in 0..<200 {
            seen.insert(sketch.randomChoice(items))
        }
        #expect(seen == Set(items))
    }

    @Test func zeroWeightIsNeverPicked() {
        let sketch = Sketch()
        sketch.randomSeed(3)
        for _ in 0..<500 {
            #expect(sketch.randomChoice(["a", "b", "c"], weights: [0, 1, 0]) == "b")
        }
    }

    @Test func weightsBiasTheOdds() {
        let sketch = Sketch()
        sketch.randomSeed(11)
        var first = 0
        for _ in 0..<1000 where sketch.randomChoice([1, 2], weights: [9, 1]) == 1 {
            first += 1
        }
        #expect(first > 800 && first < 980)   // ~900 expected; deterministic under the seed
    }

    @Test func shuffledIsASeededPermutation() {
        let sketch = Sketch()
        let items = Array(1...20)
        sketch.randomSeed(5)
        let once = sketch.shuffled(items)
        sketch.randomSeed(5)
        let again = sketch.shuffled(items)
        #expect(once == again)
        #expect(once.sorted() == items)
        #expect(once != items)   // seed 5 happens not to be the identity permutation
    }

    @Test func zeroWidthRangeReturnsItsBoundWithoutConsumingARoll() {
        // Load-bearing for seeded sketches (documented in Docs/Generators/Random.md):
        // an empty range short-circuits, so parameter-scaled jitter should roll
        // random(-1, 1) * amount to keep the draw sequence stable at zero.
        let a = Sketch(), b = Sketch()
        a.randomSeed(9)
        b.randomSeed(9)
        #expect(a.random(5, 5) == 5)
        #expect(a.random() == b.random())   // the zero-width call drew nothing
    }

    // MARK: The generator itself

    @Test func randomnessCarriesTheSketchSeedIntoTheStandardLibrary() {
        let a = Sketch(), b = Sketch()
        a.randomSeed(11)
        b.randomSeed(11)
        let items = ["ink", "coral", "gold", "teal"]
        for _ in 0..<50 {
            #expect(items.randomElement(using: &a.randomness)
                == items.randomElement(using: &b.randomness))
            #expect(Int.random(in: 1 ... 6, using: &a.randomness)
                == Int.random(in: 1 ... 6, using: &b.randomness))
        }
        #expect(items.shuffled(using: &a.randomness) == items.shuffled(using: &b.randomness))
    }

    @Test func randomnessIsTheSameStreamTheSketchDrawsFrom() {
        // Not a second generator beside `random()`: one stream, so a draw
        // through either spelling advances the other.
        let a = Sketch(), b = Sketch()
        a.randomSeed(3)
        b.randomSeed(3)
        _ = Double.random(in: 0 ..< 1, using: &a.randomness)
        _ = b.random()
        #expect(a.random() == b.random())
    }

    @Test func randomnessDrivesTheSeedableGenerators() {
        // The point of exposing it: Ollin's own `using:` generators land on the
        // sketch's seed rather than on a separate one the sketch has to keep.
        let a = Sketch(), b = Sketch()
        a.seed(5)
        b.seed(5)
        let rule = LSystem(axiom: "F", choices: ["F": ["F+F", "F-F", "FF"]], angle: 25)
        #expect(rule.expanded(iterations: 5, using: &a.randomness)
            == rule.expanded(iterations: 5, using: &b.randomness))
        // And a different seed reaches it, so it is genuinely the sketch's.
        let c = Sketch()
        c.seed(6)
        #expect(rule.expanded(iterations: 5, using: &c.randomness)
            != rule.expanded(iterations: 5, using: &a.randomness))
    }

    @Test func aPaletteTakesTheSketchSeededGenerator() {
        // Here rather than in PaletteTests, which is deliberately off the main
        // actor: a hop into it costs the whole run more than the test is worth.
        let a = Sketch(), b = Sketch()
        a.randomSeed(4)
        b.randomSeed(4)
        let p = Palette(.red, .green, .blue, .white)
        for _ in 0..<40 {
            #expect(p.randomElement(using: &a.randomness)
                == p.randomElement(using: &b.randomness))
        }
        #expect(p.shuffled(using: &a.randomness) == p.shuffled(using: &b.randomness))
    }

    @Test func assigningAGeneratorReplacesTheStream() {
        let sketch = Sketch()
        sketch.randomSeed(1)
        let first = sketch.random()
        sketch.randomness = SplitMix64(seed: 1)
        #expect(sketch.random() == first)
    }

    // MARK: The bell curve

    /// The bell curve takes one roll for each value and keeps nothing between
    /// calls, so the generator alone decides what comes next: the sketch's
    /// other rolls fall in step after it, and a generator put in place, by
    /// any route, gives the values that generator gives.
    @Test func theBellCurveTakesOneRollAndKeepsNothing() {
        let sketch = Sketch()
        sketch.randomSeed(5)
        let values = [sketch.randomGaussian(), sketch.randomGaussian(), sketch.randomGaussian()]
        #expect(values.map(\.bitPattern) == [0xbfd26a8a0d2e76ad, 0x3fe5d10a1b951316, 0xbfe75bc8649d6eea])
        var generator = SplitMix64(seed: 5)
        for _ in 0 ..< 3 { _ = generator.next() }
        #expect(sketch.random() == Double.random(in: 0 ..< 1, using: &generator))

        let seeded = Sketch()
        seeded.randomSeed(99)
        let fresh = [seeded.randomGaussian(), seeded.randomGaussian()]
        #expect(fresh.map(\.bitPattern) == [0xbfe46fb0f0636fcd, 0xbffdb62570686624])

        let assigned = Sketch()
        assigned.randomSeed(5)
        _ = assigned.randomGaussian()
        assigned.randomness = SplitMix64(seed: 99)
        #expect([assigned.randomGaussian(), assigned.randomGaussian()] == fresh)

        func replace(_ generator: inout SplitMix64) { generator = SplitMix64(seed: 99) }
        let handed = Sketch()
        handed.randomSeed(5)
        _ = handed.randomGaussian()
        replace(&handed.randomness)
        #expect([handed.randomGaussian(), handed.randomGaussian()] == fresh)

        let swapped = Sketch()
        swapped.randomSeed(5)
        _ = swapped.randomGaussian()
        var other = SplitMix64(seed: 99)
        swap(&swapped.randomness, &other)
        #expect([swapped.randomGaussian(), swapped.randomGaussian()] == fresh)

        let rewound = Sketch()
        rewound.randomSeed(5)
        let saved = rewound.randomness
        let first = rewound.randomGaussian()
        rewound.randomness = saved
        #expect(rewound.randomGaussian() == first)
    }

    /// Rolls of every kind share the one sequence: a bell roll, a shuffle
    /// through `using:`, two more bell rolls, and a plain roll land on the
    /// recorded values, and a roll through a key path is the same roll.
    @Test func bellRollsAndOtherRollsShareOneSequence() {
        let sketch = Sketch()
        sketch.randomSeed(5)
        let first = sketch.randomGaussian()
        let order = [1, 2, 3, 4, 5, 6, 7, 8].shuffled(using: &sketch.randomness)
        let second = sketch.randomGaussian(), third = sketch.randomGaussian()
        let after = sketch.random()
        #expect([first, Double(order[0]), Double(order[1]), second, third, after].map(\.bitPattern)
                == [0xbfd26a8a0d2e76ad, 0x401c000000000000, 0x4008000000000000,
                    0xbfc7bbb703bfb1b1, 0x3fd0c8e9a25ca845, 0x3fe255e9257cc6a7])

        let direct = Sketch(), byPath = Sketch()
        direct.randomSeed(5); byPath.randomSeed(5)
        let path: ReferenceWritableKeyPath<Sketch, SplitMix64> = \.randomness
        #expect(direct.randomGaussian() == byPath.randomGaussian())
        let a = Double.random(in: 0 ..< 1, using: &direct.randomness)
        let b = Double.random(in: 0 ..< 1, using: &byPath[keyPath: path])
        #expect(a == b)
        #expect(direct.randomGaussian() == byPath.randomGaussian())
    }

    /// The curve a roll is put through, held against the error function: the
    /// probability of falling below the value it gives is the probability it
    /// was asked for. Read in the lower half, where a small probability keeps
    /// its digits, down to a probability of 1e-300 (a roll asks for none
    /// under 1e-16), with the joins between the curve's three pieces walked a
    /// last place at a time. Recorded values across the three pieces then
    /// hold the constants to the digit: exactly in the middle piece, which is
    /// plain arithmetic, and to two last places in the tails, which go
    /// through a logarithm.
    @Test func theBellCurveSitsWhereTheErrorFunctionPutsIt() {
        func below(_ z: Double) -> Double { 0.5 * erfc(-z / 2.0.squareRoot()) }
        func density(_ z: Double) -> Double { exp(-z * z / 2) / (2 * Double.pi).squareRoot() }
        var worst = 0.0, at = 0.0, read = 0
        func check(_ p: Double) {
            let z = NormalCurve.quantile(p)
            // How far the value sits from the true one, as a share of itself
            // (of one, near the middle, where the value passes through zero).
            let off = abs((below(z) - p) / density(z)) / Swift.max(abs(z), 1)
            read += 1
            if !(off <= worst) { worst = off; at = p }     // a value that is not a number lands here too
        }
        var p = 0.5
        while p > 1e-300 { check(p); p *= 0.99 }
        for i in 1 ..< 20_000 { check(Double(i) / 40_000) }
        for join in [0.075, exp(-25.0)] {
            var up = join, down = join
            for _ in 0 ..< 64 { check(up); check(down); up = up.nextUp; down = down.nextDown }
        }
        #expect(read > 88_000)
        #expect(worst < 1.5e-15, "off by \(worst) of the value at a probability of \(at)")

        #expect(NormalCurve.quantile(0.5) == 0)
        #expect(abs(NormalCurve.quantile(0.975) - 1.959963984540054) < 1e-15)
        #expect(abs(NormalCurve.quantile(0.25) + 0.6744897501960817) < 1e-15)

        let middle: [(Double, UInt64)] = [(0.3, 0xbfe0c7e39582c5fa), (0.1, 0xbff4813c36e26d34), (0.9, 0x3ff4813c36e26d34),
                                          (0.42, 0xbfc9d7a541184ee6), (0.6180339887498949, 0x3fd3387730228674)]
        for (p, bits) in middle {
            #expect(NormalCurve.quantile(p).bitPattern == bits, "the middle piece at \(p)")
        }
        let tails: [(Double, UInt64)] = [(0.05, 0xbffa515209676abd), (1e-3, 0xc008b8cbb7204470), (1e-6, 0xc0130381a9799f7e),
                                         (1e-10, 0xc0197203597a2154), (1e-12, 0xc01c234fba57a32a), (1e-20, 0xc022865170b43a4b),
                                         (1e-100, 0xc03546010d75521f), (1e-300, 0xc04286074064c26e)]
        for (p, bits) in tails {
            let recorded = Double(bitPattern: bits)
            #expect(abs(NormalCurve.quantile(p) - recorded) <= 2 * recorded.ulp, "a tail at \(p)")
        }
    }

    /// The curve is exactly odd on the probabilities a roll forms. A wider
    /// step in probability always climbs, and the next probability up gives a
    /// value no lower to within a last place: rounding sets a pair of
    /// neighbors one last place apart the wrong way about twice in a hundred
    /// million, and one such pair is named. The two ends of what a roll can
    /// ask are finite and mirror each other, a little past eight deviations
    /// out.
    @Test func theBellCurveMirrorsAndClimbs() {
        var generator = SplitMix64(seed: 3)
        for _ in 0 ..< 100_000 {
            let bits = generator.next() >> 12
            let p = (Double(bits) + 0.5) * 0x1p-52
            let z = NormalCurve.quantile(p)
            #expect(z == -NormalCurve.quantile(1 - p))
            if bits < (1 << 52) - 1 {
                #expect(NormalCurve.quantile((Double(bits + 1) + 0.5) * 0x1p-52) >= z - z.ulp)
            }
        }
        let lower = NormalCurve.quantile((Double(730_206_552_441_138 as UInt64) + 0.5) * 0x1p-52)
        let upper = NormalCurve.quantile((Double(730_206_552_441_139 as UInt64) + 0.5) * 0x1p-52)
        #expect(upper == lower - lower.ulp, "the named pair sits one last place apart")
        var low = 0.5, last = 0.0
        while low > 1e-300 {
            let z = NormalCurve.quantile(low)
            #expect(z <= last, "the value climbs as the probability falls past \(low)")
            last = z
            low *= 0.97
        }
        let least = NormalCurve.quantile(0.5 * 0x1p-52)
        let most = NormalCurve.quantile((Double((1 << 52) - 1) + 0.5) * 0x1p-52)
        #expect(least.bitPattern == 0xc0206b48528cea51)       // -8.2095...
        #expect(most == -least)
    }

    // MARK: The ring

    /// Every part of the ring's area is as likely as any other: five bands of
    /// equal area each take a fifth of the points. A roll on the radius itself
    /// puts 0.265 in the innermost of these and 0.156 in the outermost.
    @Test func theRingIsEvenByArea() {
        let sketch = Sketch()
        sketch.randomSeed(7)
        let inner = 50.0, outer = 100.0, count = 200_000
        var bands = [Int](repeating: 0, count: 5)
        var quarters = [Int](repeating: 0, count: 4)
        for _ in 0 ..< count {
            let p = sketch.randomVector(innerRadius: inner, outerRadius: outer)
            let r = hypot(p.x, p.y)
            #expect(r >= inner - 4 * inner.ulp && r <= outer + 4 * outer.ulp)
            let share = (r * r - inner * inner) / (outer * outer - inner * inner)
            bands[min(4, max(0, Int(share * 5)))] += 1
            quarters[(p.x >= 0 ? 0 : 1) + (p.y >= 0 ? 0 : 2)] += 1
        }
        for (i, band) in bands.enumerated() {
            let share = Double(band) / Double(count)
            #expect(abs(share - 0.2) < 0.005, "band \(i) holds \(share) of the points")
        }
        for (i, quarter) in quarters.enumerated() {
            let share = Double(quarter) / Double(count)
            #expect(abs(share - 0.25) < 0.005, "quarter \(i) holds \(share) of the points")
        }
    }

    /// An inner radius of zero is the whole disk, even by area too.
    @Test func theDiskIsEvenByArea() {
        let sketch = Sketch()
        sketch.randomSeed(11)
        let count = 100_000
        var inside = 0
        for _ in 0 ..< count {
            let p = sketch.randomVector(innerRadius: 0, outerRadius: 10)
            let r = hypot(p.x, p.y)
            #expect(r <= 10 + 4 * 10.0.ulp)
            if r < 5 { inside += 1 }                       // half the radius is a quarter of the area
        }
        #expect(abs(Double(inside) / Double(count) - 0.25) < 0.006)
    }

    /// The two radii in either order, and by their size: the ring is the same
    /// ring, point for point.
    @Test func theRingReadsItsRadiiInEitherOrder() {
        let a = Sketch(), b = Sketch(), c = Sketch()
        a.randomSeed(3); b.randomSeed(3); c.randomSeed(3)
        for _ in 0 ..< 50 {
            let p = a.randomVector(innerRadius: 50, outerRadius: 100)
            #expect(p == b.randomVector(innerRadius: 100, outerRadius: 50))
            #expect(p == c.randomVector(innerRadius: -50, outerRadius: -100))
        }
    }

    /// A ring takes a roll for the radius and one for the angle, and a ring
    /// with no width takes the angle's alone. These rings take one draw of
    /// the generator for each roll. (A roll that rounds onto the far end of
    /// its range is drawn again, which a ring a few last places wide does
    /// often and a ring of any ordinary width almost never.)
    @Test func theRingTakesTheRollsItNeeds() {
        let ring = Sketch(), twin = Sketch()
        ring.randomSeed(9); twin.randomSeed(9)
        _ = ring.randomVector(innerRadius: 50, outerRadius: 100)
        _ = twin.random(); _ = twin.random()
        #expect(ring.random() == twin.random())

        let circle = Sketch(), one = Sketch()
        circle.randomSeed(9); one.randomSeed(9)
        let p = circle.randomVector(innerRadius: 40, outerRadius: 40)
        _ = one.random()
        #expect(abs(hypot(p.x, p.y) - 40) <= 4 * 40.0.ulp)
        #expect(circle.random() == one.random())

        let dot = Sketch(), same = Sketch()
        dot.randomSeed(9); same.randomSeed(9)
        #expect(dot.randomVector(innerRadius: 0, outerRadius: 0) == .zero)
        _ = same.random()
        #expect(dot.random() == same.random())
    }

    /// The radius is held to the ring for any two radii: the square of a
    /// very small share rounds to zero, and a roll can then land on zero
    /// itself (the first roll of this seed is exactly zero). The point is
    /// that radius along a unit direction, each coordinate rounded on its
    /// own, so its length is read to within four last places of the ring,
    /// and without squaring it, which would lose a very small one. (The last
    /// ring is between the smallest numbers a Double holds, where four last
    /// places are wider than the ring: it shows the roll stays finite and
    /// beside the ring, and no more.)
    @Test func theRingHoldsItsPointsHoweverWideOrThin() {
        let wide = Sketch()
        wide.randomSeed(7_046_029_254_386_353_131)
        let p = wide.randomVector(innerRadius: 1, outerRadius: 1e200)
        let r = hypot(p.x, p.y)
        #expect(r >= 1 - 4 * 1.0.ulp && r <= 1e200, "a point \(r) from the center of a ring from 1 to 1e200")

        let sketch = Sketch()
        sketch.randomSeed(13)
        let rings: [(Double, Double)] = [(1e-150, 1e150), (1, 1.0.nextUp), (3, 3.000000001), (0, 1e-300),
                                         (5, -5), (-2, 7), (1e-200, 1),
                                         (2 * Double.leastNonzeroMagnitude, 3 * Double.leastNonzeroMagnitude)]
        for (inner, outer) in rings {
            let near = Swift.min(abs(inner), abs(outer)), far = Swift.max(abs(inner), abs(outer))
            for _ in 0 ..< 2_000 {
                let p = sketch.randomVector(innerRadius: inner, outerRadius: outer)
                let r = hypot(p.x, p.y)
                #expect(p.x.isFinite && p.y.isFinite)
                #expect(r >= near - 4 * near.ulp && r <= far + 4 * far.ulp,
                        "a point \(r) from the center of a ring from \(inner) to \(outer)")
            }
        }
    }

    // MARK: Spans and weights at the edge of a Double

    @Test func aSpanWiderThanADoubleStillDraws() {
        let sketch = Sketch()
        sketch.randomSeed(3)
        let far = Double.greatestFiniteMagnitude
        var below = 0, above = 0, outer = 0
        for _ in 0 ..< 400 {
            let roll = sketch.random(-far, far)
            #expect(roll.isFinite)
            if roll < 0 { below += 1 } else { above += 1 }
            if Swift.abs(roll) > far / 2 { outer += 1 }
        }
        #expect(below > 120 && above > 120, "both halves of the span are reached")
        #expect(outer > 120 && outer < 280, "the outer half of the span holds about half the rolls")
        // An end at infinity has no even draw: the call returns, and what it
        // returns is never a finite number that could pass for a roll.
        for _ in 0 ..< 50 {
            #expect(!sketch.random(0, .infinity).isFinite)
            #expect(sketch.random(-.infinity, 0) == -.infinity)
            #expect(sketch.random(-.infinity, .infinity).isNaN)
        }
        // The one roll that could: this seed's first roll is exactly 0, the
        // bottom of the span, and 0 placed between a finite end and an
        // infinite one is still not a number to draw with.
        let zero = 7_046_029_254_386_353_131
        let probe = Sketch()
        probe.randomSeed(zero)
        #expect(probe.random() == 0, "the premise: this seed opens on a roll of exactly 0")
        probe.randomSeed(zero)
        #expect(probe.random(0, .infinity).isNaN)
        probe.randomSeed(zero)
        #expect(probe.random(-.infinity, .infinity).isNaN)
        probe.randomSeed(zero)
        #expect(probe.random(-far, far) == -far, "a finite span's roll of 0 is its lower end")
        // An ordinary span is the standard library's own draw, unchanged.
        let a = Sketch(), b = Sketch()
        a.randomSeed(11)
        b.randomSeed(11)
        for _ in 0 ..< 20 {
            #expect(a.random(-3, 9) == Double.random(in: -3 ..< 9, using: &b.randomness))
        }
    }

    @Test func weightsADoubleCannotSumStillChoose() {
        let sketch = Sketch()
        sketch.randomSeed(5)
        let items = ["ink", "coral"]
        // An infinite weight outweighs every finite one.
        for _ in 0 ..< 20 {
            #expect(sketch.randomChoice(items, weights: [.infinity, 1]) == "ink")
            #expect(sketch.randomChoice(items, weights: [1, .infinity]) == "coral")
        }
        // Two weights whose sum overflows keep their even odds.
        let far = Double.greatestFiniteMagnitude
        var ink = 0
        for _ in 0 ..< 400 where sketch.randomChoice(items, weights: [far, far]) == "ink" { ink += 1 }
        #expect(ink > 140 && ink < 260)
        // The two smallest weights a Double can hold, one twice the other:
        // a roll across their sum lands on three steps, and read as it is the
        // first choice wins one time in five. Measured against the larger
        // first, it wins its one in three.
        let least = Double.leastNonzeroMagnitude
        var first = 0
        for _ in 0 ..< 3000 where sketch.randomChoice(items, weights: [least, least * 2]) == "ink" { first += 1 }
        #expect(first > 900 && first < 1100, "one in three of 3,000, and not one in five: \(first)")
        // Small weights a Double holds in full are not measured again. This
        // pick and the roll after it were recorded before any guard: the roll
        // lands exactly on the first weight, and a rescale moves it across.
        let exact = Sketch()
        exact.randomSeed(1)
        #expect(exact.randomChoice([0, 1], weights: [3.181059528314095e-308, 6.818940471685905e-308]) == 1)
        #expect(exact.random().bitPattern == 0x3fd71b42cb1dd8ce)
        // The line between the two is the smallest normal number itself: a
        // sum that lands exactly on it is still read as it is.
        let edge = [8.262248948347226e-309, 1.398848963672479e-308]
        #expect(edge[0] + edge[1] == Double.leastNormalMagnitude, "the premise: the sum sits on the line")
        let onTheLine = Sketch()
        onTheLine.randomSeed(7)
        #expect(onTheLine.randomChoice([0, 1], weights: edge) == 1)
        // Ordinary weights draw exactly as they did.
        let a = Sketch(), b = Sketch()
        a.randomSeed(13)
        b.randomSeed(13)
        for _ in 0 ..< 40 {
            let pick = a.randomChoice([0, 1, 2], weights: [6, 3, 1])
            let roll = b.random(10)
            #expect(pick == (roll < 6 ? 0 : roll < 9 ? 1 : 2))
        }
    }

    // MARK: The rolls themselves

    @Test func theUniformRollIsEven() {
        let sketch = Sketch()
        sketch.randomSeed(2026)
        let n = 200_000
        var bins = [Int](repeating: 0, count: 100)
        var sum = 0.0, squares = 0.0
        for _ in 0 ..< n {
            let roll = sketch.random()
            #expect(roll >= 0 && roll < 1)
            bins[Int(roll * 100)] += 1
            sum += roll
            squares += roll * roll
        }
        let mean = sum / Double(n)
        let deviation = (squares / Double(n) - mean * mean).squareRoot()
        #expect(abs(mean - 0.5) < 0.003)
        #expect(abs(deviation - (1.0 / 12).squareRoot()) < 0.002)
        // A hundred bins of 2,000 each: an even roll keeps the chi-square
        // near its 99 degrees of freedom, and under 149 in 999 seeds of 1,000.
        let expected = Double(n) / 100
        let chi = bins.reduce(0.0) { $0 + pow(Double($1) - expected, 2) / expected }
        #expect(chi < 149, "chi-square \(chi) over 100 bins")
    }

    @Test func theBellRollIsABell() {
        let sketch = Sketch()
        sketch.randomSeed(2026)
        let n = 200_000
        var sum = 0.0, squares = 0.0, fourths = 0.0, far = 0
        for _ in 0 ..< n {
            let roll = sketch.randomGaussian()
            sum += roll
            squares += roll * roll
            fourths += roll * roll * roll * roll
            if abs(roll) > 3 { far += 1 }
        }
        let mean = sum / Double(n), variance = squares / Double(n) - mean * mean
        #expect(abs(mean) < 0.01)
        #expect(abs(variance - 1) < 0.02)
        #expect(abs(fourths / Double(n) - 3) < 0.12, "a bell's fourth moment is 3")
        #expect(abs(Double(far) / Double(n) - 0.0027) < 0.0008, "0.27% of a bell lies past three deviations")
    }
}
