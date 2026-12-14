import Testing
import Foundation
@testable import Ollin

/// A coordinate or a setting no sketch means to pass (a NaN, an infinity, a
/// clock left running for ages, a parameter gone to a billion) gets an
/// answer from every noise, and never stops the process.
/// Pure math, no GPU.
@Suite
struct NoiseGuardTests {

    /// Finite coordinates past what a whole number holds.
    static let far: [Double] = [9.3e18, -9.3e18, 1.0e19, -1.0e19, 4.0e25, -4.0e25, 1.0e300, -1.0e300]
    /// Coordinates that are not numbers.
    static let notNumbers: [Double] = [.nan, .infinity, -.infinity]

    @Test func simplexAnswersFarOutAndForWhatIsNotANumber() {
        let fields = NoiseFields(seed: 7)
        for a in Self.far {
            for value in [fields.simplexNoise(a), fields.simplexNoise(a, 0.3), fields.simplexNoise(0.3, a),
                          fields.simplexNoise(a, 0.3, 0.7), fields.simplexNoise(0.3, a, 0.7),
                          fields.simplexNoise(0.3, 0.7, a)] {
                #expect(value >= 0 && value <= 1, "a finite coordinate reads inside 0...1, at \(a)")
            }
        }
        // What is not a number has no cell; the call still returns.
        for a in Self.notNumbers {
            _ = fields.simplexNoise(a)
            _ = fields.simplexNoise(a, 0.3)
            _ = fields.simplexNoise(0.3, a, 0.7)
            _ = fields.signedSimplexNoise(a, a, a)
        }
    }

    @Test func cellularNoiseAnswersFarOutAndForWhatIsNotANumber() {
        let fields = NoiseFields(seed: 7)
        for a in Self.far {
            for value in [fields.worley(a, 0.3), fields.worley(0.3, a), fields.worley(a, a),
                          fields.worley(a, 0.3, 0.7), fields.worley(0.3, 0.7, a),
                          fields.worley(a, 0.3, feature: .border), fields.worley(a, 0.3, 0.7, feature: .second)] {
                #expect(value.isFinite && value >= 0, "a finite coordinate has a nearest point, at \(a)")
            }
        }
        for a in Self.notNumbers {
            #expect(fields.worley(a, 0.3).isNaN)
            #expect(fields.worley(0.3, a).isNaN)
            #expect(fields.worley(0.3, 0.7, a, feature: .border).isNaN)
        }
        // A jitter that is not a number reads as the default.
        #expect(fields.worley(0.3, 0.7, jitter: .nan) == fields.worley(0.3, 0.7))
        #expect(fields.worley(0.3, 0.7, 0.2, jitter: .nan) == fields.worley(0.3, 0.7, 0.2))
    }

    /// The last `Double` under 2 to the 63rd: the largest cell an `Int` holds.
    static let top = (0x1p63 as Double).nextDown

    @Test func aWholeCellIsTheFloorInsideAWholeNumbersRange() {
        // The guard is for what lies past an Int; inside it nothing moves,
        // up to the last Double an Int can hold on either side.
        for cell in [0.0, 1, -1, 255, -256, 123_456, -98_766, 8.9e18, -8.9e18,
                     9.0e18, -9.0e18, 9.2e18, -9.2e18, Self.top, -Self.top] {
            #expect(PerlinNoise.wholeCell(cell) == Int(cell))
        }
        // From 2 to the 63rd out the cell wraps. Wrapped or not, the neighbor
        // one cell either way is still a whole number.
        for cell in Self.far + [Self.top, -Self.top, 0x1p63, -0x1p63,
                                Double.greatestFiniteMagnitude, -Double.greatestFiniteMagnitude] {
            let wrapped = PerlinNoise.wholeCell(cell)
            #expect(wrapped > Int.min + 2 && wrapped < Int.max - 2)
        }
        for cell in Self.notNumbers { #expect(PerlinNoise.wholeCell(cell) == 0) }
        // A far cell is the coordinate's remainder, and so cells far out
        // still differ from one another: the field does not go flat there.
        #expect(PerlinNoise.wholeCell(0x1p63) == 223_372_036_854_775_808)
        #expect(PerlinNoise.wholeCell(-0x1p63) == -223_372_036_854_775_808)
        #expect(PerlinNoise.wholeCell(1.0e19) == 1_000_000_000_000_000_000)
    }

    @Test func theLastCellsAnIntHoldsAreReadAsThemselves() {
        // At cells between 9.0e18 and the top of an Int the guard's own
        // threshold must not sit inside the range an Int already holds. Each
        // noise is read against the same noise with the cell taken straight
        // from the coordinate: every cell around the sample for the cell
        // noise, and the Gabor field asked by its cell.
        let fields = NoiseFields(seed: 7)
        let cells = [9.0e18, 9.1e18, Self.top, -9.0e18, -9.2e18, -Self.top]
        let noise = GaborNoise(wavelength: 1, bandwidth: 1, seed: 7)
        for cell in cells {
            let plane = WorleyExactTests.everyCell(fields.worleyNoise, cell, 0.3, nil, jitter: 1, reach: 2,
                                                   whole: { Int($0) })
            let space = WorleyExactTests.everyCell(fields.worleyNoise, cell, 0.3, 0.7, jitter: 1, reach: 2,
                                                   whole: { Int($0) })
            #expect(fields.worley(cell, 0.3) == plane.0, "worley at \(cell)")
            #expect(fields.worley(cell, 0.3, 0.7) == space.0, "worley in space at \(cell)")
            #expect(noise.value(cell, 0.3) == noise.value(cell: Int(cell), 0, 0, 0.3), "Gabor at \(cell)")
        }
    }

    @Test func gaborNoiseAnswersFarOutAndForABandwidthThatIsNotANumber() {
        let noise = GaborNoise(wavelength: 16, seed: 3)
        for a in Self.far + Self.notNumbers {
            _ = noise.value(a, 0.3)
            _ = noise.value(0.3, a)
        }
        for a in Self.far {
            #expect(noise.value(a, 12).isFinite)
        }
        let odd = GaborNoise(wavelength: 16, bandwidth: .nan, seed: 3)
        let plain = GaborNoise(wavelength: 16, seed: 3)
        for (x, y) in [(3.0, 4.0), (40.5, -17.25), (-200, 9)] {
            #expect(odd.value(x, y) == plain.value(x, y), "a bandwidth that is not a number reads as the default")
            #expect(odd.value(x, y).isFinite)
        }
        // An infinite bandwidth is held to the nearer end of the range, as
        // any other out-of-range one is: the widest for plus, the narrowest
        // for minus. The two ends read apart, so the comparison cannot pass
        // by both falling back to one value.
        let wide = GaborNoise(wavelength: 16, bandwidth: .infinity, seed: 3)
        let narrow = GaborNoise(wavelength: 16, bandwidth: -.infinity, seed: 3)
        let widest = GaborNoise(wavelength: 16, bandwidth: 4, seed: 3)
        let narrowest = GaborNoise(wavelength: 16, bandwidth: 0.05, seed: 3)
        for (x, y) in [(3.0, 4.0), (40.5, -17.25), (-200, 9)] {
            #expect(wide.value(x, y) == widest.value(x, y), "plus infinity at \(x), \(y)")
            #expect(narrow.value(x, y) == narrowest.value(x, y), "minus infinity at \(x), \(y)")
            #expect(wide.value(x, y) != narrow.value(x, y), "the two ends at \(x), \(y)")
            #expect(wide.value(x, y) != plain.value(x, y), "the widest and the default at \(x), \(y)")
        }
    }

    @Test func layeredNoiseStopsAtTwoHundredFiftySixLayers() {
        let fields = NoiseFields(seed: 7)
        #expect(NoiseFields.layers(0) == 1 && NoiseFields.layers(-5) == 1)
        #expect(NoiseFields.layers(4) == 4 && NoiseFields.layers(256) == 256)
        #expect(NoiseFields.layers(.max) == 256)
        // A count from a bad value returns at once, with the answer the cap gives.
        #expect(fields.fbm(0.37, 1.91, octaves: .max) == fields.fbm(0.37, 1.91, octaves: 256))
        #expect(fields.turbulence(0.37, 1.91, octaves: .max) == fields.turbulence(0.37, 1.91, octaves: 256))
        #expect(fields.ridgedFbm(0.37, 1.91, octaves: .max) == fields.ridgedFbm(0.37, 1.91, octaves: 256))
        #expect(fields.fbm(0.37, octaves: .max) == fields.fbm(0.37, octaves: 256))
        #expect(fields.fbm(0.37, 1.91, 0.4, octaves: .max) == fields.fbm(0.37, 1.91, 0.4, octaves: 256))
        // Under the default gain a layer past the fiftieth is too light to
        // change the sum, so those would hold with no cap at all. With every
        // layer weighted alike each one counts: layer 256 moves the answer
        // and layer 257 is never read.
        func even(_ octaves: Int) -> [Double] {
            [fields.fbm(0.37, 1.91, octaves: octaves, gain: 1, lacunarity: 1.01),
             fields.turbulence(0.37, 1.91, octaves: octaves, gain: 1, lacunarity: 1.01),
             fields.ridgedFbm(0.37, 1.91, octaves: octaves, gain: 1, lacunarity: 1.01),
             fields.fbm(0.37, octaves: octaves, gain: 1, lacunarity: 1.01),
             fields.fbm(0.37, 1.91, 0.4, octaves: octaves, gain: 1, lacunarity: 1.01)]
        }
        let capped = even(256), past = even(257), short = even(255)
        for i in capped.indices {
            #expect(past[i] == capped[i], "form \(i): layer 257 is not read")
            #expect(short[i] != capped[i], "form \(i): layer 256 is read")
        }
    }

    @Test func aGainTheWeightsCannotUseStillGivesANumberInRange() {
        let fields = NoiseFields(seed: 7)
        for gain in [-1.0, -0.9, -5, .infinity, -.infinity, .nan, 1.0e300] {
            for octaves in [1, 2, 5, 40] {
                let values = [fields.fbm(0.37, 1.91, octaves: octaves, gain: gain),
                              fields.turbulence(0.37, 1.91, octaves: octaves, gain: gain),
                              fields.ridgedFbm(0.37, 1.91, octaves: octaves, gain: gain),
                              fields.warpedFbm(0.37, 1.91, octaves: octaves, gain: gain)]
                for value in values {
                    #expect(value >= 0 && value <= 1, "gain \(gain), \(octaves) layers gave \(value)")
                }
            }
        }
        // A gain below zero has no layer to give weight to past the first.
        #expect(fields.fbm(0.37, 1.91, octaves: 5, gain: -1) == fields.fbm(0.37, 1.91, octaves: 1))
        #expect(fields.fbm(0.37, 1.91, octaves: 5, gain: 0) == fields.fbm(0.37, 1.91, octaves: 1))
        // The ordinary gains are untouched.
        #expect(fields.fbm(0.37, 1.91, octaves: 5, gain: 0.5) != fields.fbm(0.37, 1.91, octaves: 1))
    }

    @Test func aGainAboveOneOverManyLayersStaysInRange() {
        // Each layer's weight is finite, and their running total is what runs
        // past a Double (gain 28: at layer 214). The sum ends one layer short
        // of that, where dividing by an infinite total gave 0 or NaN.
        let fields = NoiseFields(seed: 7)
        for gain in [1.5, 3, 28, 1.0e10] {
            for octaves in [100, 214, 256] {
                for lacunarity in [1.0, 2] {
                    let values = [fields.fbm(2.5, octaves: octaves, gain: gain, lacunarity: lacunarity),
                                  fields.fbm(0.37, 1.91, octaves: octaves, gain: gain, lacunarity: lacunarity),
                                  fields.turbulence(0.37, 1.91, octaves: octaves, gain: gain, lacunarity: lacunarity),
                                  fields.ridgedFbm(0.37, 1.91, octaves: octaves, gain: gain, lacunarity: lacunarity),
                                  fields.fbm(0.37, 1.91, 0.4, octaves: octaves, gain: gain, lacunarity: lacunarity)]
                    for (i, value) in values.enumerated() {
                        #expect(value >= 0 && value <= 1,
                                "form \(i), gain \(gain), \(octaves) layers, lacunarity \(lacunarity) gave \(value)")
                    }
                }
            }
        }
        // With no change of scale between layers each layer still reads a
        // place of its own, one step along from the layer before it.
        let same = fields.fbm(2.5, 0.75, octaves: 3, gain: 1, lacunarity: 1)
        let apart = fields.noise(2.5, 0.75) + fields.noise(2.5 + 31.416, 0.75 + 47.853)
            + fields.noise(2.5 + 62.832, 0.75 + 95.706)
        #expect(Swift.abs(same - apart / 3) < 1.0e-12)
        // The sum keeps every layer whose running total a Double holds, and
        // drops the first that would carry it past: 213 of these 214. Summed
        // here by hand, a sum that ends a layer early or late gives another
        // number, since the last layers carry nearly all the weight.
        var sum = 0.0, weight = 0.0, amp = 1.0, frequency = 1.0, kept = 0
        for layer in 0 ..< 214 {
            let total = weight + amp
            if !total.isFinite { break }
            sum += amp * fields.noise(0.37 * frequency + 31.416 * Double(layer),
                                      1.91 * frequency + 47.853 * Double(layer))
            weight = total
            amp *= 28
            frequency *= 1.01
            kept += 1
        }
        #expect(kept == 213)
        #expect(fields.fbm(0.37, 1.91, octaves: 214, gain: 28, lacunarity: 1.01) == sum / weight)
    }
}

/// The seed a command line or the inspector names, at the edges.
@Suite
struct SeedEdgeTests {

    @Test func aSeedThatIsNotAWholeNumberIsSaid() {
        #expect(OllinApp.seedFlag(in: ["sketch", "--export", "a.png"]).seed == nil)
        #expect(OllinApp.seedFlag(in: ["sketch", "--export", "a.png"]).note == nil)
        let good = OllinApp.seedFlag(in: ["sketch", "--seed", "42"])
        #expect(good.seed == 42 && good.note == nil)
        let negative = OllinApp.seedFlag(in: ["sketch", "--seed", "-3"])
        #expect(negative.seed == -3 && negative.note == nil)
        for bad in ["abc", "1.5", "", "99999999999999999999"] {
            let flag = OllinApp.seedFlag(in: ["sketch", "--seed", bad])
            #expect(flag.seed == nil)
            #expect(flag.note?.contains("--seed") == true && flag.note?.contains("\"\(bad)\"") == true)
            // What runs without the flag differs by export (a proof sheet
            // starts at seed 1), so the sentence promises only that.
            #expect(flag.note?.contains("ignored") == true && flag.note?.contains("its own seed") == false)
        }
        let bare = OllinApp.seedFlag(in: ["sketch", "--seed"])
        #expect(bare.seed == nil && bare.note != nil)
    }

    @Test func aProofSheetStopsAtTheLastSeed() {
        #expect(OllinApp.sheetSeeds(from: 1, count: 4) == [1, 2, 3, 4])
        #expect(OllinApp.sheetSeeds(from: -2, count: 3) == [-2, -1, 0])
        #expect(OllinApp.sheetSeeds(from: .max, count: 16) == [.max])
        #expect(OllinApp.sheetSeeds(from: .max - 2, count: 16) == [.max - 2, .max - 1, .max])
        #expect(OllinApp.sheetSeeds(from: .min, count: 2) == [.min, .min + 1])
        #expect(OllinApp.sheetSeeds(from: 5, count: 0).isEmpty)
    }

    @Test func steppingASeedStopsAtEitherEnd() {
        #expect(VariationCardView.stepped(7, by: 1) == 8)
        #expect(VariationCardView.stepped(7, by: -1) == 6)
        #expect(VariationCardView.stepped(.max, by: 1) == nil)
        #expect(VariationCardView.stepped(.min, by: -1) == nil)
        #expect(VariationCardView.stepped(.max, by: -1) == .max - 1)
    }
}
