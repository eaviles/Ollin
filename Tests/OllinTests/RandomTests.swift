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
