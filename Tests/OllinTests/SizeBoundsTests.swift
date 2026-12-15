import CoreGraphics
import Foundation
import ImageIO
@testable import Ollin
import Testing
import UniformTypeIdentifiers

/// Sizes and values a sketch hands over as numbers, where the number is past
/// anything a picture, a texture, or a count can be. None of them stops the
/// sketch. A size keeps its shape when it is held, and a value that is not a
/// number draws nothing rather than trapping.
@Suite
@MainActor
struct SizeBoundsTests {

    private func photo() -> Image {
        let image = Image(width: 8, height: 8, color: .white)
        for y in 0 ..< 8 { for x in 0 ..< 8 where (x + y) % 2 == 0 { image[x, y] = .black } }
        return image
    }

    private func flame() -> FractalFlame {
        var rng = SplitMix64(seed: 7)
        return FractalFlame.random(using: &rng)
    }

    /// Whether a rendered picture has any light in it.
    private func isLit(_ image: Image) -> Bool {
        guard let bytes = image.premultipliedPixels() else { return false }
        return stride(from: 0, to: bytes.count, by: 4).contains { bytes[$0] > 0 || bytes[$0 + 1] > 0 || bytes[$0 + 2] > 0 }
    }

    // MARK: The size a grid is held to

    @Test func aGridKeepsItsSizeWhileItsCellsFit() {
        #expect(Image.heldSize(width: 20_000, height: 100) == (20_000, 100))
        #expect(Image.heldSize(width: 100, height: 200_000) == (100, 200_000))
        #expect(Image.heldSize(width: 16_384, height: 16_384) == (16_384, 16_384))
        #expect(Image.heldSize(width: 0, height: -3) == (1, 1))
    }

    @Test func aGridPastItsCellsKeepsItsShape() {
        #expect(Image.heldSize(width: 40_000, height: 20_000) == (16_384, 8_192))
        #expect(Image.heldSize(width: Int.max, height: 2) == (16_384, 1))
        #expect(Image.heldSize(width: 3, height: Int.max) == (1, 16_384))
        #expect(Image.heldSize(width: Int.max, height: Int.max) == (16_384, 16_384))
        // Fewer cells than the largest texture holds: smaller again, same shape.
        #expect(Image.heldSize(width: 16_384, height: 16_384, maxCells: 1_000_000) == (1000, 1000))
        #expect(Image.heldSize(width: 16_384, height: 1, maxCells: 100) == (100, 1))
        let wide = Image.heldSize(width: 30_000, height: 10_000, maxCells: 3_000_000)
        #expect(wide.width * wide.height <= 3_000_000 && abs(Double(wide.width) / Double(wide.height) - 3) < 0.01)
    }

    @Test func aPictureFromNumbersKeepsItsSizeWhileItsPixelsFit() {
        // Wider than a texture and few pixels: it is the size asked for, and is
        // drawn through a copy that fits, as a wide file is.
        let strip = Image(width: 40_000, height: 2)
        #expect(strip.width == 40_000 && strip.height == 2)
        let absurd = Image(width: Int.max, height: 2)
        #expect(absurd.width == Image.maxSide && absurd.height == 1)
        #expect(Image(width: -4, height: 0).width == 1)
        let small = Image(width: 4, height: 4, color: .red)
        let resized = small.resized(width: 20_000, height: 100)
        #expect(resized.width == 20_000 && resized.height == 100)
        let past = small.resized(width: Int.max / 2, height: 8)
        #expect(past.width == Image.maxSide && past.height == 1)
    }

    // MARK: The two orbit renderers

    @Test func aBuddhabrotKeepsTheShapeAskedFor() {
        let strip = Buddhabrot.Renderer(Buddhabrot(), width: 20_000, height: 100)
        #expect(strip.width == 20_000 && strip.height == 100)
        let absurd = Buddhabrot.Renderer(Buddhabrot(), width: Int.max, height: 2)
        #expect(absurd.width == Image.maxSide && absurd.height == 1)
        absurd.accumulate(samples: 200)
        #expect(absurd.image().width == Image.maxSide)
        let none = Buddhabrot.Renderer(Buddhabrot(), width: 0, height: -5)
        #expect(none.width == 1 && none.height == 1)
    }

    @Test func aBuddhabrotOfNoCountableQualityIsDark() {
        var rng = SplitMix64(seed: 3)
        for quality in [Double.infinity, .nan, 1e300, -1] {
            let image = Buddhabrot().render(width: 16, height: 16, quality: quality, using: &rng)
            #expect(image.width == 16 && image.height == 16, "quality \(quality)")
            #expect(!isLit(image), "quality \(quality) lit the picture")
        }
        // The same call with a count of samples is lit, so the check above can fail.
        #expect(isLit(Buddhabrot().render(width: 16, height: 16, quality: 400, using: &rng)))
    }

    @Test func aBuddhabrotWindowThatIsNoWindowDepositsNothing() {
        for window in [Rectangle(x: -1.6, y: .nan, width: 3.2, height: 3.2),
                       Rectangle(x: -1.6, y: -1, width: 3.2, height: 1e-300),
                       Rectangle(x: .infinity, y: -2, width: 3.2, height: 3.2),
                       Rectangle(x: 1e300, y: 1e300, width: 1e-300, height: 1e-300)] {
            var set = Buddhabrot()
            set.window = window
            let renderer = Buddhabrot.Renderer(set, width: 16, height: 16)
            renderer.accumulate(samples: 3000)
            #expect(!isLit(renderer.image()), "window \(window) caught a point")
        }
        // The window the set is framed by catches them, so the check can fail.
        let framed = Buddhabrot.Renderer(Buddhabrot(), width: 16, height: 16)
        framed.accumulate(samples: 3000)
        #expect(isLit(framed.image()))
    }

    /// A gamma or a brightness that is not a number takes its lowest value:
    /// the lowest brightness is none, and the lowest gamma still develops.
    @Test func aBuddhabrotDevelopsWithNumbersThatAreNotNumbers() {
        let cases: [(gamma: Double, brightness: Double, lit: Bool)] = [
            (.nan, 1, true), (2, .nan, false), (.infinity, .infinity, true), (0, -1, false), (-.infinity, .nan, false),
        ]
        for (gamma, brightness, lit) in cases {
            var set = Buddhabrot()
            set.gamma = gamma
            set.brightness = brightness
            let renderer = Buddhabrot.Renderer(set, width: 16, height: 16)
            renderer.accumulate(samples: 6000)
            #expect(isLit(renderer.image()) == lit, "gamma \(gamma), brightness \(brightness)")
        }
    }

    @Test func aFlameKeepsTheShapeAskedForAndItsSupersampleGivesWay() {
        let strip = FractalFlame.Renderer(flame(), width: 20_000, height: 100)
        #expect(strip.width == 20_000 && strip.height == 100)
        let absurd = FractalFlame.Renderer(flame(), width: Int.max, height: 2, supersample: 3)
        #expect(absurd.width == Image.maxSide && absurd.height == 1)
        absurd.accumulate(samples: 2000)
        #expect(absurd.image().width == Image.maxSide)
        // The histogram is held to the buckets of the largest picture: the
        // supersample gives way before the picture does.
        #expect(FractalFlame.Renderer.grid(width: 16_384, height: 16_384, supersample: 3) == (16_384, 16_384, 1))
        #expect(FractalFlame.Renderer.grid(width: 8000, height: 8000, supersample: 3) == (8000, 8000, 2))
        #expect(FractalFlame.Renderer.grid(width: 1000, height: 1000, supersample: 3) == (1000, 1000, 3))
        #expect(FractalFlame.Renderer.grid(width: 100, height: 100, supersample: 9).supersample == 3)
        #expect(FractalFlame.Renderer.grid(width: 100, height: 100, supersample: -2).supersample == 1)
    }

    @Test func aFlameOfNoCountableQualityIsDark() {
        var rng = SplitMix64(seed: 3)
        for quality in [Double.infinity, .nan, 1e300, -1] {
            let image = flame().render(width: 24, height: 24, quality: quality, using: &rng)
            #expect(image.width == 24 && image.height == 24, "quality \(quality)")
            #expect(!isLit(image), "quality \(quality) lit the picture")
        }
        #expect(isLit(flame().render(width: 24, height: 24, quality: 60, using: &rng)))
    }

    /// A transform's color is a place on the palette from 0 to 1. One set
    /// below that, or to no number, is its start, and one past it is its end:
    /// on a palette of red then blue, the picture is one or the other.
    @Test func aFlameColorThatIsNoColorIsAnEndOfThePalette() {
        var rng = SplitMix64(seed: 5)
        for (color, blue) in [(-1.0, false), (-1e9, false), (.nan, false), (-.infinity, false),
                              (5, true), (.infinity, true)] {
            var changed = flame()
            changed.colors = [Color(red: 1, green: 0, blue: 0), Color(red: 0, green: 0, blue: 1)]
            for index in changed.transforms.indices { changed.transforms[index].color = color }
            let image = changed.render(width: 24, height: 24, quality: 40, using: &rng)
            let bytes = image.premultipliedPixels() ?? []
            var red = 0, other = 0
            for i in stride(from: 0, to: bytes.count, by: 4) { red += Int(bytes[i]); other += Int(bytes[i + 2]) }
            #expect(isLit(image), "color \(color)")
            if blue { #expect(red == 0 && other > 0, "color \(color): red \(red), blue \(other)") }
            else { #expect(other == 0 && red > 0, "color \(color): red \(red), blue \(other)") }
        }
        // A palette emptied after the flame was made is the white one an empty
        // palette is at the start.
        var bare = flame()
        bare.colors = []
        #expect(isLit(bare.render(width: 24, height: 24, quality: 40, using: &rng)))
    }

    @Test func aFlameWindowThatIsNoWindowDepositsNothing() {
        var rng = SplitMix64(seed: 5)
        for window in [Rectangle(x: -1, y: .nan, width: 2, height: 2),
                       Rectangle(x: -1, y: -1, width: 2, height: 1e-300),
                       Rectangle(x: -.infinity, y: -1, width: 2, height: 2)] {
            var changed = flame()
            changed.window = window
            #expect(!isLit(changed.render(width: 16, height: 16, quality: 40, using: &rng)), "window \(window) caught a point")
        }
        // A map that throws every point far past the window, by a finite
        // number: the place it lands is past any whole number.
        let far = FractalFlame(transforms: [.init(map: IFS.Map(0.5, 0, 0, 0.5, 1e30, 0)),
                                            .init(map: IFS.Map(0.5, 0, 0, 0.5, 0, -1e300))])
        #expect(!isLit(far.render(width: 16, height: 16, quality: 40, using: &rng)))
    }

    @Test func aFlameWeightThatIsNoWeightRendersNothing() {
        var rng = SplitMix64(seed: 5)
        var heavy = flame()
        heavy.transforms[0].map.weight = .infinity
        #expect(!isLit(heavy.render(width: 16, height: 16, quality: 40, using: &rng)))
    }

    /// A flame whose every point is not a number ends its slice. A lost point
    /// takes nothing from the samples asked for, so with no limit the orbit
    /// would start again for ever: past ten thousand lost in a row, each lost
    /// point takes one.
    @Test func aFlameWhoseEveryPointIsNotANumberEnds() {
        let lost = FractalFlame(transforms: [.init(map: IFS.Map(0.5, 0, 0, 0.5, .nan, 0))])
        let renderer = FractalFlame.Renderer(lost, width: 16, height: 16)
        renderer.accumulate(samples: 100_000)
        #expect(renderer.samples == 100_000)
        #expect(!isLit(renderer.image()))
    }

    /// A flame that loses points, by one transform that throws every point it
    /// is handed past any number: what it draws in two slices is what it draws
    /// in one, whether it loses half its points or nearly all of them.
    @Test func slicesOfAFlameThatLosesPointsCompose() {
        let away = FractalFlame.Transform(map: IFS.Map(0, 0, 0, 0, 1e308, 0), variations: [.init(.linear, 2)])
        for weight in [1.0, 2999] {
            var lossy = flame()
            var thrower = away
            thrower.map.weight = weight
            lossy.transforms.append(thrower)
            // The heavy thrower loses three thousand points for each it lands,
            // so it is asked for fewer.
            let total = weight == 1 ? 6000 : 400
            let whole = FractalFlame.Renderer(lossy, width: 24, height: 24, seed: 7)
            whole.accumulate(samples: total)
            let sliced = FractalFlame.Renderer(lossy, width: 24, height: 24, seed: 7)
            sliced.accumulate(samples: 1)
            sliced.accumulate(samples: total / 2 - 1)
            sliced.accumulate(samples: total - total / 2)
            #expect(whole.image().premultipliedPixels() == sliced.image().premultipliedPixels(),
                    "a thrower of weight \(weight)")
            #expect(whole.samples == total && sliced.samples == total)
            if weight == 1 { #expect(isLit(whole.image())) }
        }
    }

    /// A flame that has lost ten thousand points in a row is not ended by it:
    /// each further lost point takes a sample until one lands, and from there
    /// the flame draws as it did. Here one transform in three thousand lands a
    /// point, so a run of ten thousand lost is certain early on.
    @Test func aFlameThatLostTenThousandPointsGoesOnWhenOneLands() {
        var lossy = flame()
        for index in lossy.transforms.indices { lossy.transforms[index].map.weight = 1 / Double(lossy.transforms.count) }
        var thrower = FractalFlame.Transform(map: IFS.Map(0, 0, 0, 0, 1e308, 0), variations: [.init(.linear, 2)])
        thrower.map.weight = 2999
        lossy.transforms.append(thrower)
        let renderer = FractalFlame.Renderer(lossy, width: 24, height: 24, seed: 7)
        func lit() -> Int {
            let bytes = renderer.image().premultipliedPixels() ?? []
            return stride(from: 0, to: bytes.count, by: 4).filter { bytes[$0] > 0 || bytes[$0 + 1] > 0 || bytes[$0 + 2] > 0 }.count
        }
        renderer.accumulate(samples: 2000)
        let early = lit()
        renderer.accumulate(samples: 60_000)
        let late = lit()
        #expect(late >= early + 40, "\(early) pixels lit after the first slice, \(late) after the second")
        #expect(renderer.samples == 62_000)
    }

    /// A gamma, a vibrancy, or a brightness that is not a number takes its
    /// lowest value: no brightness is dark, and the other two still develop.
    @Test func aFlameDevelopsWithNumbersThatAreNotNumbers() {
        let cases: [(gamma: Double, vibrancy: Double, brightness: Double, lit: Bool)] = [
            (.nan, 1, 1, true), (2.2, .nan, 1, true), (2.2, 1, .nan, false), (-.infinity, -.infinity, -1, false),
        ]
        for (gamma, vibrancy, brightness, lit) in cases {
            var changed = flame()
            changed.gamma = gamma
            changed.vibrancy = vibrancy
            changed.brightness = brightness
            let renderer = FractalFlame.Renderer(changed, width: 16, height: 16, supersample: 2)
            renderer.accumulate(samples: 20_000)
            #expect(isLit(renderer.image()) == lit, "gamma \(gamma), vibrancy \(vibrancy), brightness \(brightness)")
        }
        // A brightness past any number does not stop the develop.
        var bright = flame()
        bright.gamma = 0
        bright.brightness = .infinity
        let renderer = FractalFlame.Renderer(bright, width: 16, height: 16)
        renderer.accumulate(samples: 20_000)
        #expect(renderer.image().width == 16)
    }

    @Test func aRandomFlameHasAtMostAsManyTransformsAsThePaletteHasEntries() {
        var rng = SplitMix64(seed: 9)
        #expect(FractalFlame.random(transformCount: Int.max, using: &rng).transforms.count == 256)
        #expect(FractalFlame.random(transformCount: 12, using: &rng).transforms.count == 12)
        #expect(FractalFlame.random(transformCount: -3, using: &rng).transforms.count == 2)
    }

    @Test func theSampleBudgetOfARenderIsACountOrNone() {
        #expect(Image.sampleBudget(quality: 10, width: 4, height: 3) == 120)
        #expect(Image.sampleBudget(quality: 0.5, width: 4, height: 3) == 6)
        #expect(Image.sampleBudget(quality: .infinity, width: 4, height: 3) == 0)
        #expect(Image.sampleBudget(quality: .nan, width: 4, height: 3) == 0)
        #expect(Image.sampleBudget(quality: 1e300, width: 4, height: 3) == 0)
        #expect(Image.sampleBudget(quality: -2, width: 4, height: 3) == 0)
    }

    // MARK: The photo mosaic

    @Test func aMosaicGridIsHeldByItsCellsAndKeepsItsShape() {
        let picture = photo()
        // A long strip of cells is few cells: it is the grid asked for.
        let strip = picture.mosaic(of: [picture], columns: 20_000, rows: 1)
        #expect(strip.columns == 20_000 && strip.rows == 1 && strip.tiles.count == 20_000)
        #expect(PhotoMosaic.grid(columns: Int.max, rows: 2) == (16_384, 1))
        let most = PhotoMosaic.grid(columns: 16_384, rows: 16_384)
        #expect(most.columns == most.rows)
        #expect(most.columns * most.rows * MemoryLayout<MosaicTile>.stride <= Image.gridBudget)
        #expect(PhotoMosaic.grid(columns: 0, rows: -9) == (1, 1))
    }

    @Test func theUsesOfAnyCountOfPictures() {
        let picture = photo()
        let mosaic = picture.mosaic(of: [picture, picture, picture], columns: 2, rows: 2)
        #expect(mosaic.uses(of: 3).count == 3 && mosaic.uses(of: 3).reduce(0, +) == 4)
        #expect(mosaic.uses(of: 1).count == 1)
        #expect(mosaic.uses(of: 0).isEmpty)
        #expect(mosaic.uses(of: -1).isEmpty)
        // No tile names a picture past the three the mosaic was made from.
        #expect(mosaic.uses(of: Int.max).count == 3)
        #expect(mosaic.uses(of: 5000).count == 3)
    }

    // MARK: The halftone screen

    @Test func aScreenOverAnImpossibleBoxMakesNoDots() {
        let picture = photo()
        let plain = halftoneDots(of: picture, pitch: 4, angle: 0.3,
                                 bounds: Rectangle(x: 0, y: 0, width: 200, height: 200), inverted: false)
        #expect(!plain.isEmpty)
        // A screen of 160,000 cells over a picture with a pixel for each.
        let fine = Image(width: 400, height: 400, color: .white)
        for y in 0 ..< 400 { for x in 0 ..< 400 where (x / 8 + y / 8) % 2 == 0 { fine[x, y] = .black } }
        let screen = halftoneDots(of: fine, pitch: 2, angle: 0.3,
                                  bounds: Rectangle(x: 0, y: 0, width: 800, height: 800), inverted: false)
        #expect(screen.count > 20_000)
        for side in [8e9, 1e30, Double.greatestFiniteMagnitude] {
            let dots = halftoneDots(of: picture, pitch: 2, angle: 0,
                                    bounds: Rectangle(x: 0, y: 0, width: side, height: side), inverted: false)
            #expect(dots.isEmpty, "a screen \(side) units a side made \(dots.count) dots")
        }
    }

    /// The cells a screen may hold are counted in bytes, not by a side: a box
    /// of 32,760 at a pitch of two is 268 million cells and six arrays, 12 GiB.
    @Test func aScreenIsHeldByItsCells() {
        #expect(halftoneCellsFit(columns: 2000, rows: 2800))
        #expect(halftoneCellsFit(columns: 60_000, rows: 100))
        #expect(!halftoneCellsFit(columns: 16_383, rows: 16_383))
        #expect(!halftoneCellsFit(columns: Int.max, rows: Int.max))
        #expect(!halftoneCellsFit(columns: 0, rows: 5))
    }

    /// A box so far from the origin that its corners are one number: the
    /// lattice comes out a few cells wide, and the picture's pixels walk off
    /// it, by steps that can pass any count. No cell is read that the lattice
    /// does not have, and no step is made a whole number before it is tested.
    @Test func aBoxFarFromTheOriginReadsNoCellItDoesNotHave() {
        let picture = photo()
        for (origin, side) in [(1e30, 200.0), (-1e30, 200), (1e17, 200), (4e15, 200), (1e40, 1e21)] {
            let dots = halftoneDots(of: picture, pitch: 2, angle: 0,
                                    bounds: Rectangle(x: origin, y: origin, width: side, height: side), inverted: false)
            #expect(dots.count <= 64, "origin \(origin): \(dots.count) dots from 64 pixels")
        }
    }

    @Test func aScreenAtAnAngleOrInABoxThatIsNotANumberMakesNoDots() {
        let picture = photo()
        let box = Rectangle(x: 0, y: 0, width: 200, height: 200)
        #expect(halftoneDots(of: picture, pitch: 4, angle: .nan, bounds: box, inverted: false).isEmpty)
        #expect(halftoneDots(of: picture, pitch: 4, angle: .infinity, bounds: box, inverted: false).isEmpty)
        #expect(halftoneDots(of: picture, pitch: 4, angle: 0,
                             bounds: Rectangle(x: .nan, y: 0, width: 200, height: 200), inverted: false).isEmpty)
        #expect(!halftoneDots(of: picture, pitch: .nan, angle: 0, bounds: box, inverted: false).isEmpty)
    }

    // MARK: Textures made from numbers

    @Test func aComputeTextureIsFittedToTheLargestTexture() {
        let wide = ComputeTexture(width: 16_385, height: 2)
        #expect(wide.width == Image.maxSide && wide.height == 2)
        let strip = ComputeTexture(width: 32_768, height: 100)
        #expect(strip.width == Image.maxSide && strip.height == 50)
        let impossible = ComputeTexture(width: Int.max, height: Int.max, format: .r32Float)
        #expect(impossible.width == Image.maxSide && impossible.height == Image.maxSide)
        let none = ComputeTexture(width: 0, height: -3)
        #expect(none.width == 1 && none.height == 1)
    }

    /// A simulation dispatches over the grid its textures have, not the one it
    /// was asked for.
    @Test func aSimulationIsTheSizeOfItsTextures() {
        let simulation = Simulation(width: 16_385, height: 2, step: "result = value;")
        #expect(simulation.width == simulation.current.width && simulation.height == simulation.current.height)
        #expect(simulation.width == Image.maxSide)
        let mold = Physarum(agents: 16, width: 32_768, height: 100, seed: 1)
        #expect(mold.width == Image.maxSide && mold.height == 50)
    }

    @Test func aLayerKeepsItsOwnSizeAndLowersItsScaleToFit() {
        let sketch = Sketch()
        // A layer's width and height are its coordinates. Twenty thousand
        // across at half scale is a texture of ten thousand.
        let wide = sketch.makeRenderTarget(width: 20_000, height: 100, scale: 0.5)
        #expect(wide.width == 20_000 && wide.height == 100 && wide.scale == 0.5)
        #expect(wide.pixelWidth == 10_000 && wide.pixelHeight == 50)
        // 16,384.2 pixels rounds to the largest texture: nothing to lower.
        let legal = sketch.makeRenderTarget(width: 7802, height: 5, scale: 2.1)
        #expect(legal.scale == 2.1 && legal.pixelWidth == Image.maxSide && legal.pixelHeight == 11)
        // Past it, one scale for both axes.
        let fine = sketch.makeRenderTarget(width: 8000, height: 100, scale: 4)
        #expect(fine.width == 8000 && fine.height == 100)
        #expect(fine.pixelWidth == Image.maxSide)
        #expect(abs(fine.scale - Double(Image.maxSide) / 8000) < 1e-12)
        #expect(fine.pixelHeight == Int((100 * fine.scale).rounded()))
        let over = sketch.makeRenderTarget(width: 16_385, height: 2)
        #expect(over.width == 16_385 && over.pixelWidth == Image.maxSide && over.scale < 1)
        let plain = sketch.makeRenderTarget(width: 1000, height: 500, scale: 2)
        #expect(plain.scale == 2 && plain.pixelWidth == 2000 && plain.pixelHeight == 1000)
        // A layer's own side has a limit too, the most the largest texture
        // holds at the lowest scale: past it the layer is smaller, same shape.
        let most = sketch.makeRenderTarget(width: RenderTarget.maxLogicalSide, height: 10, scale: 0.05)
        #expect(most.width == 327_680 && most.scale == 0.05 && most.pixelWidth == Image.maxSide)
        let impossible = sketch.makeRenderTarget(width: Int.max, height: Int.max, scale: 4)
        #expect(impossible.width == 327_680 && impossible.height == 327_680)
        #expect(impossible.pixelWidth == Image.maxSide && impossible.pixelHeight == Image.maxSide)
        let thin = sketch.makeRenderTarget(width: Int.max, height: 1)
        #expect(thin.width == 327_680 && thin.height == 1 && thin.pixelWidth == Image.maxSide)
        let tall = sketch.makeRenderTarget(width: 1_000_000, height: 2_000_000)
        #expect(tall.width == 163_840 && tall.height == 327_680)
        let none = sketch.makeRenderTarget(width: 0, height: -2)
        #expect(none.width == 1 && none.height == 1 && none.scale == 1)
    }

    /// A field, a feedback layer, and an accumulator keep a scale of their own
    /// beside their layer's, and a shader is handed it: the two are one number.
    @Test func aFieldAFeedbackAndAnAccumulatorAgreeWithTheirLayers() {
        let sketch = Sketch()
        for (width, height) in [(8192, 64), (Int.max, 2), (300, 200), (327_681, 30), (327_689, 30), (400_000, 400_000)] {
            let field = sketch.makeSimField(.gameOfLife(), width: width, height: height, scale: 4)
            #expect(field.width == field.writeLayer.width && field.height == field.writeLayer.height, "a field of \(width)")
            #expect(field.scale == field.writeLayer.scale, "a field of \(width)")
            #expect(field.pixelWidth == field.writeLayer.pixelWidth && field.pixelHeight == field.writeLayer.pixelHeight)
            let feedback = sketch.makeFeedback(width: width, height: height, scale: 4)
            #expect(feedback.width == feedback.writeLayer.width && feedback.height == feedback.writeLayer.height)
            #expect(feedback.scale == feedback.writeLayer.scale, "a feedback layer of \(width)")
            #expect(feedback.pixelWidth == feedback.writeLayer.pixelWidth && feedback.pixelHeight == feedback.writeLayer.pixelHeight)
            let accumulator = sketch.makeAccumulator(width: width, height: height, scale: 4)
            #expect(accumulator.width == accumulator.writeLayer.width)
            #expect(accumulator.scale == accumulator.writeLayer.scale, "an accumulator of \(width)")
            #expect(accumulator.pixelWidth == accumulator.writeLayer.pixelWidth
                    && accumulator.pixelHeight == accumulator.writeLayer.pixelHeight)
            // A scale that was lowered is one the layer keeps as it is: fitting
            // it a second time changes nothing.
            #expect(feedback.scale == feedback.previousLayer.scale)
            #expect(feedback.pixelHeight == feedback.previousLayer.pixelHeight)
            #expect(field.pixelWidth <= Image.maxSide && feedback.pixelWidth <= Image.maxSide)
        }
    }

    /// A note that carries a size is said once for its kind, however many
    /// sizes arrive: a sketch that changes a size every frame says it once.
    @Test func aNoteWithASizeInItIsKeptOnceForItsKind() {
        let sketch = Sketch()
        _ = sketch.makeRenderTarget(width: 20_000, height: 10, scale: 2)
        _ = Image.heldSize(of: "a test grid", width: 40_000, height: 40_000)
        _ = FractalFlame.Renderer.grid(width: 9000, height: 9000, supersample: 3)
        _ = sketch.makeFeedback(width: 9000, height: 10, scale: 4)
        let before = Image.notedCount
        for step in 1 ..< 40 {
            _ = sketch.makeRenderTarget(width: 20_000 + step, height: 10, scale: 2)
            _ = sketch.makeRenderTarget(width: 400_000 + step, height: 10)
            _ = sketch.makeFeedback(width: 9000 + step, height: 10, scale: 4)
            _ = Image.heldSize(of: "a test grid", width: 40_000 + step, height: 40_000)
            _ = FractalFlame.Renderer.grid(width: 9000 + step, height: 9000, supersample: 3)
        }
        #expect(Image.notedCount == before, "\(Image.notedCount - before) more notes for sizes of kinds already said")
        #expect(Image.hasNoted("a layer past the largest texture"))
    }

    /// A layer of an impossible size is a layer: it is filled, filtered, and
    /// drawn. The two design filters make working textures from the layer's
    /// shape, and hold them to a texture for one this much wider than tall.
    @Test(.enabled(if: Snapshot.hasMetal))
    func aLayerOfAnImpossibleSizeIsFilledFilteredAndDrawn() throws {
        let frame = try EffectInvariantTests.render(side: 64) { s in
            s.background(.black)
            let thin = s.makeRenderTarget(width: Int.max, height: 1)
            s.withTarget(thin) { s.background(Color(red: 1, green: 0.5, blue: 0)) }
            s.drawImage(thin.filtered(.invert()).image, 0, 0, 64, 16)
            let wide = s.makeRenderTarget(width: 65_536, height: 512)
            s.withTarget(wide) { s.noStroke(); s.fill(.white); s.drawCircle(32_768, 256, 200) }
            s.drawImage(wide.filtered(.liquidMetal()).image, 0, 16, 64, 16)
            s.drawImage(wide.filtered(.gemSmoke()).image, 0, 32, 64, 16)
            _ = thin.image.cropped(toAspect: 1)
        }
        // The thin layer's orange, inverted, reached the canvas: blue over red.
        let top = frame.at(32, 8)
        #expect(top.z > top.x + 0.2, "the inverted layer reads \(top)")
    }

    // MARK: Channels packed from two maps

    @Test func channelsPackedFromTwoMapsTakeTheLargerMapsSize() {
        // A map 100,000 by 1 beside one 1 by 100,000: the widest width with the
        // tallest height would be ten billion pixels that neither map has.
        let size = Scene.repackSize(of: [(100_000, 1), (1, 100_000)])
        #expect(size.width * size.height == 100_000)
        #expect(Scene.repackSize(of: [(512, 512), (1024, 1024)]) == (1024, 1024))
        #expect(Scene.repackSize(of: [(2048, 512), (1024, 1024)]) == (2048, 512))
        #expect(Scene.repackSize(of: []) == (1, 1))
    }

    @Test func aPackedChannelReadsTheTexelUnderEachCell() {
        // A map as long as the packed picture, or shorter: each texel in turn,
        // repeated.
        #expect((0 ..< 4).map { Scene.repackSource($0, of: 4, from: 4) } == [0, 1, 2, 3])
        #expect((0 ..< 9).map { Scene.repackSource($0, of: 9, from: 3) } == [0, 0, 0, 1, 1, 1, 2, 2, 2])
        // A longer map: the texel under each cell's center, never the first of
        // its run.
        #expect((0 ..< 3).map { Scene.repackSource($0, of: 3, from: 9) } == [1, 4, 7])
        #expect((0 ..< 2).map { Scene.repackSource($0, of: 2, from: 5) } == [1, 3])
        #expect(Scene.repackSource(0, of: 1, from: 100_000) == 50_000)
    }
}

/// A picture loaded smaller than its file: `maxSide` on the loaders.
@Suite
@MainActor
struct SmallerDecodeTests {

    /// A 400 by 200 picture, translucent in its left half, as PNG bytes.
    private func pngBytes() throws -> Data {
        let picture = Image(width: 400, height: 200, color: Color(red: 0.8, green: 0.4, blue: 0.2))
        for y in 0 ..< 200 { for x in 0 ..< 200 { picture[x, y] = Color(red: 0.2, green: 0.6, blue: 1, alpha: 0.5) } }
        let data = NSMutableData()
        let destination = try #require(CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, picture.currentCGImage(), nil)
        try #require(CGImageDestinationFinalize(destination))
        return data as Data
    }

    private func file() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("ollin-smaller-decode-\(UUID().uuidString).png")
        try pngBytes().write(to: url)
        return url
    }

    @Test func aSmallerDecodeKeepsTheProportionsAndThePicture() throws {
        let url = try file()
        defer { try? FileManager.default.removeItem(at: url) }
        let whole = try Image(contentsOf: url)
        let small = try Image(contentsOf: url, maxSide: 100)
        #expect(small.width == 100 && small.height == 50)
        // The same picture, a quarter the size: each half keeps its color and
        // its coverage, read well inside the half.
        for (x, y) in [(20, 25), (80, 25)] {
            let a = small[x, y], b = whole[x * 4, y * 4]
            #expect(abs(a.red - b.red) < 0.02 && abs(a.green - b.green) < 0.02 && abs(a.blue - b.blue) < 0.02)
            #expect(abs(a.alpha - b.alpha) < 0.02, "coverage at \(x), \(y): \(a.alpha) against \(b.alpha)")
        }
        #expect(abs(small[20, 25].alpha - 0.5) < 0.02)
    }

    @Test func aPictureAlreadySmallEnoughLoadsAsItIs() throws {
        let url = try file()
        defer { try? FileManager.default.removeItem(at: url) }
        let whole = try Image(contentsOf: url)
        for limit in [400, 401, 5000, Int.max] {
            let same = try Image(contentsOf: url, maxSide: limit)
            #expect(same.width == 400 && same.height == 200)
            #expect(same.premultipliedPixels() == whole.premultipliedPixels())
            #expect(same.drawsSourceFile)
        }
    }

    /// A smaller decode is not the file, so a page export carries the smaller
    /// picture and never the file's own bytes in its place.
    @Test func aSmallerDecodeIsNotTheFile() throws {
        let url = try file()
        defer { try? FileManager.default.removeItem(at: url) }
        #expect(try Image(contentsOf: url).drawsSourceFile)
        #expect(try !Image(contentsOf: url, maxSide: 100).drawsSourceFile)
    }

    /// The limit is the caller's own number, whatever a texture holds: a strip
    /// wider than the largest texture, asked for at a limit it already fits,
    /// is the file.
    @Test func aWideFileAskedForAtALimitItFitsLoadsWhole() throws {
        let strip = Image(width: 20_000, height: 1, color: .red)
        let data = NSMutableData()
        let destination = try #require(CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, strip.currentCGImage(), nil)
        try #require(CGImageDestinationFinalize(destination))
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("ollin-smaller-decode-strip-\(UUID().uuidString).png")
        try (data as Data).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        let whole = try Image(contentsOf: url, maxSide: 25_000)
        #expect(whole.width == 20_000 && whole.height == 1 && whole.drawsSourceFile)
        let smaller = try Image(contentsOf: url, maxSide: 18_000)
        #expect(smaller.width == 18_000 && !smaller.drawsSourceFile)
    }

    /// The loaders are still functions of one argument, so a list of paths
    /// maps through them by name.
    @Test func theLoadersStillMapOverAList() throws {
        let url = try file()
        defer { try? FileManager.default.removeItem(at: url) }
        let sketch = Sketch()
        let byURL = try [url, url].map(sketch.loadImage)
        let byPath = try [url.path].map(sketch.loadImage)
        let made = try [url].map(Image.init(contentsOf:))
        #expect(byURL.count == 2 && byPath[0].width == 400 && made[0].height == 200)
    }

    @Test func aLimitOfNothingIsOnePixel() throws {
        let data = try pngBytes()
        for limit in [0, -7, Int.min] {
            let tiny = try Image(data: data, maxSide: limit)
            #expect(tiny.width == 1 && tiny.height == 1, "maxSide \(limit) gave \(tiny.width) by \(tiny.height)")
        }
    }

    @Test func bytesAndTheSketchCallTakeTheLimitToo() throws {
        let data = try pngBytes()
        let small = try Image(data: data, maxSide: 40)
        #expect(small.width == 40 && small.height == 20)
        let url = try file()
        defer { try? FileManager.default.removeItem(at: url) }
        let sketch = Sketch()
        #expect(try sketch.loadImage(url.path, maxSide: 200).width == 200)
        #expect(try sketch.loadImage(url, maxSide: 200).height == 100)
        #expect(try sketch.loadImage(url.path).width == 400)
    }

    @Test func bytesThatAreNoPictureAreRefusedAtAnyLimit() {
        #expect(throws: FileError.self) { try Image(data: Data([1, 2, 3]), maxSide: 100) }
        #expect(throws: FileError.self) {
            try Image(contentsOf: URL(fileURLWithPath: "/nowhere/at/all.png"), maxSide: 100)
        }
    }
}

/// What `resized` and `cropped` return for a picture the GPU holds.
@Suite
@MainActor
struct HeldOnTheGPUTests {

    @Test func aLayersPictureResizesAndCropsToABlankOfTheSizeAsked() {
        let sketch = Sketch()
        let layer = sketch.makeRenderTarget(width: 64, height: 64)
        let held = layer.image
        #expect(!held.hasCPUPixels)
        let small = held.resized(width: 8, height: 4)
        #expect(small.width == 8 && small.height == 4 && small.hasCPUPixels)
        #expect(small[3, 2] == .clear)
        #expect(Image.hasNoted("held on the GPU: resized(width:height:)"))
        let piece = held.cropped(x: 2, y: 2, width: 5, height: 3)
        #expect(piece.width == 5 && piece.height == 3 && piece.hasCPUPixels)
        #expect(piece[1, 1] == .clear)
        #expect(Image.hasNoted("held on the GPU: cropped(x:y:width:height:)"))
    }
}
