import CoreGraphics
import Foundation
import Metal
import Testing
import simd
import COllinShaders
@testable import Ollin

/// Light accumulation: the radiometric particle style, the running mean an
/// `Accumulator` keeps, the single-precision layers, the print filter, the camera a
/// kernel projects through, and the ball scatter. The CPU checks run everywhere;
/// the renders are Metal-gated and refuse themselves without a GPU.
@Suite
@MainActor
struct LightAccumulationTests {

    // MARK: CPU

    /// `append(camera:aspect:)` writes the view then the projection, 128 bytes, as
    /// the shared `OllinCameraMatrices` a kernel reads.
    @Test func cameraParamsPackTheMatrices() {
        let camera = Camera3D.perspective(eye: Vector3(3, 4, 12), target: Vector3(0, 1, 0))
        var params = ComputeParams()
        params.append(camera: camera, aspect: 1.5)
        #expect(params.bytes.count == 128)
        let packed = params.bytes.withUnsafeBytes { $0.load(as: OllinCameraMatrices.self) }
        #expect(packed.view == camera.viewMatrix)
        #expect(packed.projection == camera.projectionMatrix(aspect: 1.5))
        #expect(camera.matrices(aspect: 1.5).view == camera.viewMatrix)
        // Anything appended after it lands past the matrices, so a kernel's struct
        // can begin with the camera and carry its own fields after.
        params.append(SIMD4<Float>(1, 2, 3, 4))
        #expect(params.bytes.count == 144)
    }

    /// Length sampling shares a pass's points by length times weight, at least
    /// one per line; per-line sampling gives a line its weight's share of the
    /// count, at least one and at most all of it; a line with no light gets no
    /// points under either, and takes no part in the sharing.
    @Test func lineSprayPointCounts() {
        let lines = [
            SprayLine(from: .zero, to: Vector3(1, 0, 0)),
            SprayLine(from: .zero, to: Vector3(0, 3, 0)),
            SprayLine(from: .zero, to: Vector3(0, 0, 1), weight: 2),
            SprayLine(from: Vector3(1, 1, 1), to: Vector3(1, 1, 1)),    // zero length
        ]
        #expect(LineSpray.pointCounts(for: lines, sampling: .perLine(25)) == [25, 25, 25, 25])
        // Weighted lengths 1, 3, 2, 0 over a hundred points: 16, 50, 33, and one.
        #expect(LineSpray.pointCounts(for: lines, sampling: .byLength(pointsPerPass: 100)) == [16, 50, 33, 1])

        let shares = [1, 0.5, 0.02, 0, 7].map {
            SprayLine(from: .zero, to: Vector3(1, 0, 0), weight: $0)
        }
        #expect(LineSpray.pointCounts(for: shares, sampling: .perLine(25)) == [25, 13, 1, 1, 25])

        var withDark = lines
        withDark.insert(SprayLine(from: .zero, to: Vector3(0, 9, 0), light: .zero), at: 1)
        #expect(LineSpray.pointCounts(for: withDark, sampling: .perLine(25)) == [25, 0, 25, 25, 25])
        #expect(LineSpray.pointCounts(for: withDark, sampling: .byLength(pointsPerPass: 100)) == [16, 0, 50, 33, 1],
                "the dark line's length takes none of the pass")
        let lightAtOneEnd = SprayLine(from: .zero, to: Vector3(1, 0, 0), light: .zero,
                                      endLight: SIMD3(0, 0, 1))
        #expect(LineSpray.pointCounts(for: [lightAtOneEnd], sampling: .perLine(25)) == [25],
                "light at one end is light")
    }

    /// Per-line sampling packs the lit lines' records to the front and pads to
    /// the lines given; each record carries its count, and one over it.
    @Test func perLineRecordsCarryTheirCountsAndSkipTheDark() {
        let lit = SprayLine(from: .zero, to: Vector3(1, 0, 0), light: SIMD3(repeating: 1), weight: 0.25)
        let dark = SprayLine(from: .zero, to: Vector3(0, 1, 0), light: .zero)
        let lines = [dark, lit, dark]
        let sampling = LineSpray.Sampling.perLine(300)
        let counts = LineSpray.pointCounts(for: lines, sampling: sampling)
        let records = LineSpray.records(for: lines, counts: counts, sampling: sampling)
        #expect(records.count == 3, "the records run on to the lines given")
        #expect(records[0].end.w == 75 && abs(records[0].start.w - 1 / 75) < 1e-7,
                "the lit line leads, with its share of the slots and one over it")
        #expect(records[1].end.w == 0 && records[2].end.w == 0)
        #expect(LineSpray.pointTable(counts: counts, sampling: sampling).table == nil,
                "per-line sampling needs no table")
        #expect(LineSpray.pointTable(counts: counts, sampling: sampling).points == 300,
                "one lit line's slots, and none for the dark ones")
    }

    /// A piece with no light costs nothing: a scene of three pieces where two
    /// are dark dispatches the one lit piece's points and draws its picture to
    /// the byte, under either sampling.
    @Test(.enabled(if: Snapshot.hasMetal),
          arguments: [LineSpray.Sampling.perLine(300), .byLength(pointsPerPass: 900)])
    func aDarkPieceCostsNothing(sampling: LineSpray.Sampling) throws {
        let alone = PieceSpraySketch()
        alone.sampling = sampling
        let one = try OllinApp.image(of: alone, frame: 4)
        let padded = PieceSpraySketch()
        padded.sampling = sampling
        padded.dark = 2
        let three = try OllinApp.image(of: padded, frame: 4)
        #expect(padded.spray.pointsInAPass == alone.spray.pointsInAPass,
                "three pieces dispatch \(padded.spray.pointsInAPass) points, one \(alone.spray.pointsInAPass)")
        #expect(printedLight(of: one, exposure: 40) > 0.1, "the lit piece drew")
        #expect(pixelsEqual(one, three), "the dark pieces changed the picture")
    }

    /// A weight below 1 under per-line sampling draws its share of the points
    /// and the same light: a quarter of the slots carry four times the light
    /// each, and the slots past them deposit nothing.
    @Test(.enabled(if: Snapshot.hasMetal))
    func aWeightDrawsAShareOfThePointsAtTheSameLight() throws {
        let full = PieceSpraySketch()
        let all = printedLight(of: try OllinApp.image(of: full, frame: 6), exposure: 40)
        let quarter = PieceSpraySketch()
        quarter.weight = 0.25
        let share = printedLight(of: try OllinApp.image(of: quarter, frame: 6), exposure: 40)
        #expect(all > 0.1)
        #expect(abs(share / all - 1) < 0.03, "a quarter of the points developed \(share / all) of the light")
    }

    /// A spray whose pieces all go dark adds passes of no light, so its picture
    /// goes dark rather than holding the last one it had.
    @Test(.enabled(if: Snapshot.hasMetal))
    func aSprayThatGoesDarkDevelopsDark() throws {
        let lit = PieceSpraySketch()
        lit.dark = 2
        let before = try OllinApp.image(of: lit, frame: 2)
        #expect(printedLight(of: before, exposure: 40) > 0.1, "the piece drew while it was lit")
        let fading = PieceSpraySketch()
        fading.dark = 2
        fading.darkFrom = 3
        let after = try OllinApp.image(of: fading, frame: 6)
        #expect(pixels(of: after).enumerated().allSatisfy { $0.offset % 4 == 3 || $0.element <= 1 },
                "the dark scene still shows light")
        #expect(fading.spray.passes == 4 * fading.spray.passesPerFrame, "the dark frames still add their passes")
    }

    /// A spray line's optional end values default to the start's, and the tone
    /// form converts on the way in: the light is the color's linear RGB times
    /// the intensity.
    @Test func sprayLineDefaults() {
        let line = SprayLine(from: .zero, to: Vector3(1, 0, 0), color: .orange, intensity: 3)
        #expect(line.light == Color.orange.linearRGB * 3)
        #expect(line.endLight == line.light)
        #expect(line.weight == 1)
        #expect(line.length == 1)
        let lit = SprayLine(from: .zero, to: Vector3(1, 0, 0), light: SIMD3(0.2, 0.1, 0.05))
        #expect(lit.endLight == lit.light)
    }

    /// The two ways of naming a line's light meet exactly: a white line at
    /// intensity 0.4 is the line whose light is 0.4 in every channel, and a
    /// line given its light reads back as the tone that light encodes.
    @Test func sprayLineLightAndToneAreOneNumber() {
        let byTone = SprayLine(from: .zero, to: Vector3(1, 0, 0), color: .white, intensity: 0.4)
        let byLight = SprayLine(from: .zero, to: Vector3(1, 0, 0), light: SIMD3(repeating: 0.4))
        #expect(byTone == byLight)
        let radiance = Color.coral.linearRGB * 2.5
        let line = SprayLine(from: .zero, to: Vector3(0, 1, 0), light: radiance, endLight: radiance * 0.5)
        let tone = Color(linear: line.light / 2.5)
        #expect(abs(tone.red - Color.coral.red) < 1e-12 && abs(tone.green - Color.coral.green) < 1e-12
                && abs(tone.blue - Color.coral.blue) < 1e-12)
        #expect(line.endLight == radiance * 0.5)
    }

    /// The develop filter is one fragment pass carrying the exposure and the
    /// ground as display components.
    @Test func developIsOnePass() {
        let pass = Filter.develop(exposure: 2, ground: Color(red: 0.1, green: 0.2, blue: 0.3))
            .singlePass(width: 8, height: 8, resolve: { $0 })
        #expect(pass?.fragment == "ollin_fx_develop")
        #expect(pass?.params.first == SIMD4<Float>(2, 0, 0, 0))
        #expect(pass?.params.last == SIMD4<Float>(0.1, 0.2, 0.3, 1))
    }

    // MARK: Metal-gated

    /// The `.light` style deposits each particle's area, wherever it lands: five
    /// thousand one-pixel discs at random positions sum to their area times
    /// their alpha, half-pixel discs to a quarter of that, and the default `.marks`
    /// style (perceptual coverage, for ink) lands well above the light sum.
    @Test(.enabled(if: Snapshot.hasMetal))
    func lightParticlesDepositTheirArea() throws {
        let count = 5000
        let alpha: Float = 0.25
        func total(size: Float, style: ParticleStyle) throws -> Double {
            let sketch = ParticleDepositSketch(count: count, size: size, alpha: alpha, style: style)
            let image = try OllinApp.image(of: sketch, frame: 0)
            return linearSum(of: image)
        }
        let expected = Double(count) * Double.pi / 4 * Double(alpha)
        let onePixel = try total(size: 1, style: .light)
        let halfPixel = try total(size: 0.5, style: .light)
        let twoPixel = try total(size: 2, style: .light)
        let marks = try total(size: 1, style: .marks)
        #expect(abs(onePixel - expected) / expected < 0.08, "one-pixel light: \(onePixel) vs \(expected)")
        #expect(abs(halfPixel / onePixel - 0.25) < 0.05, "half-pixel light: \(halfPixel / onePixel)")
        #expect(abs(twoPixel / onePixel - 4) < 0.4, "two-pixel light: \(twoPixel / onePixel)")
        #expect(marks > onePixel * 1.3, "marks \(marks) should read brighter than light \(onePixel)")
    }

    /// A one-pixel light particle lands in the texel that holds it (a neighbor or
    /// three may share it under multisampling) and deposits its whole area.
    @Test(.enabled(if: Snapshot.hasMetal))
    func oneLightPixelLightsOnePixel() throws {
        let sketch = ParticleDepositSketch(count: 1, size: 1, alpha: 1, style: .light,
                                           fixed: SIMD2<Float>(100.3, 200.7))
        let image = try OllinApp.image(of: sketch, frame: 0)
        let lit = litPixels(of: image)
        #expect(lit.count >= 1 && lit.count <= 4, "lit texels: \(lit.count)")
        #expect(lit.allSatisfy { abs($0.x - 100) <= 1 && abs($0.y - 200) <= 1 })
        let sum = lit.reduce(0.0) { $0 + $1.value }
        #expect(abs(sum - Double.pi / 4) < 0.08, "deposit \(sum)")
    }

    /// A buffer whose largest size the sketch named draws each particle as one
    /// point primitive, and the points land where the quads land: three thousand
    /// particles at four sizes, in both styles, drawn as points and as quads,
    /// agree to the byte but for the present pass's dither (one level), with the
    /// same light in the frame. Sizes under a pixel, at one, and over it, since
    /// the one-texel and the disc paths are different code.
    @Test(.enabled(if: Snapshot.hasMetal))
    func aNamedSizeDrawsEachParticleAsOnePointOnTheSamePixels() throws {
        defer { MetalRenderer.drawsParticlesAsPoints = true }
        for style in [ParticleStyle.light, .marks] {
            for size in [0.5, 1, 2, 6] as [Float] {
                func image(points: Bool) throws -> CGImage {
                    MetalRenderer.drawsParticlesAsPoints = points
                    let sketch = ParticleDepositSketch(count: 3000, size: size, alpha: 0.5, style: style,
                                                       maxSize: Double(size))
                    return try OllinApp.image(of: sketch, frame: 0)
                }
                let quads = try image(points: false)
                let points = try image(points: true)
                // The two forms read a fragment's offset from its particle by
                // different routes (the quad interpolates it from corners the
                // rasterizer has snapped to its own grid, the point takes the
                // pixel's place on the attachment), which agree to a few
                // thousandths of a pixel. Over black a level is three
                // ten-thousandths of full light, so that reads as up to three.
                let worst = maxByteDifference(quads, points)
                #expect(worst <= 3, "\(style) at size \(size): points and quads differ by \(worst) levels")
                let a = linearSum(of: quads), b = linearSum(of: points)
                #expect(abs(a - b) <= 0.002 * a + 1e-6,
                        "\(style) at size \(size): quads deposit \(a), points \(b)")
            }
        }
    }

    /// A particle whose center sits just past the canvas's edge still lands the
    /// share of its light that falls inside, drawn as a point as it does as a
    /// quad: a point primitive is clipped as a square, not thrown away by its
    /// center. Three tenths past the edge, so the sliver inside holds some of
    /// the multisample pattern's positions on every axis (four tenths past it
    /// on y, neither path lands anything).
    @Test(.enabled(if: Snapshot.hasMetal))
    func aPointJustPastTheEdgeLandsItsShareInside() throws {
        defer { MetalRenderer.drawsParticlesAsPoints = true }
        for position in [SIMD2<Float>(-0.3, 100.5), SIMD2<Float>(511.7, 300.5),
                         SIMD2<Float>(200.5, -0.3), SIMD2<Float>(300.5, 511.6)] {
            func sum(points: Bool, size: Float) throws -> Double {
                MetalRenderer.drawsParticlesAsPoints = points
                let sketch = ParticleDepositSketch(count: 1, size: size, alpha: 1, style: .light,
                                                   fixed: position, maxSize: Double(size))
                return linearSum(of: try OllinApp.image(of: sketch, frame: 0))
            }
            for size in [1, 3] as [Float] {
                let quad = try sum(points: false, size: size)
                let point = try sum(points: true, size: size)
                #expect(quad > 0.01, "a particle at \(position) of size \(size) should land something inside")
                #expect(abs(quad - point) <= 0.03 * quad + 0.002,
                        "at \(position), size \(size): the quad lands \(quad), the point \(point)")
            }
        }
    }

    /// A light disc wider than the GPU's largest point keeps its whole area: the
    /// draw keeps the quad for it, since a point would be clipped to the cap (a
    /// 900-point disc clipped to a 511-texel square would keep two fifths). The
    /// named draw is the unnamed one to the byte, and the area is read loosely,
    /// since a disc this faint sits near the 8-bit floor.
    @Test(.enabled(if: Snapshot.hasMetal))
    func aLightDiscPastThePointCapKeepsItsArea() throws {
        defer { MetalRenderer.drawsParticlesAsPoints = true }
        let size: Float = 900
        let alpha: Float = 0.002
        func image(points: Bool) throws -> CGImage {
            MetalRenderer.drawsParticlesAsPoints = points
            let sketch = ParticleDepositSketch(count: 1, size: size, alpha: alpha, style: .light,
                                               fixed: SIMD2<Float>(540, 540), maxSize: Double(size), side: 1080)
            return try OllinApp.image(of: sketch, frame: 0)
        }
        let named = try image(points: true)
        let quad = try image(points: false)
        #expect(maxByteDifference(named, quad) == 0, "past the cap, the named draw is the quad's")
        let total = linearSum(of: named)
        let expected = Double.pi / 4 * Double(size) * Double(size) * Double(alpha)
        #expect(total > 0.9 * expected, "a 900-point light disc deposited \(total) of \(expected)")
    }

    /// Whether a named size fits a point is read against the pass's texels per
    /// point and the GPU's cap: the square the shader sizes, the disc plus its
    /// margin on the coarser axis, at most 511 texels. A one-texel light point
    /// always fits; a size that is not a number never does.
    @Test func aNamedSizeFitsAPointUpToTheCap() {
        let one = SIMD2<Float>(1, 1)
        #expect(MetalRenderer.particlePointFits(maxSize: 1, style: .light, pixelScale: one))
        #expect(MetalRenderer.particlePointFits(maxSize: 0, style: .light, pixelScale: one))
        #expect(MetalRenderer.particlePointFits(maxSize: 509, style: .light, pixelScale: one))
        #expect(!MetalRenderer.particlePointFits(maxSize: 510, style: .light, pixelScale: one))
        // A mark's square is its disc and two and a half texels.
        #expect(MetalRenderer.particlePointFits(maxSize: 508, style: .marks, pixelScale: one))
        #expect(!MetalRenderer.particlePointFits(maxSize: 509, style: .marks, pixelScale: one))
        // A supersampled export at four texels a point: the same disc is four
        // times the square.
        let four = SIMD2<Float>(4, 4)
        #expect(MetalRenderer.particlePointFits(maxSize: 127, style: .light, pixelScale: four))
        #expect(!MetalRenderer.particlePointFits(maxSize: 128, style: .light, pixelScale: four))
        #expect(MetalRenderer.particlePointFits(maxSize: 127, style: .marks, pixelScale: four))
        #expect(!MetalRenderer.particlePointFits(maxSize: 128, style: .marks, pixelScale: four))
        // The coarser axis decides.
        #expect(!MetalRenderer.particlePointFits(maxSize: 200, style: .light, pixelScale: SIMD2(1, 3)))
        #expect(!MetalRenderer.particlePointFits(maxSize: .nan, style: .light, pixelScale: one))
        #expect(!MetalRenderer.particlePointFits(maxSize: -1, style: .light, pixelScale: one))
    }

    /// `drawParticles(_:count:style:maxSize:)` carries the named size onto its
    /// batch, and nothing without it.
    @Test func drawParticlesRecordsTheNamedSize() {
        let drawer = Drawer()
        drawer.beginFrame()
        let buffer = ComputeBuffer([OllinParticle(position: .zero, velocity: .zero, color: SIMD4(repeating: 1),
                                                  size: 1, life: 1, seedA: 0, seedB: 0)])
        drawer.recordParticles(buffer, count: 1, style: .light, maxSize: 2.5)
        drawer.recordParticles(buffer, count: 1, style: .marks)
        #expect(drawer.batches.map(\.particleMaxSize) == [2.5, nil])
    }

    /// An accumulator hands back the mean: six passes of the same faint square read
    /// the same as one, the count matches, `passes:` divides, and a reset restarts.
    @Test(.enabled(if: Snapshot.hasMetal))
    func accumulatorHoldsTheMean() throws {
        let one = AccumulatorSketch()
        let first = try OllinApp.image(of: one, frame: 0)
        #expect(abs(centerLinear(of: first) - 0.2) < 0.02)
        #expect(one.light.passes == 1)

        let six = AccumulatorSketch()
        let sixth = try OllinApp.image(of: six, frame: 5)
        #expect(abs(centerLinear(of: sixth) - 0.2) < 0.02, "six passes should still read 0.2, not their sum")
        #expect(six.light.passes == 6)

        let doubled = AccumulatorSketch()
        doubled.passesPerBlock = 2
        let half = try OllinApp.image(of: doubled, frame: 2)
        #expect(abs(centerLinear(of: half) - 0.1) < 0.02, "two passes per block halve the mean")

        // `frameCount` is 1 on the first draw, so frame 5 is the sixth draw and a
        // reset at the start of the third leaves the third through sixth: four.
        let restarted = AccumulatorSketch()
        restarted.resetAtFrame = 3
        _ = try OllinApp.image(of: restarted, frame: 5)
        #expect(restarted.light.passes == 4)
    }

    /// A feedback layer summing a step under half float's spacing stalls at
    /// `.float16` and keeps climbing at `.float32`.
    @Test(.enabled(if: Snapshot.hasMetal))
    func singlePrecisionFeedbackKeepsAdding() throws {
        let half = FeedbackSumSketch(precision: .float16)
        let halfImage = try OllinApp.image(of: half, frame: 199)
        let single = FeedbackSumSketch(precision: .float32)
        let singleImage = try OllinApp.image(of: single, frame: 199)
        let stalled = centerLinear(of: halfImage)
        let climbed = centerLinear(of: singleImage)
        #expect(abs(stalled - 0.5) < 0.01, "half float should hold 0.5, read \(stalled)")
        #expect(abs(climbed - 0.54) < 0.01, "single float should reach 0.54, read \(climbed)")
    }

    /// The canvas pile does the same: `noClear()` stalls a faint sum at half
    /// float's spacing, and `noClear(precision: .float32)` keeps adding to the
    /// value the arithmetic predicts.
    @Test(.enabled(if: Snapshot.hasMetal))
    func singlePrecisionPileKeepsAdding() throws {
        let half = try OllinApp.image(of: PileSumSketch(precision: .float16), frame: 199)
        let single = try OllinApp.image(of: PileSumSketch(precision: .float32), frame: 199)
        let stalled = centerLinear(of: half)
        let climbed = centerLinear(of: single)
        #expect(abs(stalled - 0.5) < 0.01, "a half-float pile should hold 0.5, read \(stalled)")
        #expect(abs(climbed - 0.54) < 0.01, "a single-precision pile should reach 0.54, read \(climbed)")
    }

    /// Ten thousand passes a frame too faint for half float, the long exposure
    /// the precision exists for: the mean of a pile of faint additive squares
    /// lands on the sum the arithmetic predicts in single precision, and short
    /// of it in half float.
    @Test(.enabled(if: Snapshot.hasMetal))
    func aLongFaintExposureReachesItsSum() throws {
        let expected = 0.25 + 300.0 * 8 * 0.00005          // 0.37
        let half = centerLinear(of: try OllinApp.image(of: FaintPileSketch(precision: .float16), frame: 299))
        let single = centerLinear(of: try OllinApp.image(of: FaintPileSketch(precision: .float32), frame: 299))
        #expect(abs(single - expected) < 0.01, "single precision read \(single), expected \(expected)")
        #expect(expected - half > 0.05, "half float should fall well short of \(expected), read \(half)")
    }

    /// One pass that piles thousands of faint squares onto every pixel, each a
    /// share of linear 0.5: a single-precision pass lands on the half the
    /// arithmetic predicts at any count, and the half-float pass an accumulator
    /// has by default stops adding once the pixel holds about two thousand
    /// times what a square brings.
    ///
    /// Measured 2026-11-05 on an M2, one pass: half float read 0.491 at 100,
    /// 500, 1,000, and 2,000 squares, 0.125 at 5,000 (it stopped at 1,250 times
    /// a square, so 3,750 of them left nothing), and 0.063 at 16,000 (2,000
    /// times, 14,000 lost); single precision read 0.503 at every count. Where
    /// half float stops depends on how the GPU's blend rounds, so the half-float
    /// side is held only to falling well short. On a GPU that cannot multisample
    /// a single-precision layer the pass stays half float, and reads as it.
    @Test(.enabled(if: Snapshot.hasMetal), arguments: [2_000, 5_000, 16_000])
    func aPassOfFaintInkKeepsEveryShapeInSinglePrecision(shapes: Int) throws {
        let half = centerLinear(of: try OllinApp.image(of: InkPileSketch(precision: .float16, shapes: shapes), frame: 0))
        let sketch = InkPileSketch(precision: .float32, shapes: shapes)
        let single = centerLinear(of: try OllinApp.image(of: sketch, frame: 0))
        #expect(sketch.ink.precision == .float32)
        if shapes <= 2_000 {
            #expect(abs(half - 0.5) < 0.03, "\(shapes) squares are within half float's reach, read \(half)")
        } else {
            #expect(0.5 - half > 0.2, "\(shapes) squares in half float should fall well short of 0.5, read \(half)")
        }
        if MTLCreateSystemDefaultDevice()?.supports32BitMSAA == true {
            #expect(abs(single - 0.5) < 0.01, "\(shapes) squares in single precision read \(single), expected 0.5")
        } else {
            #expect(single == half, "with no single-precision multisampling the pass read \(single), half float \(half)")
        }
    }

    /// A single-precision pass on a GPU that cannot multisample that format is
    /// the half-float pass, to the byte, and on one that can it is not. The
    /// renderer is told which it is, on a renderer of the test's own.
    @Test(.enabled(if: Snapshot.hasMetal))
    func aSinglePrecisionPassStaysHalfFloatWhereTheGPUCannotMultisampleIt() throws {
        func image(_ precision: LayerPrecision, multisamples: Bool) throws -> CGImage {
            let sketch = InkPileSketch(precision: precision, shapes: 5_000)
            let renderer = try OllinApp.headlessRenderer(for: sketch)
            renderer.multisamplesSinglePrecision = multisamples
            OllinApp.isRenderingHeadless = true
            defer { OllinApp.isRenderingHeadless = false }
            return try #require(try OllinApp.renderImage(of: sketch, frame: 0, fps: 60, renderer: renderer))
        }
        let held = try image(.float32, multisamples: false)
        let half = try image(.float16, multisamples: false)
        let difference = try #require(imageDifference(held, half))
        #expect(difference.max == 0, "the held pass differs from the half-float one by \(difference.max)")
        #expect(0.5 - centerLinear(of: held) > 0.2, "the held pass read \(centerLinear(of: held))")
    }

    /// The develop filter prints the reference recipe: exposure, Reinhard, then the
    /// ground added as a display value.
    @Test(.enabled(if: Snapshot.hasMetal))
    func developPrintsTheRecipe() throws {
        let sketch = DevelopSketch()
        let image = try OllinApp.image(of: sketch, frame: 0)
        // Linear 0.5 × exposure 2 = 1 → 1 / (1 + 1) = 0.5, plus a 0.1 ground → 0.6 display.
        let byte = centerByte(of: image)
        #expect(abs(Double(byte) - 0.6 * 255) <= 2, "printed \(byte)")
    }

    /// A kernel projecting through the packed camera lands where the sketch's own
    /// `project(_:)` puts the point, through the multi-buffer dispatch.
    @Test(.enabled(if: Snapshot.hasMetal))
    func kernelProjectsLikeTheSketch() throws {
        let sketch = ProjectionSketch()
        _ = try OllinApp.image(of: sketch, frame: 0)
        let particles = try #require(sketch.out.snapshot())
        for i in sketch.points.indices {
            let expected = try #require(sketch.expected[i])
            let got = particles[i].position
            #expect(abs(Double(got.x) - expected.x) < 0.05 && abs(Double(got.y) - expected.y) < 0.05,
                    "point \(i): kernel \(got) vs sketch \(expected)")
        }
        // A point behind the camera is marked dead (size 0), not drawn somewhere.
        #expect(particles[sketch.points.count].size == 0)
    }

    /// `ballSample` is uniform over the ball: every draw inside it, a mean radius of
    /// three quarters, an eighth of the draws inside the half-radius ball, and no
    /// bias in any axis.
    @Test(.enabled(if: Snapshot.hasMetal))
    func ballSampleIsUniform() throws {
        let sketch = BallSampleSketch()
        _ = try OllinApp.image(of: sketch, frame: 0)
        let samples = try #require(sketch.out.snapshot())
        let radii = samples.map { Double(simd_length(SIMD3($0.x, $0.y, $0.z))) }
        #expect(radii.allSatisfy { $0 <= 1.0001 })
        let meanRadius = radii.reduce(0, +) / Double(radii.count)
        #expect(abs(meanRadius - 0.75) < 0.02, "mean radius \(meanRadius)")
        let inner = Double(radii.filter { $0 < 0.5 }.count) / Double(radii.count)
        #expect(abs(inner - 0.125) < 0.02, "inside the half ball \(inner)")
        let mean = samples.reduce(SIMD3<Double>.zero) { $0 + SIMD3(Double($1.x), Double($1.y), Double($1.z)) }
            / Double(samples.count)
        #expect(abs(mean.x) < 0.03 && abs(mean.y) < 0.03 && abs(mean.z) < 0.03, "centroid \(mean)")
    }

    /// A line spray converges: a still scene through a still camera reads the same
    /// after twelve frames as after two, the pass count climbs, and moving the lens
    /// restarts it.
    @Test(.enabled(if: Snapshot.hasMetal))
    func lineSprayConvergesAndResets() throws {
        let sketch = SpraySketch()
        let early = try OllinApp.image(of: sketch, frame: 1)
        #expect(sketch.spray.passes == 2 * sketch.spray.passesPerFrame)
        let earlyMean = meanLinear(of: early)
        #expect(earlyMean > 0.001, "the spray should have drawn something: \(earlyMean)")

        let late = SpraySketch()
        let lateImage = try OllinApp.image(of: late, frame: 11)
        #expect(late.spray.passes == 12 * late.spray.passesPerFrame)
        let lateMean = meanLinear(of: lateImage)
        #expect(abs(lateMean - earlyMean) / earlyMean < 0.1, "mean drifted: \(earlyMean) → \(lateMean)")

        // Six draws, the lens moved from the fourth on: the fourth, fifth, and
        // sixth are all the average holds.
        let moved = SpraySketch()
        moved.refocusAtFrame = 4
        _ = try OllinApp.image(of: moved, frame: 5)
        #expect(moved.spray.passes == 3 * moved.spray.passesPerFrame, "a lens change restarts the average")
    }

    @Test func sprayQuadPointCounts() {
        let quads = [
            SprayQuad(corner: .zero, edge1: Vector3(1, 0, 0), edge2: Vector3(0, 1, 0)),      // area 1
            SprayQuad(corner: .zero, edge1: Vector3(2, 0, 0), edge2: Vector3(0, 2, 0)),      // area 4
            SprayQuad(corner: .zero, edge1: Vector3(1, 0, 0), edge2: Vector3(0, 1, 0), weight: 3),
            SprayQuad(corner: .zero, edge1: Vector3(1, 0, 0), edge2: Vector3(2, 0, 0)),      // parallel: no area
        ]
        #expect(quads.map(\.area) == [1, 4, 1, 0])
        #expect(LineSpray.quadPointCounts(for: quads, sampling: .perLine(25)) == [25, 25, 25, 25])
        // Weighted areas 1, 4, 3, 0 over a hundred points: 12, 50, 37, and one.
        #expect(LineSpray.quadPointCounts(for: quads, sampling: .byLength(pointsPerPass: 100)) == [12, 50, 37, 1])

        // A dark quad takes no points and no share; a weight is a share of n.
        let dark = SprayQuad(corner: .zero, edge1: Vector3(5, 0, 0), edge2: Vector3(0, 5, 0), light: .zero)
        let half = SprayQuad(corner: .zero, edge1: Vector3(1, 0, 0), edge2: Vector3(0, 1, 0), weight: 0.5)
        #expect(LineSpray.quadPointCounts(for: [dark, half, quads[1]], sampling: .perLine(25)) == [0, 13, 25])
        #expect(LineSpray.quadPointCounts(for: [quads[0], dark, quads[1]], sampling: .byLength(pointsPerPass: 100))
                == [20, 0, 80])
        let records = LineSpray.quadRecords(for: [dark, half], counts: [0, 13], sampling: .perLine(25))
        #expect(records.count == 2 && records[0].edge1.w == 13 && records[1].edge1.w == 0,
                "the lit quad leads with its count, the dark one leaves only padding")
    }

    @Test func sprayQuadLightAndToneAreOneNumber() {
        let corner = Vector3(0, 0, 0), e1 = Vector3(1, 0, 0), e2 = Vector3(0, 1, 0)
        let named = SprayQuad(corner: corner, edge1: e1, edge2: e2, color: .white, intensity: 0.4)
        let given = SprayQuad(corner: corner, edge1: e1, edge2: e2, light: SIMD3(repeating: 0.4))
        #expect(named == given, "a tone times a brightness is the light it stands for")
        #expect(SprayQuad(corner: corner, edge1: e1, edge2: e2).light == SIMD3(repeating: 1))
        #expect(SprayQuad(corner: corner, edge1: e1, edge2: e2).pictureBounds == nil)
    }

    /// A quad's light is the whole quad's, however many points draw it and
    /// whatever its area, which is the line's rule one dimension up.
    @Test func aQuadsLightIsSpreadOverItsOwnPoints() {
        let small = SprayQuad(corner: .zero, edge1: Vector3(1, 0, 0), edge2: Vector3(0, 1, 0),
                              light: SIMD3(repeating: 2))
        let large = SprayQuad(corner: .zero, edge1: Vector3(10, 0, 0), edge2: Vector3(0, 10, 0),
                              light: SIMD3(repeating: 2))
        let sampling = LineSpray.Sampling.byLength(pointsPerPass: 1010)
        let counts = LineSpray.quadPointCounts(for: [small, large], sampling: sampling)
        let records = LineSpray.quadRecords(for: [small, large], counts: counts, sampling: sampling)
        for (record, count) in zip(records, counts) {
            #expect(abs(Double(record.corner.w) - 1 / Double(count)) < 1e-6,
                    "each point carries one \(count)th of its quad's light")
            // What a pass deposits is the share times the count: the light itself,
            // the same for a quad of one square unit and one of a hundred.
            #expect(abs(Double(record.light.x) * Double(record.corner.w) * Double(count) - 2) < 1e-5)
        }
    }

    @Test func aQuadCarriesThePatchOfThePictureItReads() {
        let plain = SprayQuad(corner: .zero, edge1: Vector3(1, 0, 0), edge2: Vector3(0, 1, 0))
        let read = SprayQuad(corner: .zero, edge1: Vector3(1, 0, 0), edge2: Vector3(0, 1, 0),
                             pictureBounds: Rectangle(x: 0.25, y: 0.5, width: 0.25, height: 0.5))
        let records = LineSpray.quadRecords(for: [plain, read], counts: [1, 1], sampling: .perLine(1))
        #expect(records[0].texture.z == 0 && records[0].texture.w == 0,
                "a patch of no size is what tells the kernel to read no picture")
        #expect(records[1].texture == SIMD4<Float>(0.25, 0.5, 0.25, 0.5))
    }

    /// The surfaces reach the GPU through their own kernel and land in the same
    /// picture as the lines: a scene of quads alone draws light, and the two
    /// together draw more of it than either does by itself.
    @Test(.enabled(if: Snapshot.hasMetal))
    func quadsAndLinesScatterIntoOnePicture() throws {
        func ink(lines: Bool, quads: Bool) throws -> Double {
            let sketch = QuadSpraySketch()
            sketch.wantsLines = lines
            sketch.wantsQuads = quads
            let image = try OllinApp.image(of: sketch, frame: 3)
            return linearSum(of: image)
        }
        let linesOnly = try ink(lines: true, quads: false)
        let quadsOnly = try ink(lines: false, quads: true)
        let both = try ink(lines: true, quads: true)

        #expect(quadsOnly > 0, "a scene of surfaces alone draws light")
        #expect(linesOnly > 0)
        #expect(both > linesOnly, "the surfaces add to the wires rather than replacing them")
        // One accumulator, one pass count, one picture: what the two draw
        // together is what they draw apart, added. The slack is the print's,
        // since the sum is read after the curve rather than before it.
        #expect(abs(both - (linesOnly + quadsOnly)) < (linesOnly + quadsOnly) * 0.1,
                "lines \(linesOnly) and quads \(quadsOnly) should add to about \(both)")
    }

    @Test func apertureReadsAsItsShape() {
        #expect(Aperture.round.bladeCount == 0)
        #expect(Aperture.blades(6).bladeCount == 6)
        #expect(Aperture.blades(6).rotation == 0)
        #expect(Aperture.blades(count: 5, rotation: 0.3).rotation == 0.3)
        // Under three there is no shape to scatter in, so it reads round.
        #expect(Aperture.blades(2).bladeCount == 0)
        #expect(Aperture.blades(0).bladeCount == 0)
        #expect(Aperture.round.picture == nil && Aperture.blades(6).picture == nil)
        #expect(Bokeh(focalDistance: 8).aperture == .round, "a lens is round unless told otherwise")
        #expect(Aperture.blades(6) == Aperture.blades(count: 6, rotation: 0))
        #expect(Aperture.blades(6) != Aperture.blades(7))
        #expect(Aperture.blades(6) != .round)
    }

    /// A drawn or loaded aperture is the same aperture only while it is the
    /// same picture, which is what a lens compares to know it changed.
    @Test func anApertureIsThePictureItWasGiven() throws {
        let one = try #require(Image(width: 4, height: 4, premultipliedRGBA: [UInt8](repeating: 255, count: 64)))
        let two = try #require(Image(width: 4, height: 4, premultipliedRGBA: [UInt8](repeating: 255, count: 64)))
        #expect(Aperture.picture(one) == Aperture.picture(one))
        #expect(Aperture.picture(one) != Aperture.picture(two), "same pixels, different picture")
        #expect(Aperture.picture(one) != .round)
        #expect(Aperture.picture(one).bladeCount == 0, "a mask is not described by a blade count")
        #expect(Aperture.picture(one).picture === one)
    }

    /// The round aperture is the scatter every picture was made with before
    /// there was a choice, so a lens that does not ask for a shape has to draw
    /// exactly what it drew before. This is the invariant that lets the aperture ship
    /// without moving a single committed image.
    @Test(.enabled(if: Snapshot.hasMetal))
    func theRoundApertureDrawsWhatItAlwaysDrew() throws {
        let plain = try OllinApp.image(of: MovingSpraySketch(), frame: 3)
        let asked = MovingSpraySketch()
        asked.aperture = .round
        let same = try OllinApp.image(of: asked, frame: 3)
        #expect(pixelsEqual(plain, same), "asking for round must draw what asking for nothing draws")
    }

    /// An aperture moves where a sample lands, never how much light it
    /// carries: every sample deposits its line's share whatever hole it went
    /// through, so a hexagon, a triangle and the round ball print the same
    /// total light, the dot's 3 in each channel. Read from the mean itself,
    /// drawn as it is rather than printed: a print's 8-bit steps cost a shape
    /// that spreads into a faint rim a few percent the round ball keeps.
    @Test(.enabled(if: Snapshot.hasMetal))
    func theApertureShapesTheLightWithoutChangingIt() throws {
        func ink(_ aperture: Aperture) throws -> Double {
            let sketch = AperturePointSketch()
            sketch.aperture = aperture
            sketch.drawsTheMean = true
            let d = pixels(of: try OllinApp.image(of: sketch, frame: 6))
            return (0 ..< d.count).reduce(0) { $1 % 4 == 3 ? $0 : $0 + linear(d[$1]) }
        }
        for aperture in [Aperture.round, .blades(6), .blades(3)] {
            let light = try ink(aperture)
            #expect(abs(light / 9 - 1) < 0.02, "\(aperture) carried \(light / 9) of the dot's light")
        }
    }

    /// The blades draw their own shape, and turning them turns it. A triangle
    /// is lopsided left to right; half a turn of its step mirrors it, and a
    /// whole step is the same iris again. The round ball leans neither way.
    @Test(.enabled(if: Snapshot.hasMetal))
    func theBladesDrawTheirShapeAndTurnWithIt() throws {
        func lean(_ aperture: Aperture) throws -> Double {
            let sketch = AperturePointSketch()
            sketch.aperture = aperture
            return horizontalLean(of: try OllinApp.image(of: sketch, frame: 6))
        }
        let round = try lean(.round)
        let straight = try lean(.blades(3))
        let mirrored = try lean(.blades(count: 3, rotation: .pi / 3))
        let wholeStep = try lean(.blades(count: 3, rotation: 2 * .pi / 3))

        #expect(abs(round) < 0.15, "a ball is symmetric either way: \(round)")
        #expect(abs(straight) > 0.3, "a triangle leans: \(straight)")
        #expect(straight * mirrored < 0, "half a step mirrors it: \(straight) against \(mirrored)")
        #expect(abs(wholeStep - straight) < abs(straight) * 0.35,
                "a whole step is the same iris: \(wholeStep) against \(straight)")
    }

    /// An aperture drawn or loaded is a mask the lens reads across its hole:
    /// where the picture is dark, no light passes. This is the tier that
    /// covers an iris a sketch drew into a render target and a photographed
    /// one alike, since both arrive as an `Image`.
    @Test(.enabled(if: Snapshot.hasMetal))
    func aDrawnApertureLetsLightThroughWhereItIsOpen() throws {
        let side = 32
        /// A mask filled on one side, dark on the other, or filled throughout.
        func mask(open: (Int) -> Bool) throws -> Image {
            var bytes = [UInt8](repeating: 0, count: side * side * 4)
            for y in 0 ..< side {
                for x in 0 ..< side where open(x) {
                    let i = (y * side + x) * 4
                    bytes[i] = 255; bytes[i + 1] = 255; bytes[i + 2] = 255; bytes[i + 3] = 255
                }
            }
            return try #require(Image(width: side, height: side, premultipliedRGBA: bytes))
        }
        func ink(_ aperture: Aperture) throws -> Double {
            let sketch = AperturePointSketch()
            sketch.aperture = aperture
            sketch.printExposure = 1.2
            return printedLight(of: try OllinApp.image(of: sketch, frame: 6), exposure: 1.2)
        }
        func lean(_ aperture: Aperture) throws -> Double {
            let sketch = AperturePointSketch()
            sketch.aperture = aperture
            return horizontalLean(of: try OllinApp.image(of: sketch, frame: 6))
        }

        // A hole stopped all the way down passes nothing, which is also what
        // the canvas reads with no light on it at all: the print's own floor.
        let shut = try ink(.picture(try mask { _ in false }))
        let wideOpen = try ink(.picture(try mask { _ in true }))
        let half = try ink(.picture(try mask { $0 >= side / 2 }))
        #expect(wideOpen > shut, "an open hole passes light and a shut one does not")

        // Measured above that floor, a hole open on half its width passes half
        // the light, which is the mask being read per sample rather than once.
        let openLight = wideOpen - shut, halfLight = half - shut
        #expect(abs(halfLight / openLight - 0.5) < 0.08,
                "half a hole passes \(halfLight / openLight) of what the whole one does")

        // And it throws that light to the side it is open on: the mark's own
        // center moves that way, which is what says the picture is read at the
        // spot the sample took rather than merely thinning it everywhere.
        func center(_ aperture: Aperture) throws -> Double {
            let sketch = AperturePointSketch()
            sketch.aperture = aperture
            return centroidX(of: try OllinApp.image(of: sketch, frame: 6))
        }
        let openRight = try center(.picture(try mask { $0 >= side / 2 }))
        let openLeft = try center(.picture(try mask { $0 < side / 2 }))
        let openWide = try center(.picture(try mask { _ in true }))
        #expect(openRight > openWide + 1, "open on the right: \(openRight) against \(openWide)")
        #expect(openLeft < openWide - 1, "open on the left: \(openLeft) against \(openWide)")
    }

    /// A moving scene: `setLines` every frame with the same lines leaves the
    /// average alone (a settled export converges), moved lines restart it and
    /// reach the GPU (the light's centroid follows them), and while the point
    /// counts hold the point table is kept and the records ride a ring of one
    /// more than `maxFramesInFlight` buffers rather than a fresh one per frame.
    @Test(.enabled(if: Snapshot.hasMetal))
    func setLinesEveryFrameKeepsOrRestartsTheAverageAsTheLinesAsk() throws {
        let still = MovingSpraySketch()
        still.shift = { _ in 0 }
        _ = try OllinApp.image(of: still, frame: 5)
        #expect(still.spray.passes == 6 * still.spray.passesPerFrame, "the same lines again keep the average")
        #expect(still.spray.ringDepth == 1, "nothing was rewritten")

        let moving = MovingSpraySketch()
        moving.shift = { frame in Double(frame) * 0.2 }
        let image = try OllinApp.image(of: moving, frame: 5)
        #expect(moving.spray.passes == moving.spray.passesPerFrame, "moved lines restart the average")
        // One buffer more than the frames the GPU can hold: the records are
        // written while a frame is recorded, which on a path that waits for a
        // slot is before the oldest of those frames has finished reading its own.
        #expect(moving.spray.ringDepth == MetalRenderer.maxFramesInFlight + 1,
                "the records ride a ring: \(moving.spray.ringDepth) buffers")
        #expect(moving.spray.pointTable == nil, "per-line sampling keeps no point table at all")
        // The sixth frame's lines sit 1.0 unit to the right of the still scene's,
        // about 14 px through this camera and still on the canvas, so the light's
        // centroid has moved that far: the rewrite reached the GPU. A slot the
        // write never reached would still hold a frame from three draws back, at
        // most 0.4 units (6 px), which is why the bar sits at 10 and not merely
        // above zero.
        let stillImage = try OllinApp.image(of: MovingSpraySketch(), frame: 5)
        let movedX = centroidX(of: image), stillX = centroidX(of: stillImage)
        #expect(movedX > stillX + 10, "centroid moved from \(stillX) to \(movedX)")

        // Under length sampling, lines that change their shares rebuild the table.
        let stretching = MovingSpraySketch()
        stretching.sampling = .byLength(pointsPerPass: 2000)
        stretching.stretch = { frame in 1 + Double(frame) * 0.5 }
        _ = try OllinApp.image(of: stretching, frame: 2)
        #expect(stretching.spray.pointTable !== stretching.tableAtFirstDraw, "changed shares rebuild the point table")
        // The particles are another matter. Shares that move change the total by
        // a point or two every frame, and the buffer all of them land in is kept
        // through that: made again for each new total, a few million points are
        // hundreds of megabytes a frame.
        #expect(stretching.totalsSeen.count > 1, "the total moved: \(stretching.totalsSeen.sorted())")
        #expect(stretching.spray.particleStore === stretching.storeAtFirstDraw,
                "the particles are kept while the total drifts")
    }

    /// Room for the particles is a little more than was asked for, in whole
    /// blocks, so a total that drifts stays inside it, and it is handed back only
    /// when a scene has shrunk to under a quarter of it.
    @Test func sprayParticlesAreGivenRoomToDrift() {
        for count in [1, 2400, 4096, 65_537, 6_000_000] {
            let room = LineSpray.particleCapacity(for: count)
            #expect(room >= count + count / 16, "\(count) points get \(room)")
            #expect(room % 4096 == 0)
            #expect(room <= count + count / 16 + 4096, "and no more than a block over: \(room)")
            // What the same scene asks for a frame later, a little more or less,
            // fits in what it already has.
            #expect(LineSpray.particleCapacity(for: count - count / 64) * 4 > room)
            #expect(count + count / 64 <= room)
        }
    }

    /// `exportSettle` draws a written frame several times with the clock held: a
    /// still counts N passes for its frame (and one for each run-up frame), the
    /// mean stays the mean, and a sequence settles every written frame.
    @Test(.enabled(if: Snapshot.hasMetal))
    func settledExportsDrawEachWrittenFrameSeveralTimes() throws {
        OllinApp.exportSettle = 6
        defer { OllinApp.exportSettle = 1 }

        let still = AccumulatorSketch()
        let image = try OllinApp.image(of: still, frame: 0)
        #expect(still.light.passes == 6, "one advance plus five held draws")
        #expect(abs(centerLinear(of: image) - 0.2) < 0.02, "the mean is still the mean")

        let later = AccumulatorSketch()
        _ = try OllinApp.image(of: later, frame: 2)
        #expect(later.light.passes == 8, "two run-up frames drawn once, the captured one six times")
        #expect(later.frameCount == 8)
        #expect(abs(later.time - 2.0 / 60) < 1e-9, "the clock held at the captured frame")

        let sequence = AccumulatorSketch()
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("ollin-settle-\(UUID().uuidString)").path
        defer { try? FileManager.default.removeItem(atPath: directory) }
        try OllinApp.exportSequence(sequence, to: directory, frames: 2, fps: 60)
        #expect(sequence.light.passes == 12, "every written frame settles")
        let written = (try? FileManager.default.contentsOfDirectory(atPath: directory))?
            .filter { $0.hasSuffix(".png") }.count
        #expect(written == 2)
    }

    // MARK: What a spray is handed

    /// An opening or a picture the sketch draws this frame is read this frame:
    /// the first draw already carries the light a loaded picture of the same
    /// pixels gives, where a scatter that ran after its own points were drawn
    /// showed nothing for two draws.
    @Test(.enabled(if: Snapshot.hasMetal), arguments: [0, 1])
    func aDrawnOpeningAndADrawnPictureAreReadTheFrameTheyAreDrawn(frame: Int) throws {
        func light(_ input: DrawnInputSpraySketch.Input) throws -> Double {
            let sketch = DrawnInputSpraySketch()
            sketch.input = input
            return printedLight(of: try OllinApp.image(of: sketch, frame: frame), exposure: 1.2)
        }
        let loaded = try light(.loadedOpening)
        let drawn = try light(.drawnOpening)
        #expect(loaded > 0.1, "the loaded opening passes light: \(loaded)")
        #expect(abs(drawn / loaded - 1) < 0.05, "a drawn opening passed \(drawn / loaded) of a loaded one's light")

        let plain = try light(.plainQuad)
        let pictured = try light(.drawnPicture)
        #expect(plain > 0.1, "the quad carries light: \(plain)")
        #expect(abs(pictured / plain - 1) < 0.05, "a drawn white picture left \(pictured / plain) of the quad's light")
    }

    /// A layer's `image` is a new value every time it is read, and it is the
    /// same picture every time: a sketch that names its drawn opening or its
    /// drawn picture again each frame keeps its average.
    @Test(.enabled(if: Snapshot.hasMetal),
          arguments: [DrawnInputSpraySketch.Input.drawnOpening, .drawnPicture])
    func aLayerAskedForAgainEachFrameIsTheSamePicture(input: DrawnInputSpraySketch.Input) throws {
        let sketch = DrawnInputSpraySketch()
        sketch.input = input
        sketch.asksAgainEachFrame = true
        _ = try OllinApp.image(of: sketch, frame: 5)
        #expect(sketch.spray.passes == 6 * sketch.spray.passesPerFrame,
                "six draws left \(sketch.spray.passes) passes")
    }

    /// The same rule as a value: two reads of one layer are one aperture, and
    /// two layers are two.
    @Test func twoReadsOfOneLayerAreOneAperture() {
        let one = RenderTarget(width: 4, height: 4, scale: 1, drawer: nil)
        let two = RenderTarget(width: 4, height: 4, scale: 1, drawer: nil)
        #expect(Aperture.picture(one.image) == Aperture.picture(one.image))
        #expect(Aperture.picture(one.image) != Aperture.picture(two.image))
    }

    /// A picture whose pixels are written after it was handed over is a new
    /// picture: the average restarts on the draw that sees the edit.
    @Test(.enabled(if: Snapshot.hasMetal),
          arguments: [DrawnInputSpraySketch.Input.loadedOpening, .loadedPicture])
    func aPictureEditedInPlaceRestartsTheAverage(input: DrawnInputSpraySketch.Input) throws {
        let sketch = DrawnInputSpraySketch()
        sketch.input = input
        sketch.editsAtFrame = 5
        _ = try OllinApp.image(of: sketch, frame: 5)
        #expect(sketch.spray.passes == 2 * sketch.spray.passesPerFrame,
                "an edit on the fifth of six draws left \(sketch.spray.passes) passes")
    }

    /// A scene handed over with nothing in it develops dark and counts its
    /// passes, as a scene whose pieces all went dark does, rather than holding
    /// the last picture it had.
    @Test(.enabled(if: Snapshot.hasMetal))
    func aSprayEmptiedOfItsSceneDevelopsDark() throws {
        let sketch = SpraySketch()
        sketch.emptyFrom = 4
        let after = try OllinApp.image(of: sketch, frame: 6)
        #expect(pixels(of: after).enumerated().allSatisfy { $0.offset % 4 == 3 || $0.element <= 1 },
                "the emptied scene still shows light")
        #expect(sketch.spray.passes == 4 * sketch.spray.passesPerFrame, "the empty frames still add their passes")
    }

    /// A quad that names a patch while the spray has no picture stands on its
    /// own light, which is what a quad naming no patch does.
    @Test(.enabled(if: Snapshot.hasMetal))
    func aQuadNamingAPatchOfNoPictureStandsOnItsLight() throws {
        func light(_ input: DrawnInputSpraySketch.Input) throws -> Double {
            let sketch = DrawnInputSpraySketch()
            sketch.input = input
            return printedLight(of: try OllinApp.image(of: sketch, frame: 3), exposure: 1.2)
        }
        let plain = try light(.plainQuad)
        let patched = try light(.missingPicture)
        #expect(plain > 0.1)
        #expect(abs(patched / plain - 1) < 0.03, "a patch of no picture left \(patched / plain) of the quad's light")
    }

    /// A value set after the fact is held to the same range the initializer
    /// holds it to, so nothing that is not a number, and nothing negative,
    /// reaches a count or the GPU.
    @Test func valuesSetAfterTheFactAreHeldLikeTheOnesGivenAtTheStart() {
        var lens = Bokeh(focalDistance: 5)
        lens.strength = -1
        lens.minSize = .nan
        lens.attenuation = .infinity
        lens.power = -.infinity
        lens.focalDistance = -3
        #expect(lens == Bokeh(focalDistance: 0, strength: 0, minSize: 0, power: 0, attenuation: 0))
        #expect(Bokeh(focalDistance: .infinity, strength: .nan).focalDistance == 0)

        var line = SprayLine(from: .zero, to: Vector3(1, 0, 0))
        line.weight = -5
        #expect(line.weight == 0)
        line.weight = .nan
        #expect(line.weight == 0)
        var quad = SprayQuad(corner: .zero, edge1: Vector3(1, 0, 0), edge2: Vector3(0, 1, 0))
        quad.weight = -.infinity
        #expect(quad.weight == 0)

        // A pass of 100 points shared by length between a line of weight 1 and
        // one whose weight was set below zero stays a pass of about 100.
        var faint = SprayLine(from: .zero, to: Vector3(1, 0, 0))
        faint.weight = -5
        let counts = LineSpray.pointCounts(for: [SprayLine(from: .zero, to: Vector3(1, 0, 0)), faint],
                                           sampling: .byLength(pointsPerPass: 100))
        #expect(counts == [100, 1], "the counts were \(counts)")

        let spray = LineSpray(lines: [], sampling: .perLine(10), passesPerFrame: 0, bokeh: lens,
                              accumulator: Accumulator(width: 8, height: 8, scale: 1, drawer: nil))
        #expect(spray.passesPerFrame == 1)
        spray.passesPerFrame = -4
        #expect(spray.passesPerFrame == 1)
        for size in [0, -2, Double.nan, .infinity] {
            spray.pointSize = size
            #expect(spray.pointSize.isFinite && spray.pointSize > 0, "a point size of \(size) was kept as \(spray.pointSize)")
        }
        spray.pointSize = 2.5
        #expect(spray.pointSize == 2.5)
    }

    /// A block that names no passes still counts as one: its light joins the
    /// sum, so the mean has to divide by it.
    @Test func aBlockOfNoPassesCountsAsOne() {
        let drawer = Drawer()
        drawer.beginFrame()
        let light = Accumulator(width: 8, height: 8, scale: 1, drawer: drawer)
        drawer.withAccumulator(light, passes: 0) {}
        #expect(light.passes == 1)
        drawer.withAccumulator(light, passes: -3) {}
        #expect(light.passes == 2)
    }

    /// The camera's own iris is the canvas blur's, and the spray never reads
    /// it: changing it leaves the average alone.
    @Test(.enabled(if: Snapshot.hasMetal))
    func theCamerasOwnIrisDoesNotRestartTheSpray() throws {
        let sketch = SpraySketch()
        sketch.turnsTheCamerasOwnIris = true
        _ = try OllinApp.image(of: sketch, frame: 5)
        #expect(sketch.spray.passes == 6 * sketch.spray.passesPerFrame,
                "six draws left \(sketch.spray.passes) passes")
    }

    /// A spray is drawn once a frame. A second call in the same frame draws
    /// nothing, counts nothing, and says so once.
    @Test(.enabled(if: Snapshot.hasMetal))
    func aSprayDrawnTwiceInAFrameDrawsOnce() throws {
        let sketch = SpraySketch()
        sketch.drawsTwice = true
        _ = try OllinApp.image(of: sketch, frame: 5)
        #expect(sketch.spray.passes == 6 * sketch.spray.passesPerFrame,
                "six frames left \(sketch.spray.passes) passes")
        #expect(sketch.drawer.drawerNotes.contains { $0.contains("drawLineSpray") && $0.contains("passesPerFrame") })
    }

    /// A spray drawn with no camera draws nothing, and says so once rather
    /// than leaving a black canvas with nothing to explain it.
    @Test(.enabled(if: Snapshot.hasMetal))
    func aSprayDrawnWithNoCameraSaysSo() throws {
        let sketch = SpraySketch()
        sketch.skipsCamera = true
        _ = try OllinApp.image(of: sketch, frame: 1)
        #expect(sketch.spray.passes == 0)
        #expect(sketch.drawer.drawerNotes.contains { $0.contains("drawLineSpray") && $0.contains("camera") })
    }

    /// `drawParticles(_:count:)` draws no more particles than the buffer holds.
    @Test func drawParticlesNeverDrawsPastItsBuffer() {
        let sketch = Sketch()
        sketch.drawer.beginFrame()
        let one = OllinParticle(position: .zero, velocity: .zero, color: SIMD4(repeating: 1),
                                size: 1, life: 1, seedA: 0, seedB: 0)
        let buffer = ComputeBuffer([one, one, one])
        sketch.drawParticles(buffer, count: 500)
        sketch.drawParticles(buffer, count: 2)
        sketch.drawParticles(buffer, count: -4)
        #expect(sketch.drawer.batches.map(\.particleCount) == [3, 2])
    }

    /// The counts a kernel reads travel as whole numbers: a pass past sixteen
    /// million points, and a first particle past that, arrive as they were
    /// given, where a `float` holds neither.
    @Test func aPassPastSixteenMillionPointsKeepsItsCount() {
        let past = 16_777_217
        let params = LineSpray.lensParams(
            camera: .perspective(eye: Vector3(0, 0, 8), target: .zero, fieldOfView: .pi / 4), aspect: 1,
            bokeh: Bokeh(focalDistance: 8), pointSize: 1, seed: 0, hasMask: false,
            perPass: past, slots: 25, first: past + 2)
        #expect(params.bytes.count == 128 + 4 * 16, "the camera, three rows of four floats, and the counts")
        let tail = Array(params.bytes.suffix(16))
        let counts = (0 ..< 4).map { i in
            tail.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: i * 4, as: UInt32.self) }
        }
        #expect(counts == [UInt32(past), 25, UInt32(past + 2), 0])
    }

    /// A frame that was drawn and never reached the GPU is not in the sum, so
    /// it is not in the count the mean divides by either.
    @Test func aFrameThatNeverReachedTheGPUIsNotCounted() {
        let drawer = Drawer()
        let light = Accumulator(width: 8, height: 8, scale: 1, drawer: drawer)
        drawer.beginFrame()
        drawer.withAccumulator(light, passes: 3) {}
        drawer.endFrame()
        #expect(light.passes == 3, "a frame's passes read right in the draw that added them")
        // Nothing encoded that frame. The next one starts from what the sum holds.
        drawer.beginFrame()
        drawer.withAccumulator(light, passes: 3) {}
        drawer.endFrame()
        #expect(light.passes == 3, "the frame that never drew was counted: \(light.passes)")
        // This one is encoded, so the frame after it adds to it.
        light.notePassesAdded()
        drawer.beginFrame()
        drawer.withAccumulator(light, passes: 3) {}
        drawer.endFrame()
        #expect(light.passes == 6)
    }

    /// A layer that draws the points a step writes is filled after the layers
    /// that step reads, with the step run just ahead of it. A step that reads
    /// the very layer its points are drawn into has no such order and stays
    /// after the layers, and a step that reads no layer changes nothing.
    @Test func aLayerDrawingAStepsPointsIsFilledAfterTheLayersTheStepReads() {
        let points = ComputeBuffer<OllinParticle>(count: 4)
        func step(reading layer: RenderTarget?) -> RecordedDispatch {
            RecordedDispatch(kernel: LineSpray.kernel, gridWidth: 4, gridHeight: 1,
                             textures: [layer.map { ImageComputeTexture($0.image) }],
                             buffers: [points], params: [])
        }

        // The step reads a filter's result, which is filled after every
        // accumulator unless something waits on it.
        let drawer = Drawer()
        drawer.beginFrame()
        let drawn = RenderTarget(width: 8, height: 8, scale: 1, drawer: drawer)
        let light = Accumulator(width: 8, height: 8, scale: 1, drawer: drawer)
        drawer.withTarget(drawn) {}
        let printed = drawn.filtered(.develop(exposure: 1, ground: .black))
        drawer.recordDispatch(step(reading: nil))
        drawer.recordDispatch(step(reading: printed))
        drawer.withAccumulator(light, passes: 1) { drawer.recordParticles(points, count: 4, style: .light) }
        let schedule = drawer.layerSchedule()
        let place = { (layer: RenderTarget) in schedule.order.firstIndex { $0 === layer } }
        #expect(schedule.computeAhead[ObjectIdentifier(light.writeLayer)] == [1],
                "the step that waits for the layer runs ahead of the one that draws its points")
        if let read = place(printed), let writes = place(light.writeLayer) {
            #expect(read < writes, "the layer the step reads is filled first")
        } else {
            Issue.record("the schedule left a layer out")
        }
        #expect(schedule.early.isEmpty)

        // A trail the particles follow: the step reads the layer its points
        // are drawn into.
        let looping = Drawer()
        looping.beginFrame()
        let trail = RenderTarget(width: 8, height: 8, scale: 1, drawer: looping)
        looping.recordDispatch(step(reading: trail))
        looping.withTarget(trail) { looping.recordParticles(points, count: 4) }
        #expect(looping.layerSchedule().computeAhead.isEmpty)
        #expect(looping.layerSchedule().early.isEmpty)

        // No step waits for a layer: nothing runs among the layer passes.
        let plain = Drawer()
        plain.beginFrame()
        let layer = RenderTarget(width: 8, height: 8, scale: 1, drawer: plain)
        plain.recordDispatch(step(reading: nil))
        plain.withTarget(layer) { plain.recordParticles(points, count: 4) }
        #expect(plain.layerSchedule().computeAhead.isEmpty)
    }

    /// A drawn opening and a drawn picture are read for what is in them: half
    /// white passes half the light, drawn or loaded, so a scatter that skipped
    /// the read would not pass for one that made it.
    @Test(.enabled(if: Snapshot.hasMetal))
    func aHalfOpenInputPassesHalfTheLightDrawnOrLoaded() throws {
        func light(_ input: DrawnInputSpraySketch.Input, halfOpen: Bool) throws -> Double {
            let sketch = DrawnInputSpraySketch()
            sketch.input = input
            sketch.halfOpen = halfOpen
            return printedLight(of: try OllinApp.image(of: sketch, frame: 1), exposure: 1.2)
        }
        let quad = try light(.plainQuad, halfOpen: false)
        for input in [DrawnInputSpraySketch.Input.drawnPicture, .loadedPicture] {
            let share = try light(input, halfOpen: true) / quad
            #expect(share > 0.4 && share < 0.6, "a half-white picture (\(input)) left \(share) of the quad's light")
        }
        let open = try light(.loadedOpening, halfOpen: false)
        for input in [DrawnInputSpraySketch.Input.drawnOpening, .loadedOpening] {
            let share = try light(input, halfOpen: true) / open
            #expect(share > 0.4 && share < 0.6, "a half-open opening (\(input)) passed \(share) of the light")
        }
    }

    /// A layer is what this frame drew into it. An opening drawn on the first
    /// draws and left alone after is empty from then on, as it is for anything
    /// else that reads it, and an empty opening passes no light.
    @Test(.enabled(if: Snapshot.hasMetal))
    func anOpeningNoBlockDrewThisFrameIsEmpty() throws {
        let sketch = DrawnInputSpraySketch()
        sketch.input = .drawnOpening
        sketch.drawsLayerThrough = 2
        let lit = try OllinApp.image(of: sketch, frame: 1)
        #expect(printedLight(of: lit, exposure: 1.2) > 0.1, "the drawn opening passes light")
        let left = DrawnInputSpraySketch()
        left.input = .drawnOpening
        left.drawsLayerThrough = 2
        left.resetsAtFrame = 3
        let dark = try OllinApp.image(of: left, frame: 4)
        #expect(printedLight(of: dark, exposure: 1.2) < 0.01, "an opening nothing drew this frame still passed light")
    }

    /// A step recorded after the draw of its points does not hold the draw
    /// back: the layer is filled after the steps recorded ahead of the draw,
    /// and the later step, which reads that very layer, follows the layers.
    @Test func aStepRecordedAfterTheDrawFollowsTheLayers() {
        let points = ComputeBuffer<OllinParticle>(count: 4)
        let other = ComputeBuffer<OllinParticle>(count: 4)
        let drawer = Drawer()
        drawer.beginFrame()
        let read = RenderTarget(width: 8, height: 8, scale: 1, drawer: drawer)
        let drawn = RenderTarget(width: 8, height: 8, scale: 1, drawer: drawer)
        drawer.withTarget(read) {}
        drawer.recordDispatch(RecordedDispatch(
            kernel: LineSpray.kernel, gridWidth: 4, gridHeight: 1,
            textures: [ImageComputeTexture(read.image)], buffers: [points], params: []))
        drawer.withTarget(drawn) { drawer.recordParticles(points, count: 4) }
        drawer.recordDispatch(RecordedDispatch(
            kernel: LineSpray.kernel, gridWidth: 4, gridHeight: 1,
            textures: [ImageComputeTexture(drawn.image)], buffers: [points, other], params: []))
        let schedule = drawer.layerSchedule()
        #expect(schedule.computeAhead[ObjectIdentifier(drawn)] == [0], "the first step runs ahead of the layer")
        #expect(schedule.early.isEmpty)
    }

    /// Only the steps a draw depends on run ahead of its layer: the step that
    /// wrote its points and each earlier one that binds something one of them
    /// binds, a buffer or a kernel's own texture. A step that shares nothing
    /// with them keeps its place after the layers, whatever it was recorded
    /// before.
    @Test func aStepThatSharesNothingKeepsItsPlace() {
        func step(reading layer: RenderTarget, textures: [ComputeTextureBindable?] = [],
                  buffers: [ComputeBindable?]) -> RecordedDispatch {
            RecordedDispatch(kernel: LineSpray.kernel, gridWidth: 4, gridHeight: 1,
                             textures: [ImageComputeTexture(layer.image)] + textures,
                             buffers: buffers, params: [])
        }
        let points = ComputeBuffer<OllinParticle>(count: 4)
        let apart = ComputeBuffer<OllinParticle>(count: 4)
        let helper = ComputeBuffer<OllinParticle>(count: 4)
        let drawer = Drawer()
        drawer.beginFrame()
        let read = RenderTarget(width: 8, height: 8, scale: 1, drawer: drawer)
        let drawn = RenderTarget(width: 8, height: 8, scale: 1, drawer: drawer)
        drawer.withTarget(read) {}
        drawer.recordDispatch(step(reading: read, buffers: [apart]))
        drawer.recordDispatch(step(reading: read, buffers: [helper]))
        drawer.recordDispatch(step(reading: read, buffers: [helper, points]))
        drawer.withTarget(drawn) { drawer.recordParticles(points, count: 4) }
        #expect(drawer.layerSchedule().computeAhead[ObjectIdentifier(drawn)] == [1, 2],
                "the step that shares nothing was taken ahead of the layer")

        // The same through a kernel's texture: one step writes it, and the
        // step that writes the points reads it as a picture.
        let field = ComputeTexture(width: 4, height: 4)
        let through = Drawer()
        through.beginFrame()
        let source = RenderTarget(width: 8, height: 8, scale: 1, drawer: through)
        let target = RenderTarget(width: 8, height: 8, scale: 1, drawer: through)
        through.withTarget(source) {}
        through.recordDispatch(step(reading: source, buffers: [apart]))
        through.recordDispatch(step(reading: source, textures: [field], buffers: []))
        through.recordDispatch(step(reading: source, textures: [ImageComputeTexture(field.image)],
                                    buffers: [points]))
        through.withTarget(target) { through.recordParticles(points, count: 4) }
        #expect(through.layerSchedule().computeAhead[ObjectIdentifier(target)] == [1, 2],
                "the step that wrote the texture did not come with the one that reads it")
    }

    /// A live texture a sketch wrapped as a picture is storage a kernel of its
    /// own may write, so two steps that bind it keep their order as well.
    @Test(.enabled(if: Snapshot.hasMetal))
    func twoStepsOnOneLiveTextureKeepTheirOrder() throws {
        let device = try #require(MTLCreateSystemDefaultDevice())
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba16Float, width: 4, height: 4,
                                                                  mipmapped: false)
        let points = ComputeBuffer<OllinParticle>(count: 4)
        let apart = ComputeBuffer<OllinParticle>(count: 4)
        // A texture a shader can write, and one whose use was never declared,
        // which reports every use and so may be written as well.
        let writable: [MTLTextureUsage] = [[.shaderRead, .shaderWrite], .unknown]
        for usage in writable {
            descriptor.usage = usage
            let live = try #require(device.makeTexture(descriptor: descriptor))
            let drawer = Drawer()
            drawer.beginFrame()
            let read = RenderTarget(width: 8, height: 8, scale: 1, drawer: drawer)
            let drawn = RenderTarget(width: 8, height: 8, scale: 1, drawer: drawer)
            drawer.withTarget(read) {}
            func step(_ textures: [ComputeTextureBindable?], _ buffers: [ComputeBindable?]) -> RecordedDispatch {
                RecordedDispatch(kernel: LineSpray.kernel, gridWidth: 4, gridHeight: 1,
                                 textures: [ImageComputeTexture(read.image)] + textures, buffers: buffers, params: [])
            }
            drawer.recordDispatch(step([], [apart]))
            drawer.recordDispatch(step([ImageComputeTexture(Image(texture: live))], []))
            drawer.recordDispatch(step([ImageComputeTexture(Image(texture: live))], [points]))
            drawer.withTarget(drawn) { drawer.recordParticles(points, count: 4) }
            #expect(drawer.layerSchedule().computeAhead[ObjectIdentifier(drawn)] == [1, 2],
                    "two steps on one live texture of usage \(usage.rawValue) lost their order")
        }

        // A live texture that is only read (a video feed) is nothing a kernel
        // wrote, so the two steps that read it are in no order.
        descriptor.usage = [.shaderRead]
        let feed = try #require(device.makeTexture(descriptor: descriptor))
        let reading = Drawer()
        reading.beginFrame()
        let source = RenderTarget(width: 8, height: 8, scale: 1, drawer: reading)
        let target = RenderTarget(width: 8, height: 8, scale: 1, drawer: reading)
        reading.withTarget(source) {}
        func reader(_ buffers: [ComputeBindable?]) -> RecordedDispatch {
            RecordedDispatch(kernel: LineSpray.kernel, gridWidth: 4, gridHeight: 1,
                             textures: [ImageComputeTexture(source.image), ImageComputeTexture(Image(texture: feed))],
                             buffers: buffers, params: [])
        }
        reading.recordDispatch(reader([apart]))
        reading.recordDispatch(reader([points]))
        reading.withTarget(target) { reading.recordParticles(points, count: 4) }
        #expect(reading.layerSchedule().computeAhead[ObjectIdentifier(target)] == [1],
                "a texture two steps only read tied them together")
    }

    /// A step that reads a picture no layer of this frame fills has nothing to
    /// wait for, so it stays after the layers, as it always ran.
    @Test func aStepReadingAPictureNoLayerFillsStaysAfterTheLayers() {
        let points = ComputeBuffer<OllinParticle>(count: 4)
        let drawer = Drawer()
        drawer.beginFrame()
        let drawn = RenderTarget(width: 8, height: 8, scale: 1, drawer: drawer)
        drawer.withTarget(drawn) {}
        let kept = drawn.filtered(.develop(exposure: 1, ground: .black))
        drawer.endFrame()
        drawer.beginFrame()
        let light = Accumulator(width: 8, height: 8, scale: 1, drawer: drawer)
        drawer.recordDispatch(RecordedDispatch(
            kernel: LineSpray.kernel, gridWidth: 4, gridHeight: 1,
            textures: [ImageComputeTexture(kept.image)], buffers: [points], params: []))
        drawer.withAccumulator(light, passes: 1) { drawer.recordParticles(points, count: 4, style: .light) }
        #expect(drawer.layerSchedule().computeAhead.isEmpty)
    }

    /// A plain layer only a step reads, with no block opened on it this frame,
    /// joins the frame's layers and is filled empty ahead of the step.
    @Test func aLayerOnlyAStepReadsIsFilledEmpty() {
        let points = ComputeBuffer<OllinParticle>(count: 4)
        let drawer = Drawer()
        drawer.beginFrame()
        let mask = RenderTarget(width: 8, height: 8, scale: 1, drawer: drawer)
        let light = Accumulator(width: 8, height: 8, scale: 1, drawer: drawer)
        drawer.recordDispatch(RecordedDispatch(
            kernel: LineSpray.kernel, gridWidth: 4, gridHeight: 1,
            textures: [ImageComputeTexture(mask.image)], buffers: [points], params: []))
        drawer.withAccumulator(light, passes: 1) { drawer.recordParticles(points, count: 4, style: .light) }
        let schedule = drawer.layerSchedule()
        #expect(schedule.unopened.contains { $0 === mask }, "the layer the step reads is filled empty")
        let place = { (layer: RenderTarget) in schedule.order.firstIndex { $0 === layer } }
        if let read = place(mask), let writes = place(light.writeLayer) {
            #expect(read < writes)
        } else {
            Issue.record("the schedule left a layer out")
        }
        #expect(schedule.computeAhead[ObjectIdentifier(light.writeLayer)] == [0])

        // With nothing else for the layer passes to do, the read alone is work.
        let alone = Drawer()
        alone.beginFrame()
        let only = RenderTarget(width: 8, height: 8, scale: 1, drawer: alone)
        alone.recordDispatch(RecordedDispatch(
            kernel: LineSpray.kernel, gridWidth: 4, gridHeight: 1,
            textures: [ImageComputeTexture(only.image)], buffers: [points], params: []))
        #expect(alone.layerSchedule().unopened.contains { $0 === only })
    }

    /// Every step of a frame runs once, whichever side of the layers it lands
    /// on: a step run ahead of the layer that draws its points, the steps
    /// recorded after that draw, and one recorded first that shares nothing
    /// with them and so stays after the layers each count every draw.
    @Test(.enabled(if: Snapshot.hasMetal))
    func everyStepRunsOnceAFrameAroundTheLayers() throws {
        let sketch = CountedStepsSketch()
        _ = try OllinApp.image(of: sketch, frame: 4)
        let counts = try #require(sketch.counts.snapshot())
        #expect(counts[0] == SIMD4<Float>(5, 5, 5, 0), "five draws ran the three steps \(counts[0]) times")
        let apart = try #require(sketch.apart.snapshot())
        #expect(apart[0] == SIMD4<Float>(5, 0, 0, 0), "five draws ran the step that shares nothing \(apart[0]) times")
    }

    /// A spray a sketch keeps while it is driven again starts a fresh sum: the
    /// new renderer's sum holds nothing, so the passes of the drive before are
    /// not in the count, and the first draw is not taken for a second draw of
    /// the frame the last drive ended on.
    @Test(.enabled(if: Snapshot.hasMetal))
    func aSprayKeptAcrossTwoDrivesStartsAFreshSum() throws {
        let sketch = SpraySketch()
        sketch.keepsItsSpray = true
        let first = printedLight(of: try OllinApp.image(of: sketch, frame: 0), exposure: 40)
        let kept = try #require(sketch.spray)
        let second = printedLight(of: try OllinApp.image(of: sketch, frame: 0), exposure: 40)
        #expect(sketch.spray === kept, "the sketch kept its spray")
        #expect(kept.passes == kept.passesPerFrame, "the second drive's sum holds \(kept.passes) passes")
        #expect(first > 0.01 && abs(second / first - 1) < 0.2, "the second drive printed \(second / first) of the first")
        #expect(!sketch.drawer.drawerNotes.contains { $0.contains("once a frame") })
    }

    /// Lines handed over after the frame's draw are a new scene at the next
    /// draw: the average restarts there, where the reset the setter made was
    /// spent on the frame already drawn and the two scenes would be one mean.
    @Test(.enabled(if: Snapshot.hasMetal))
    func aSceneSetAfterTheDrawRestartsAtTheNextOne() throws {
        let sketch = MovingSpraySketch()
        sketch.setsAfterDrawing = true
        sketch.shift = { frame in frame >= 3 ? 1 : 0 }
        _ = try OllinApp.image(of: sketch, frame: 4)
        #expect(sketch.spray.passes == sketch.spray.passesPerFrame,
                "the draw after the scene moved holds \(sketch.spray.passes) passes")
    }

    /// A sampling number past what a frame can scatter is held, and a frame
    /// that asks for more points than that draws nothing and says so, where
    /// the count would otherwise overflow.
    @Test func aFrameOfTooManyPointsDrawsNothingAndSaysSo() {
        #expect(LineSpray.Sampling.perLine(.max).held == .perLine(LineSpray.mostPointsInAFrame))
        #expect(LineSpray.Sampling.byLength(pointsPerPass: -3).held == .byLength(pointsPerPass: 1))
        // The most a frame scatters is a buffer any GPU here makes.
        let room = LineSpray.particleCapacity(for: LineSpray.mostPointsInAFrame) * MemoryLayout<OllinParticle>.stride
        #expect(room <= 1 << 30, "a frame at the limit asks for \(room) bytes of particles")
        let sketch = Sketch()
        let lines = [SprayLine(from: .zero, to: Vector3(1, 0, 0), intensity: 1),
                     SprayLine(from: .zero, to: Vector3(0, 1, 0), intensity: 1)]
        // Two lines at the most a frame holds each is twice what a frame holds.
        let spray = sketch.makeLineSpray(lines, sampling: .perLine(.max), passesPerFrame: 1)
        #expect(spray.sampling == .perLine(LineSpray.mostPointsInAFrame))
        // A pass count the point count cannot be multiplied by.
        let endless = sketch.makeLineSpray(lines, sampling: .perLine(1000), passesPerFrame: .max)
        #expect(endless.passesPerFrame == LineSpray.mostPointsInAFrame, "the pass count is held")
        endless.passesPerFrame = .max
        #expect(endless.passesPerFrame == LineSpray.mostPointsInAFrame)
        // Two quads at the most a frame holds each.
        let patches = sketch.makeLineSpray([], sampling: .perLine(.max), passesPerFrame: 1)
        patches.setQuads([SprayQuad(corner: .zero, edge1: Vector3(1, 0, 0), edge2: Vector3(0, 1, 0)),
                          SprayQuad(corner: Vector3(2, 0, 0), edge1: Vector3(1, 0, 0), edge2: Vector3(0, 1, 0))])
        sketch.drawer.beginFrame()
        sketch.camera(.perspective(eye: Vector3(0, 0, 8), target: .zero, fieldOfView: .pi / 4))
        sketch.drawLineSpray(spray)
        sketch.drawLineSpray(endless)
        sketch.drawLineSpray(patches)
        #expect(sketch.drawer.dispatches.isEmpty, "the frame recorded a scatter")
        #expect(spray.passes == 0 && endless.passes == 0 && patches.passes == 0)
        #expect(sketch.drawer.drawerNotes.contains { $0.contains("more points in a frame") })
    }

    /// A spray drawn inside a retained batch is refused whole: nothing of it is
    /// spent, so the draw that follows in the same frame is the frame's own.
    @Test func aSprayInsideARetainedBatchSpendsNothing() {
        let sketch = Sketch()
        let spray = sketch.makeLineSpray([SprayLine(from: .zero, to: Vector3(1, 0, 0), intensity: 1)],
                                         sampling: .perLine(10), passesPerFrame: 2)
        sketch.drawer.beginFrame()
        sketch.camera(.perspective(eye: Vector3(0, 0, 8), target: .zero, fieldOfView: .pi / 4))
        sketch.randomSeed(7)
        _ = sketch.makeBatch { sketch.drawLineSpray(spray) }
        #expect(sketch.drawer.dispatches.isEmpty, "the batch recorded a scatter")
        #expect(sketch.drawer.drawerNotes.contains { $0.contains("makeBatch") })
        let after = sketch.random()
        sketch.randomSeed(7)
        #expect(after == sketch.random(), "the refused draw spent one of the sketch's random numbers")
        sketch.drawLineSpray(spray)
        #expect(sketch.drawer.dispatches.count == 1, "the frame's own draw was refused")
        #expect(spray.passes == 2)
        // A second draw in the frame is refused the same way.
        sketch.randomSeed(7)
        sketch.drawLineSpray(spray)
        let afterSecond = sketch.random()
        sketch.randomSeed(7)
        #expect(afterSecond == sketch.random(), "the second draw spent one of the sketch's random numbers")
    }

    /// A blade turn that is not a number reaches the kernels as no turn.
    @Test func aTurnThatIsNotANumberIsNoTurn() {
        func turn(_ rotation: Double) -> Float {
            let params = LineSpray.lensParams(
                camera: .perspective(eye: Vector3(0, 0, 8), target: .zero, fieldOfView: .pi / 4), aspect: 1,
                bokeh: Bokeh(focalDistance: 8, aperture: .blades(count: 5, rotation: rotation)),
                pointSize: 1, seed: 0, hasMask: false, perPass: 1, slots: 1, first: 0)
            return params.bytes.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 128 + 32 + 4, as: Float.self) }
        }
        #expect(turn(0.5) == 0.5)
        #expect(turn(.nan) == 0)
        #expect(turn(.infinity) == 0)
        // And it is the same lens from one frame to the next, so the average
        // is not started over by a turn that never equals itself.
        #expect(Aperture.blades(count: 5, rotation: .nan) == Aperture.blades(count: 5, rotation: .nan))
        #expect(Aperture.blades(count: 5, rotation: .nan) == Aperture.blades(count: 5, rotation: 0))
        #expect(Aperture.blades(count: 5, rotation: 0.5) != Aperture.blades(count: 5, rotation: 0.25))
    }

    /// A lens whose blade turn is not a number keeps its average from frame to
    /// frame like any other.
    @Test(.enabled(if: Snapshot.hasMetal))
    func aLensWithNoNumberForItsTurnKeepsConverging() throws {
        let sketch = SpraySketch()
        sketch.lens = Bokeh(focalDistance: 8, strength: 0.05, minSize: 0.02,
                            aperture: .blades(count: 5, rotation: .nan))
        _ = try OllinApp.image(of: sketch, frame: 3)
        #expect(sketch.spray.passes == 4 * sketch.spray.passesPerFrame,
                "four draws hold \(sketch.spray.passes) passes")
    }

    /// A block counts as so many passes at most, so the count never runs past
    /// what an `Int` holds, where adding to it would stop the program, and a
    /// frame recorded and never drawn can still be taken back out of it.
    @Test func aPassCountIsHeldAtTheMost() {
        let drawer = Drawer()
        drawer.beginFrame()
        let light = Accumulator(width: 8, height: 8, scale: 1, drawer: drawer)
        drawer.withAccumulator(light, passes: .max) {}
        drawer.withAccumulator(light, passes: .max) {}
        #expect(light.passes == 2 * Accumulator.mostPassesInABlock)
        // The frame never reached the GPU: the next one's count is its own.
        drawer.endFrame()
        drawer.beginFrame()
        drawer.withAccumulator(light, passes: 3) {}
        #expect(light.passes == 3)
    }

    // MARK: Support

    /// The sum of linear luminance over every pixel (the light the frame holds).
    /// Whether two renders are the same picture, byte for byte.
    private func pixelsEqual(_ a: CGImage, _ b: CGImage) -> Bool {
        guard a.width == b.width, a.height == b.height,
              let left = a.dataProvider?.data as Data?, let right = b.dataProvider?.data as Data?
        else { return false }
        return left == right
    }

    /// Which way the light leans: the ink-weighted skew in x about its own
    /// center, scaled by its own spread, so it says the shape's lopsidedness
    /// rather than its size or where it sits. A shape symmetric left to right
    /// reads about zero. Pixels under a tenth of the brightest are left out,
    /// since the print's dither floor covers the whole canvas and would
    /// otherwise outweigh the mark being read.
    private func horizontalLean(of image: CGImage, vertical: Bool = false) -> Double {
        guard let data = image.dataProvider?.data as Data? else { return 0 }
        let bytesPerRow = image.bytesPerRow, width = image.width, height = image.height
        var peak = 0.0
        data.withUnsafeBytes { raw in
            for y in 0 ..< height {
                for x in 0 ..< width { peak = max(peak, Double(raw[y * bytesPerRow + x * 4])) }
            }
        }
        guard peak > 0 else { return 0 }
        let floor = peak * 0.35
        var weight = 0.0, first = 0.0, second = 0.0, third = 0.0
        data.withUnsafeBytes { raw in
            for y in 0 ..< height {
                for x in 0 ..< width {
                    let value = Double(raw[y * bytesPerRow + x * 4])
                    guard value >= floor else { continue }
                    let position = vertical ? Double(y) : Double(x)
                    weight += value
                    first += value * position
                    second += value * position * position
                    third += value * position * position * position
                }
            }
        }
        guard weight > 0 else { return 0 }
        let mean = first / weight
        let variance = second / weight - mean * mean
        guard variance > 1e-9 else { return 0 }
        let cube = third / weight - 3 * mean * second / weight + 2 * mean * mean * mean
        return cube / (variance * variance.squareRoot())
    }

    /// How wide the light sits, in pixels: twice the intensity-weighted spread
    /// about its own center, which reads a shape's extent without a threshold
    /// to pick and without caring where on the canvas it landed.
    private func discWidth(of image: CGImage) -> Double {
        guard let data = image.dataProvider?.data as Data? else { return 0 }
        let bytesPerRow = image.bytesPerRow, width = image.width, height = image.height
        var weight = 0.0, meanX = 0.0, meanSquare = 0.0
        data.withUnsafeBytes { raw in
            for y in 0 ..< height {
                for x in 0 ..< width {
                    let value = Double(raw[y * bytesPerRow + x * 4]) / 255
                    guard value > 0 else { continue }
                    weight += value
                    meanX += value * Double(x)
                    meanSquare += value * Double(x) * Double(x)
                }
            }
        }
        guard weight > 0 else { return 0 }
        let center = meanX / weight
        return 2 * (meanSquare / weight - center * center).squareRoot()
    }

    /// The largest difference between two renders of one size, in 8-bit levels.
    private func maxByteDifference(_ a: CGImage, _ b: CGImage) -> Int {
        let x = pixels(of: a), y = pixels(of: b)
        guard x.count == y.count else { return 255 }
        var worst = 0
        for i in x.indices where i % 4 != 3 { worst = max(worst, abs(Int(x[i]) - Int(y[i]))) }
        return worst
    }

    private func linearSum(of image: CGImage) -> Double {
        let d = pixels(of: image)
        var sum = 0.0
        for i in stride(from: 0, to: d.count, by: 4) {
            sum += (linear(d[i]) + linear(d[i + 1]) + linear(d[i + 2])) / 3
        }
        return sum
    }

    /// The light a developed print holds, its three channels summed: the print
    /// writes Reinhard's x / (1 + x) as the display value itself, so a byte is
    /// read back through the curve and the exposure divided out.
    private func printedLight(of image: CGImage, exposure: Double) -> Double {
        let d = pixels(of: image)
        var sum = 0.0
        for i in 0 ..< d.count where i % 4 != 3 {
            let m = min(Double(d[i]) / 255, 0.998)
            sum += m / (1 - m)
        }
        return sum / exposure
    }

    private func meanLinear(of image: CGImage) -> Double {
        linearSum(of: image) / Double(image.width * image.height)
    }

    private func litPixels(of image: CGImage) -> [(x: Int, y: Int, value: Double)] {
        let d = pixels(of: image)
        var out: [(Int, Int, Double)] = []
        for y in 0 ..< image.height {
            for x in 0 ..< image.width {
                let i = (y * image.width + x) * 4
                if d[i] > 1 || d[i + 1] > 1 || d[i + 2] > 1 {
                    out.append((x, y, (linear(d[i]) + linear(d[i + 1]) + linear(d[i + 2])) / 3))
                }
            }
        }
        return out
    }

    /// The x of the light's centroid, in pixels: where the picture's brightness sits.
    private func centroidX(of image: CGImage) -> Double {
        let d = pixels(of: image)
        var sum = 0.0, weight = 0.0
        for y in 0 ..< image.height {
            for x in 0 ..< image.width {
                let i = (y * image.width + x) * 4
                let v = linear(d[i]) + linear(d[i + 1]) + linear(d[i + 2])
                sum += Double(x) * v
                weight += v
            }
        }
        return weight > 0 ? sum / weight : 0
    }

    private func centerByte(of image: CGImage) -> UInt8 {
        let d = pixels(of: image)
        let i = ((image.height / 2) * image.width + image.width / 2) * 4
        return d[i + 1]
    }

    private func centerLinear(of image: CGImage) -> Double { linear(centerByte(of: image)) }
}

// MARK: - Probe sketches

/// Draws `count` white particles at seeded random positions (or one at `fixed`)
/// in the given style, additively over black.
@MainActor
private final class ParticleDepositSketch: Sketch {
    var buffer: ComputeBuffer<OllinParticle>!
    var style: ParticleStyle = .marks
    /// The largest size named to the draw, or nothing: with it named, each
    /// particle is one point primitive where it fits.
    var maxSize: Double?
    var side = 512
    override var canvasSize: CanvasSize { .square(side) }

    convenience init(count: Int, size: Float, alpha: Float, style: ParticleStyle, fixed: SIMD2<Float>? = nil,
                     maxSize: Double? = nil, side: Int = 512) {
        self.init()
        self.maxSize = maxSize
        self.side = side
        var state: UInt32 = 12345
        func next() -> Float {
            state = state &* 1664525 &+ 1013904223
            return Float(state >> 8) / Float(1 << 24)
        }
        var particles: [OllinParticle] = []
        for _ in 0 ..< count {
            let position = fixed ?? SIMD2<Float>(16 + next() * 480, 16 + next() * 480)
            particles.append(OllinParticle(position: position, velocity: .zero,
                                           color: SIMD4(1, 1, 1, alpha), size: size,
                                           life: 1, seedA: 0, seedB: 0))
        }
        buffer = ComputeBuffer(particles)
        self.style = style
    }

    override func draw() {
        background(.black)
        blendMode(.add)
        drawParticles(buffer, style: style, maxSize: maxSize)
    }
}

/// Adds a 20% white square into an accumulator every frame and shows the mean.
@MainActor
private final class AccumulatorSketch: Sketch {
    var light: Accumulator!
    var passesPerBlock = 1
    var resetAtFrame: Int? = nil
    override var canvasSize: CanvasSize { .square(64) }

    override func setup() { light = makeAccumulator() }

    override func draw() {
        background(.black)
        if let resetAtFrame, frameCount == resetAtFrame { light.reset() }
        withAccumulator(light, passes: passesPerBlock) {
            blendMode(.add)
            noStroke()
            fill(Color(white: 1, alpha: 0.2))
            drawRect(0, 0, width, height)
        }
        drawImage(light.image, 0, 0)
    }
}

/// A feedback layer seeded at linear 0.5 that adds 0.0002 every frame.
@MainActor
private final class FeedbackSumSketch: Sketch {
    var precision: LayerPrecision = .float16
    var sum: Feedback!
    override var canvasSize: CanvasSize { .square(32) }

    convenience init(precision: LayerPrecision) {
        self.init()
        self.precision = precision
    }

    override func setup() { sum = makeFeedback(precision: precision) }

    override func draw() {
        background(.black)
        withFeedback(sum) { previous in
            if frameCount == 1 {
                background(Color(white: 0.7354))     // sRGB 0.7354 is linear 0.5
            } else {
                drawImage(previous, 0, 0)
            }
            blendMode(.add)
            noStroke()
            fill(Color(white: 1, alpha: 0.0002))
            drawRect(0, 0, width, height)
        }
        drawImage(sum.image, 0, 0)
    }
}

/// The canvas itself as the pile: seeded at linear 0.5 on the first frame, then
/// 0.0002 added every frame on top of what the canvas kept.
@MainActor
private final class PileSumSketch: Sketch {
    var precision: LayerPrecision = .float16
    override var canvasSize: CanvasSize { .square(32) }

    convenience init(precision: LayerPrecision) {
        self.init()
        self.precision = precision
    }

    override func setup() { noClear(precision: precision) }

    override func draw() {
        if frameCount == 1 { background(Color(white: 0.7354)) }   // sRGB 0.7354 is linear 0.5
        blendMode(.add)
        noStroke()
        fill(Color(white: 1, alpha: 0.0002))
        drawRect(0, 0, width, height)
    }
}

/// A canvas seeded at linear 0.25 that takes eight squares of 0.00005 every
/// frame: each one under half of half float's spacing at that brightness
/// (0.00024 between 0.25 and 0.5), so half float rounds every one of them away.
@MainActor
private final class FaintPileSketch: Sketch {
    var precision: LayerPrecision = .float16
    override var canvasSize: CanvasSize { .square(32) }

    convenience init(precision: LayerPrecision) {
        self.init()
        self.precision = precision
    }

    override func setup() { noClear(precision: precision) }

    override func draw() {
        if frameCount == 1 { background(Color(linear: SIMD3(repeating: 0.25))) }
        blendMode(.add)
        noStroke()
        fill(Color(white: 1, alpha: 0.00005))
        for _ in 0 ..< 8 { drawRect(0, 0, width, height) }
    }
}

/// One pass of `shapes` faint additive squares over the whole layer, each a
/// share of linear 0.5, into an accumulator whose pass is drawn in `precision`.
@MainActor
private final class InkPileSketch: Sketch {
    var precision: LayerPrecision = .float16
    var shapes = 5_000
    var ink: Accumulator!
    override var canvasSize: CanvasSize { .square(32) }

    convenience init(precision: LayerPrecision, shapes: Int) {
        self.init()
        self.precision = precision
        self.shapes = shapes
    }

    override func setup() { ink = makeAccumulator(precision: precision) }

    override func draw() {
        background(.black)
        withAccumulator(ink) {
            blendMode(.add)
            noStroke()
            fill(Color(white: 1, alpha: 0.5 / Double(shapes)))
            for _ in 0 ..< shapes { drawRect(0, 0, width, height) }
        }
        drawImage(ink.image, 0, 0)
    }
}

/// A layer at linear 0.5 printed at exposure 2 on a 0.1 ground.
@MainActor
private final class DevelopSketch: Sketch {
    override var canvasSize: CanvasSize { .square(32) }
    override func draw() {
        background(.black)
        let layer = makeRenderTarget()
        withTarget(layer) { background(Color(white: 0.7354)) }
        let printed = layer.filtered(.develop(exposure: 2, ground: Color(white: 0.1)))
        drawImage(printed.image, 0, 0)
    }
}

/// A kernel projecting five world points (and one behind the camera) through the
/// packed camera, over the multi-buffer dispatch: a `SIMD4<Float>` list in, an
/// `OllinParticle` list out.
@MainActor
private final class ProjectionSketch: Sketch {
    let points = [Vector3(0, 0, 0), Vector3(1, 0.5, -2), Vector3(-2, 1, 1),
                  Vector3(0.3, -1.2, 2), Vector3(2, 2, -3)]
    var expected: [Vector2?] = []
    var world: ComputeBuffer<SIMD4<Float>>!
    var out: ComputeBuffer<OllinParticle>!
    override var canvasSize: CanvasSize { .size(320, 200) }

    private let kernel = ComputeKernel(entry: "project_probe", """
        kernel void project_probe(device const float4 *world [[buffer(0)]],
                                  device OllinParticle *out [[buffer(1)]],
                                  constant OllinComputeUniforms &u [[buffer(10)]],
                                  constant OllinCameraMatrices &camera [[buffer(11)]],
                                  uint id [[thread_position_in_grid]]) {
            if (id >= u.particleCount) { return; }
            float4 screen = ollin_project(camera, world[id].xyz, u.resolution);
            OllinParticle p;
            p.position = screen.xy;
            p.velocity = float2(screen.z, screen.w);
            p.color = float4(1.0);
            p.size = screen.w > 0.0 ? 1.0 : 0.0;
            p.life = 1.0; p.seedA = 0.0; p.seedB = 0.0;
            out[id] = p;
        }
    """)

    required init() {
        super.init()
        var list = points.map { SIMD4<Float>(Float($0.x), Float($0.y), Float($0.z), 1) }
        list.append(SIMD4<Float>(0, 0, 20, 1))   // behind a camera at z = 10 looking at the origin
        world = ComputeBuffer(list)
        out = ComputeBuffer(count: list.count)
    }

    override func draw() {
        background(.black)
        camera(.perspective(eye: Vector3(3, 2, 10), target: .zero, fieldOfView: .pi / 4))
        expected = points.map { project($0) }
        compute(kernel, buffers: [world, out], params: cameraParams())
    }
}

/// Fills a buffer with `ballSample` draws.
@MainActor
private final class BallSampleSketch: Sketch {
    let out = ComputeBuffer<SIMD4<Float>>(count: 16384)
    override var canvasSize: CanvasSize { .square(16) }
    private let kernel = ComputeKernel(entry: "ball_probe", """
        kernel void ball_probe(device float4 *out [[buffer(0)]],
                               constant OllinComputeUniforms &u [[buffer(10)]],
                               uint id [[thread_position_in_grid]]) {
            if (id >= u.particleCount) { return; }
            out[id] = float4(ballSample(float3(float(id), 0.37, 1.9)), 0.0);
        }
    """)
    override func draw() {
        background(.black)
        compute(kernel, over: out)
    }
}

/// A small spray of a few bright lines through a still camera.
@MainActor
private final class SpraySketch: Sketch {
    var spray: LineSpray!
    var refocusAtFrame: Int? = nil
    /// From this draw on the scene is handed over with nothing in it.
    var emptyFrom: Int?
    /// Draw the spray a second time in every frame.
    var drawsTwice = false
    /// Draw the spray with no camera set.
    var skipsCamera = false
    /// Change the camera's own iris every frame, which the spray never reads.
    var turnsTheCamerasOwnIris = false
    /// Make the spray once and keep it when the sketch is driven again.
    var keepsItsSpray = false
    /// The lens the spray is made with.
    var lens = Bokeh(focalDistance: 8, strength: 0.05, minSize: 0.02)
    override var canvasSize: CanvasSize { .square(96) }

    override func setup() {
        if keepsItsSpray, spray != nil { return }
        var lines: [SprayLine] = []
        for i in 0 ..< 12 {
            let a = Double(i) / 12 * .tau
            lines.append(SprayLine(from: Vector3(cos(a) * 2, sin(a) * 2, 0),
                                   to: Vector3(cos(a + 0.5) * 2, sin(a + 0.5) * 2, 0.5),
                                   intensity: 0.4))
        }
        spray = makeLineSpray(lines, sampling: .perLine(200), passesPerFrame: 3, bokeh: lens)
    }

    override func draw() {
        background(.black)
        if !skipsCamera {
            var lens: Camera3D = .perspective(eye: Vector3(0, 0, 8), target: .zero, fieldOfView: .pi / 4)
            if turnsTheCamerasOwnIris { lens.apertureBlades = frameCount % 2 == 0 ? 0 : 6 }
            camera(lens)
        }
        if let refocusAtFrame, frameCount >= refocusAtFrame {
            spray.bokeh = Bokeh(focalDistance: 6, strength: 0.05, minSize: 0.02)
        }
        if let emptyFrom, frameCount >= emptyFrom { spray.setLines([]) }
        drawLineSpray(spray)
        if drawsTwice { drawLineSpray(spray) }
        drawImage(spray.developed(exposure: 40).image, 0, 0)
    }
}

/// One lit piece of light with `dark` pieces of none around it, the lit one
/// carrying `weight`; from `darkFrom` on, every piece is dark.
@MainActor
private final class PieceSpraySketch: Sketch {
    var spray: LineSpray!
    var sampling: LineSpray.Sampling = .perLine(300)
    var dark = 0
    var weight = 1.0
    var darkFrom: Int?
    override var canvasSize: CanvasSize { .square(96) }

    private func pieces(frame: Int) -> [SprayLine] {
        let none = SprayLine(from: Vector3(0, 1, 0), to: Vector3(1, 1, 0), light: .zero)
        if let darkFrom, frame >= darkFrom { return Array(repeating: none, count: dark + 1) }
        let lit = SprayLine(from: Vector3(-1, -0.5, 0), to: Vector3(1, 0.5, 0.5),
                            light: SIMD3(repeating: 0.5), weight: weight)
        // One dark piece ahead of the lit one, so packing has a gap to close.
        let before = (dark + 1) / 2
        return Array(repeating: none, count: before) + [lit] + Array(repeating: none, count: dark - before)
    }

    override func setup() {
        randomSeed(7)
        spray = makeLineSpray(pieces(frame: 0), sampling: sampling, passesPerFrame: 3,
                              bokeh: Bokeh(focalDistance: 8, strength: 0.05, minSize: 0.02))
    }

    override func draw() {
        background(.black)
        camera(.perspective(eye: Vector3(0, 0, 8), target: .zero, fieldOfView: .pi / 4))
        spray.setLines(pieces(frame: frameCount - 1))
        drawLineSpray(spray)
        drawImage(spray.developed(exposure: 40).image, 0, 0)
    }
}

/// The ring of twelve lines, rebuilt every draw: shifted along x by `shift(frame)`,
/// the even ones stretched by `stretch(frame)` (only some, so the shares under
/// length sampling move), then handed to `setLines`. With both at their rest
/// values the lines are the same every frame.
@MainActor
private final class MovingSpraySketch: Sketch {
    var spray: LineSpray!
    var sampling: LineSpray.Sampling = .perLine(200)
    /// The shape the lens is asked for; `nil` asks for none, which is the lens
    /// every picture was made with before there was a choice.
    var aperture: Aperture?
    var shift: (Int) -> Double = { _ in 0 }
    var stretch: (Int) -> Double = { _ in 1 }
    /// The point table as built in `setup()`, read on the first draw.
    var tableAtFirstDraw: AnyObject?
    /// The particles as the first draw made them, and every total a draw asked for.
    var storeAtFirstDraw: AnyObject?
    var totalsSeen: Set<Int> = []
    /// Hand the frame's lines over after the spray is drawn, not before.
    var setsAfterDrawing = false
    override var canvasSize: CanvasSize { .square(96) }

    private func lines(frame: Int) -> [SprayLine] {
        let dx = shift(frame)
        return (0 ..< 12).map { i in
            let a = Double(i) / 12 * .tau
            let s = i % 2 == 0 ? stretch(frame) : 1
            return SprayLine(from: Vector3(cos(a) * 2 + dx, sin(a) * 2, 0),
                             to: Vector3(cos(a + 0.5) * 2 * s + dx, sin(a + 0.5) * 2 * s, 0.5),
                             light: SIMD3(repeating: 0.4))
        }
    }

    override func setup() {
        // The spray takes its per-frame seed from the sketch's own generator,
        // so two renders repeat each other only if that does.
        randomSeed(7)
        let bokeh = aperture.map { Bokeh(focalDistance: 8, strength: 0.02, minSize: 0.02, aperture: $0) }
            ?? Bokeh(focalDistance: 8, strength: 0.02, minSize: 0.02)
        spray = makeLineSpray(lines(frame: 0), sampling: sampling, passesPerFrame: 3, bokeh: bokeh)
    }

    override func draw() {
        background(.black)
        camera(.perspective(eye: Vector3(0, 0, 8), target: .zero, fieldOfView: .pi / 4))
        if frameCount == 1 { tableAtFirstDraw = spray.pointTable }
        let now = lines(frame: frameCount - 1)
        if !setsAfterDrawing { spray.setLines(now) }
        drawLineSpray(spray)
        if setsAfterDrawing { spray.setLines(now) }
        if frameCount == 1 { storeAtFirstDraw = spray.particleStore }
        totalsSeen.insert(LineSpray.pointCounts(for: now, sampling: sampling).reduce(0, +))
        drawImage(spray.developed(exposure: 40).image, 0, 0)
    }
}

/// A spray of a ring of lines, a pair of quads, or both, for reading what each
/// contributes to one picture.
private final class QuadSpraySketch: Sketch {
    var spray: LineSpray!
    var wantsLines = true, wantsQuads = true
    override var canvasSize: CanvasSize { .square(96) }

    override func setup() {
        let lines = wantsLines ? (0 ..< 12).map { i -> SprayLine in
            let a = Double(i) / 12 * .tau
            return SprayLine(from: Vector3(cos(a) * 2, sin(a) * 2, 0),
                             to: Vector3(cos(a + 0.5) * 2, sin(a + 0.5) * 2, 0.5),
                             light: SIMD3(repeating: 0.4))
        } : []
        spray = makeLineSpray(lines, sampling: .perLine(200), passesPerFrame: 3,
                              bokeh: Bokeh(focalDistance: 8, strength: 0.02, minSize: 0.02))
        if wantsQuads {
            spray.setQuads([
                SprayQuad(corner: Vector3(-1.5, -1.5, 0), edge1: Vector3(3, 0, 0),
                          edge2: Vector3(0, 3, 0), light: SIMD3(repeating: 0.4)),
                SprayQuad(corner: Vector3(-0.5, -0.5, 0.5), edge1: Vector3(1, 0, 0),
                          edge2: Vector3(0, 1, 0), light: SIMD3(repeating: 0.4)),
            ])
        }
    }

    override func draw() {
        background(.black)
        camera(.perspective(eye: Vector3(0, 0, 8), target: .zero, fieldOfView: .pi / 4))
        drawLineSpray(spray)
        drawImage(spray.developed(exposure: 40).image, 0, 0)
    }
}

/// A single point of light well off the plane of focus, so what lands on the
/// canvas is the shape of the hole it was scattered through. The point is a
/// line whose ends are the same place, which is how a dot is drawn.
private final class AperturePointSketch: Sketch {
    var spray: LineSpray!
    var aperture: Aperture = .round
    var printExposure = 6.0
    /// Draw the running mean as it is, linear light, rather than its print.
    var drawsTheMean = false
    override var canvasSize: CanvasSize { .square(96) }

    override func setup() {
        randomSeed(7)
        let dot = Vector3(0, 0, 0)
        spray = makeLineSpray([SprayLine(from: dot, to: dot, light: SIMD3(repeating: 3))],
                              sampling: .perLine(4000), passesPerFrame: 4,
                              bokeh: Bokeh(focalDistance: 2, strength: 0.09, minSize: 0.01,
                                           aperture: aperture))
    }

    override func draw() {
        background(.black)
        camera(.perspective(eye: Vector3(0, 0, 8), target: .zero, fieldOfView: .pi / 4))
        drawLineSpray(spray)
        drawImage(drawsTheMean ? spray.image : spray.developed(exposure: printExposure).image, 0, 0)
    }
}

/// A spray whose opening or picture is a layer the sketch draws white every
/// frame, beside the same spray handed a loaded picture of the same pixels,
/// and quads that name a patch with and without a picture behind it. Not
/// private, since its inputs are the arguments of the tests that sweep them.
@MainActor
final class DrawnInputSpraySketch: Sketch {
    enum Input: Sendable {
        /// A point of light through an opening the sketch draws, or loads.
        case drawnOpening, loadedOpening
        /// A quad reading a picture the sketch draws, or loads.
        case drawnPicture, loadedPicture
        /// A quad that names a patch while the spray has no picture.
        case missingPicture
        /// A quad that names no patch.
        case plainQuad
    }
    var input: Input = .drawnOpening
    /// Read the layer's `image` again every frame rather than holding one.
    var asksAgainEachFrame = false
    /// Write one pixel of the loaded picture on this draw.
    var editsAtFrame: Int?
    /// White on the left half only, drawn or loaded, where it is all white.
    var halfOpen = false
    /// Draw the layer up to this draw and leave it alone after.
    var drawsLayerThrough: Int?
    /// Start the average over on this draw.
    var resetsAtFrame: Int?
    var spray: LineSpray!
    private var layer: RenderTarget!
    private var held: Image!
    private var loaded: Image!
    override var canvasSize: CanvasSize { .square(96) }

    override func setup() {
        randomSeed(7)
        layer = makeRenderTarget(width: 32, height: 32)
        held = layer.image
        var bytes = [UInt8](repeating: 255, count: 32 * 32 * 4)
        if halfOpen {
            for y in 0 ..< 32 { for x in 16 ..< 32 { for c in 0 ..< 3 { bytes[(y * 32 + x) * 4 + c] = 0 } } }
        }
        loaded = Image(width: 32, height: 32, premultipliedRGBA: bytes)
        switch input {
        case .drawnOpening, .loadedOpening:
            let dot = Vector3(0, 0, 0)
            spray = makeLineSpray([SprayLine(from: dot, to: dot, light: SIMD3(repeating: 3))],
                                  sampling: .perLine(4000), passesPerFrame: 4,
                                  bokeh: Bokeh(focalDistance: 2, strength: 0.09, minSize: 0.01))
        case .drawnPicture, .loadedPicture, .missingPicture, .plainQuad:
            spray = makeLineSpray([], sampling: .perLine(4000), passesPerFrame: 4,
                                  bokeh: Bokeh(focalDistance: 8, strength: 0.02, minSize: 0.02))
            let patch = input == .plainQuad ? nil : Rectangle(x: 0, y: 0, width: 1, height: 1)
            spray.setQuads([SprayQuad(corner: Vector3(-1, -1, 0), edge1: Vector3(2, 0, 0),
                                      edge2: Vector3(0, 2, 0), light: SIMD3(repeating: 3),
                                      pictureBounds: patch)])
        }
    }

    override func draw() {
        background(.black)
        if drawsLayerThrough.map({ frameCount <= $0 }) ?? true {
            withTarget(layer) {
                background(halfOpen ? .black : .white)
                if halfOpen {
                    noStroke()
                    fill(.white)
                    drawRect(0, 0, 16, 32)
                }
            }
        }
        camera(.perspective(eye: Vector3(0, 0, 8), target: .zero, fieldOfView: .pi / 4))
        if let editsAtFrame, frameCount == editsAtFrame { loaded[0, 0] = Color(white: 0.9) }
        if let resetsAtFrame, frameCount == resetsAtFrame { spray.reset() }
        let drawn: Image = asksAgainEachFrame ? layer.image : held
        switch input {
        case .drawnOpening: spray.bokeh.aperture = .picture(drawn)
        case .loadedOpening: spray.bokeh.aperture = .picture(loaded)
        case .drawnPicture: spray.picture = drawn
        case .loadedPicture: spray.picture = loaded
        case .missingPicture, .plainQuad: break
        }
        drawLineSpray(spray)
        drawImage(spray.developed(exposure: 1.2).image, 0, 0)
    }
}

/// A kernel that adds one to the component of its counter named by `custom.x`,
/// so how many times a step ran can be read back.
private let countingStep = ComputeKernel(entry: "probe_count_step", """
    kernel void probe_count_step(device float4 *counts [[buffer(0)]],
                                 device OllinParticle *points [[buffer(1)]],
                                 constant OllinComputeUniforms &u [[buffer(10)]],
                                 constant float4 &which [[buffer(11)]],
                                 texture2d<float> layer [[texture(0)]],
                                 uint id [[thread_position_in_grid]]) {
        if (id != 0) { return; }
        counts[0][uint(which.x)] += 1.0;
        points[0].size = 1.0;
    }
""")

/// Steps around the layers: one that reads a layer and writes the points a
/// second layer draws, two recorded after that draw, and one recorded first
/// that binds nothing the others bind.
@MainActor
private final class CountedStepsSketch: Sketch {
    override var canvasSize: CanvasSize { .square(32) }
    let counts = ComputeBuffer<SIMD4<Float>>(count: 1)
    /// The count of a step that binds nothing the others bind.
    let apart = ComputeBuffer<SIMD4<Float>>(count: 1)
    private let points = ComputeBuffer<OllinParticle>(count: 1)
    private let otherPoints = ComputeBuffer<OllinParticle>(count: 1)
    private var read: RenderTarget!
    private var drawn: RenderTarget!

    override func setup() {
        read = makeRenderTarget(width: 8, height: 8)
        drawn = makeRenderTarget(width: 8, height: 8)
    }

    override func draw() {
        background(.black)
        func step(_ component: Float, reading layer: RenderTarget) {
            var params = ComputeParams()
            params.append(SIMD4<Float>(component, 0, 0, 0))
            compute(countingStep, buffers: [counts, points], textures: [layer.image], count: 1, params: params)
        }
        withTarget(read) { background(.white) }
        var alone = ComputeParams()
        alone.append(SIMD4<Float>(0, 0, 0, 0))
        compute(countingStep, buffers: [apart, otherPoints], textures: [read.image], count: 1, params: alone)
        step(2, reading: read)
        withTarget(drawn) { drawParticles(points, count: 1) }
        step(1, reading: drawn)
        step(0, reading: read)
        drawImage(drawn.image, 0, 0)
    }
}
