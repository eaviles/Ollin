import CoreGraphics
import Foundation
import Metal
import Testing
import simd
import COllinShaders
@testable import Ollin

/// What a `LineSpray` does to one sample: where on its line or its quad the
/// sample is taken, which numbers it draws, what it reads from a picture or an
/// opening, the shape a bladed iris gives it, and which samples a camera's
/// depth range lets through. Most checks read the particles a frame wrote,
/// straight from the buffer, so nothing rests on an 8-bit readback.
@Suite
@MainActor
struct LineSprayLensTests {

    // MARK: Where a sample is taken

    /// A pass spreads a line's points evenly along it: with `n` points the line
    /// is `n` equal pieces and each piece holds exactly one, placed anywhere
    /// inside it. Two passes place them differently.
    @Test(.enabled(if: Snapshot.hasMetal))
    func aLinesPointsAreSpreadEvenlyAlongIt() throws {
        let sketch = LensProbe()
        sketch.lines = [SprayLine(from: Vector3(-2, 0, 0), to: Vector3(2, 0, 0), light: SIMD3(repeating: 1))]
        sketch.sampling = .perLine(64)
        sketch.passes = 3
        let points = try sketch.scatter()
        try #require(points.count == 3 * 64)
        var firstPass: [Double] = []
        for pass in 0 ..< 3 {
            let along = points[pass * 64 ..< (pass + 1) * 64].map { sketch.along($0, from: -2, to: 2) }
            expectOnePointInEachPiece(along, pieces: 64, "pass \(pass)")
            if pass == 0 { firstPass = along } else {
                let same = zip(firstPass, along).filter { abs($0 - $1) < 1e-6 }.count
                #expect(same < 4, "pass \(pass) repeats \(same) of the first pass's 64 places")
            }
        }
    }

    /// A weight below one asks for fewer points, and those are spread over the
    /// whole line too, not over the first part of it.
    @Test(.enabled(if: Snapshot.hasMetal))
    func aLighterLinesPointsStillCoverAllOfIt() throws {
        let sketch = LensProbe()
        sketch.lines = [SprayLine(from: Vector3(-2, 0, 0), to: Vector3(2, 0, 0), light: SIMD3(repeating: 1),
                                  weight: 0.5)]
        sketch.sampling = .perLine(64)
        let drawn = try sketch.scatter().filter { $0.size > 0 }
        #expect(drawn.count == 32)
        expectOnePointInEachPiece(drawn.map { sketch.along($0, from: -2, to: 2) }, pieces: 32, "the half-weight line")
    }

    /// Under length sampling a table names each point's line, and each line's
    /// own points are spread evenly along it all the same.
    @Test(.enabled(if: Snapshot.hasMetal))
    func pointsSharedByLengthAreSpreadEvenlyToo() throws {
        let sketch = LensProbe()
        sketch.lines = [
            SprayLine(from: Vector3(-1.5, 1, 0), to: Vector3(1.5, 1, 0), light: SIMD3(repeating: 1)),
            SprayLine(from: Vector3(-0.5, -1, 0), to: Vector3(0.5, -1, 0), light: SIMD3(repeating: 1)),
        ]
        sketch.sampling = .byLength(pointsPerPass: 40)
        sketch.passes = 2
        let points = try sketch.scatter()
        try #require(points.count == 80)
        for pass in 0 ..< 2 {
            let slice = points[pass * 40 ..< (pass + 1) * 40]
            let upper = slice.filter { $0.position.y < 48 }, lower = slice.filter { $0.position.y > 48 }
            #expect(upper.count == 30 && lower.count == 10)
            expectOnePointInEachPiece(upper.map { sketch.along($0, from: -1.5, to: 1.5) }, pieces: 30,
                                      "the long line, pass \(pass)")
            expectOnePointInEachPiece(lower.map { sketch.along($0, from: -0.5, to: 0.5) }, pieces: 10,
                                      "the short line, pass \(pass)")
        }
    }

    /// A quad's points fill it evenly: the quad is cut into as many cells of
    /// one area as it has points, in rows that follow its shape, and each cell
    /// holds exactly one. A prime count has no grid, and still gets its cells.
    @Test(.enabled(if: Snapshot.hasMetal))
    func aQuadsPointsFillItEvenly() throws {
        for (count, width, height) in [(61, 2.0, 2.0), (64, 4.0, 1.0), (7, 1.0, 3.0)] {
            let sketch = LensProbe()
            sketch.quads = [SprayQuad(corner: Vector3(-width / 2, -height / 2, 0),
                                      edge1: Vector3(width, 0, 0), edge2: Vector3(0, height, 0),
                                      light: SIMD3(repeating: 1))]
            sketch.sampling = .perLine(count)
            let points = try sketch.scatter()
            try #require(points.count == count)
            let rows = LineSpray.quadRows(points: count, edge1: width, edge2: height)
            // Near-square cells: as many rows as the quad's shape asks for.
            let ideal = (Double(count) * height / width).squareRoot()
            #expect(abs(Double(rows) - ideal) <= 0.5 + 1e-9 || rows == 1 || rows == count,
                    "\(count) points on \(width) by \(height) are cut into \(rows) rows")
            expectOnePointInEachCell(points, width: width, height: height, "\(count) points") {
                (sketch.across($0, from: -width / 2, to: width / 2), sketch.up($0, from: -height / 2, to: height / 2))
            }
        }
    }

    /// Under length sampling a table names each point's quad, and each quad's
    /// own points fill its cells all the same: the second quad's are counted
    /// from its own first point and not from the pass's.
    @Test(.enabled(if: Snapshot.hasMetal))
    func quadsSharedByAreaFillTheirCellsToo() throws {
        let sketch = LensProbe()
        sketch.quads = [
            SprayQuad(corner: Vector3(-2, -1, 0), edge1: Vector3(1.5, 0, 0), edge2: Vector3(0, 2, 0),
                      light: SIMD3(repeating: 1)),
            SprayQuad(corner: Vector3(0.5, -0.5, 0), edge1: Vector3(1, 0, 0), edge2: Vector3(0, 1, 0),
                      light: SIMD3(repeating: 1)),
        ]
        sketch.sampling = .byLength(pointsPerPass: 40)
        sketch.passes = 2
        let points = try sketch.scatter()
        try #require(points.count == 80)
        let counts = LineSpray.quadPointCounts(for: sketch.quads, sampling: sketch.sampling)
        #expect(counts == [30, 10])
        for pass in 0 ..< 2 {
            let slice = Array(points[pass * 40 ..< (pass + 1) * 40])
            let left = Array(slice.prefix(30)), right = Array(slice.suffix(10))
            #expect(left.allSatisfy { $0.position.x < 48 } && right.allSatisfy { $0.position.x > 48 })
            expectOnePointInEachCell(left, width: 1.5, height: 2, "the large quad, pass \(pass)") {
                (sketch.across($0, from: -2, to: -0.5), sketch.up($0, from: -1, to: 1))
            }
            expectOnePointInEachCell(right, width: 1, height: 1, "the small quad, pass \(pass)") {
                (sketch.across($0, from: 0.5, to: 1.5), sketch.up($0, from: -0.5, to: 0.5))
            }
        }
    }

    /// The rows a quad's points are laid out in: about the square root of the
    /// count on a square, more on a tall quad and fewer on a wide one, one at
    /// least and never more than the count.
    @Test func aQuadsRowsFollowItsShape() {
        #expect(LineSpray.quadRows(points: 64, edge1: 2, edge2: 2) == 8)
        #expect(LineSpray.quadRows(points: 64, edge1: 4, edge2: 1) == 4)
        #expect(LineSpray.quadRows(points: 64, edge1: 1, edge2: 4) == 16)
        #expect(LineSpray.quadRows(points: 61, edge1: 2, edge2: 2) == 8)
        #expect(LineSpray.quadRows(points: 1, edge1: 2, edge2: 2) == 1)
        #expect(LineSpray.quadRows(points: 0, edge1: 2, edge2: 2) == 1)
        // A quad with no width is a line along its second edge, and one with no
        // height a line along its first.
        #expect(LineSpray.quadRows(points: 10, edge1: 0, edge2: 2) == 10)
        #expect(LineSpray.quadRows(points: 10, edge1: 2, edge2: 0) == 1)
        #expect(LineSpray.quadRows(points: 10, edge1: 0, edge2: 0) == 1)
        #expect(LineSpray.quadRows(points: 10, edge1: .nan, edge2: 2) == 1)
        #expect(LineSpray.quadRows(points: 1 << 24, edge1: 1, edge2: 1) == 4096)
    }

    // MARK: Which numbers a sample draws

    /// A sample's place inside its piece of the line is a number on fine
    /// steps. A coarse draw would put most places on a grid of 1,024 steps
    /// along the line, which leaves a ripple no number of passes averages out.
    @Test(.enabled(if: Snapshot.hasMetal))
    func aSamplesPlaceIsDrawnOnFineSteps() throws {
        let sketch = LensProbe()
        sketch.lines = [SprayLine(from: Vector3(-2, 0, 0), to: Vector3(2, 0, 0), light: SIMD3(repeating: 1))]
        sketch.sampling = .perLine(256)
        sketch.passes = 64
        let points = try sketch.scatter()
        try #require(points.count == 256 * 64)
        var onTheGrid = 0, onThePiecesGrid = 0, sum = 0.0
        for point in points {
            let steps = sketch.along(point, from: -2, to: 2) * 1024
            if abs(steps - steps.rounded()) < 0.02 { onTheGrid += 1 }
            let inPiece = sketch.along(point, from: -2, to: 2) * 256
            let place = inPiece - inPiece.rounded(.down)
            sum += place
            // The same question inside the piece: a place drawn on 1,024 steps
            // of its own piece sits on every one of these lines. A canvas
            // coordinate is a `Float`, good to a tenth of such a step here.
            let inside = place * 1024
            if abs(inside - inside.rounded()) < 0.1 { onThePiecesGrid += 1 }
        }
        // Even draws land within 0.02 of a grid line 4% of the time, and within
        // 0.1 of one 20% of the time.
        #expect(Double(onTheGrid) / Double(points.count) < 0.1,
                "\(onTheGrid) of \(points.count) places sit on the 1,024-step grid")
        #expect(Double(onThePiecesGrid) / Double(points.count) < 0.4,
                "\(onThePiecesGrid) of \(points.count) places sit on 1,024 steps of their own piece")
        #expect(abs(sum / Double(points.count) - 0.5) < 0.02,
                "a place inside its piece averages \(sum / Double(points.count)), not the middle")
    }

    /// A line and a quad draw their own numbers: the same point of each, in
    /// the same frame, is scattered to a different place by the lens.
    @Test(.enabled(if: Snapshot.hasMetal))
    func aLineAndAQuadDrawTheirOwnNumbers() throws {
        let sketch = LensProbe()
        sketch.lines = [SprayLine(from: .zero, to: .zero, light: SIMD3(repeating: 1))]
        sketch.quads = [SprayQuad(corner: .zero, edge1: .zero, edge2: .zero, light: SIMD3(repeating: 1))]
        sketch.sampling = .perLine(4096)
        sketch.bokeh = Bokeh(focalDistance: 2, strength: 0.09, minSize: 0)
        let points = try sketch.scatter()
        try #require(points.count == 2 * 4096)
        let same = (0 ..< 4096).filter { i in
            simd_distance(points[i].position, points[4096 + i].position) < 1e-4
        }.count
        #expect(same < 40, "\(same) of 4,096 points landed where the other primitive's did")
    }

    /// A sketch that reseeds its own generator at the top of every draw still
    /// gets new points each frame, so its picture goes on converging. And a
    /// run repeats: the same sketch driven again scatters the same points.
    @Test(.enabled(if: Snapshot.hasMetal))
    func aSketchThatReseedsEveryDrawStillGetsNewPoints() throws {
        func points(afterDraws draws: Int) throws -> [OllinParticle] {
            let sketch = LensProbe()
            sketch.lines = [SprayLine(from: .zero, to: .zero, light: SIMD3(repeating: 1))]
            sketch.sampling = .perLine(4096)
            sketch.bokeh = Bokeh(focalDistance: 2, strength: 0.09, minSize: 0)
            sketch.reseedsEveryDraw = true
            return try sketch.scatter(draws: draws)
        }
        let first = try points(afterDraws: 1), second = try points(afterDraws: 2)
        #expect(first.count == 4096 && second.count == 4096)
        let same = zip(first, second).filter { simd_distance($0.position, $1.position) < 1e-4 }.count
        #expect(same < 40, "\(same) of 4,096 points fell where the frame before put them")
        let again = try points(afterDraws: 2)
        #expect(zip(second, again).allSatisfy { $0.position == $1.position && $0.color == $1.color },
                "the same run scattered other points the second time")
    }

    /// The sketch's own seed still reaches the points: another seed is another
    /// set of them, and a draw spends exactly one of the sketch's random
    /// numbers, as it always did, so whatever the sketch draws after it holds.
    @Test(.enabled(if: Snapshot.hasMetal))
    func theSketchsSeedStillReachesThePoints() throws {
        func run(seed: Int) throws -> (points: [OllinParticle], next: Double) {
            let sketch = LensProbe()
            sketch.lines = [SprayLine(from: .zero, to: .zero, light: SIMD3(repeating: 1))]
            sketch.sampling = .perLine(1024)
            sketch.bokeh = Bokeh(focalDistance: 2, strength: 0.09, minSize: 0)
            sketch.seedValue = seed
            let points = try sketch.scatter(draws: 3)
            return (points, sketch.random())
        }
        let seven = try run(seed: 7), eight = try run(seed: 8)
        #expect(seven.points.count == 1024 && eight.points.count == 1024)
        let same = zip(seven.points, eight.points).filter { simd_distance($0.position, $1.position) < 1e-4 }.count
        #expect(same < 10, "\(same) of 1,024 points are shared by two seeds")
        let twin = Sketch()
        twin.randomSeed(7)
        for _ in 0 ..< 3 { _ = twin.random(100) }
        #expect(seven.next == twin.random(), "three draws did not spend three of the sketch's random numbers")
    }

    /// The word a frame's points are keyed by: it moves with the sketch's
    /// random number and with the spray's own count of draws, each alone.
    @Test func aFramesSeedMovesWithEitherOfItsParts() {
        let base = LineSpray.frameSeed(random: 12_345, draw: 0)
        #expect(base == LineSpray.frameSeed(random: 12_345, draw: 0))
        #expect(base != LineSpray.frameSeed(random: 12_345, draw: 1))
        #expect(base != LineSpray.frameSeed(random: 12_346, draw: 0))
        var seen = Set<UInt32>()
        for draw in 0 ..< 10_000 { seen.insert(LineSpray.frameSeed(random: 12_345, draw: UInt32(draw))) }
        #expect(seen.count > 9_990, "10,000 draws made \(seen.count) seeds")
    }

    // MARK: What the camera lets through

    /// A sample outside the camera's depth range is not drawn, as nothing else
    /// there is: nearer than the near plane, past the far one, or behind an
    /// orthographic eye.
    @Test(.enabled(if: Snapshot.hasMetal))
    func aSampleOutsideTheCamerasDepthRangeIsNotDrawn() throws {
        func dot(_ z: Double) -> SprayLine {
            SprayLine(from: Vector3(0, 0, z), to: Vector3(0, 0, z), light: SIMD3(repeating: 1))
        }
        let sketch = LensProbe()
        sketch.view = .perspective(eye: Vector3(0, 0, 8), target: .zero, fieldOfView: .pi / 4, near: 1, far: 20)
        sketch.lines = [dot(0), dot(7.5), dot(-20), dot(.nan)]
        sketch.sampling = .perLine(8)
        let points = try sketch.scatter()
        try #require(points.count == 32)
        #expect(points[0 ..< 8].allSatisfy { $0.size > 0 }, "a point inside the range was dropped")
        #expect(points[8 ..< 16].allSatisfy { $0.size == 0 }, "a point nearer than the near plane was drawn")
        #expect(points[16 ..< 24].allSatisfy { $0.size == 0 }, "a point past the far plane was drawn")
        #expect(points[24 ..< 32].allSatisfy { $0.size == 0 && $0.position.x.isFinite && $0.position.y.isFinite },
                "a point at no place at all was drawn")

        let flat = LensProbe()
        flat.view = .orthographic(eye: Vector3(0, 0, 8), target: .zero, height: 6, near: 0.1, far: 20)
        flat.lines = [dot(0), dot(9)]
        flat.sampling = .perLine(8)
        let flatPoints = try flat.scatter()
        try #require(flatPoints.count == 16)
        #expect(flatPoints[0 ..< 8].allSatisfy { $0.size > 0 })
        #expect(flatPoints[8 ..< 16].allSatisfy { $0.size == 0 }, "a point behind the eye was drawn")
    }

    /// The range is asked of the sample, not of where the lens scatters it: a
    /// blur that crosses the near plane loses nothing to it, so the lens still
    /// moves the light of what the camera sees without taking any.
    @Test(.enabled(if: Snapshot.hasMetal))
    func aSampleInsideTheRangeKeepsItsWholeLight() throws {
        let sketch = LensProbe()
        sketch.view = .orthographic(eye: Vector3(0, 0, 8), target: .zero, height: 6, near: 1, far: 20)
        sketch.lines = [SprayLine(from: Vector3(0, 0, 6.8), to: Vector3(0, 0, 6.8), light: SIMD3(repeating: 1))]
        sketch.sampling = .perLine(512)
        sketch.bokeh = Bokeh(focalDistance: 8, strength: 0.2, minSize: 0)
        let points = try sketch.scatter()
        try #require(points.count == 512)
        #expect(points.allSatisfy { $0.size > 0 }, "a blur that crosses the near plane lost light")
        let light = points.reduce(0.0) { $0 + Double($1.color.x) }
        #expect(abs(light - 1) < 1e-3, "the dot's light came to \(light) of what it was given")
        // And it is a blur: 1.36 units of it at 16 canvas points to the unit.
        #expect(points.contains { abs(Double($0.position.x) - 48) > 10 }, "the lens moved nothing")
    }

    // MARK: What a quad reads from its picture

    /// A picture's texels are light. A file's gray of 128 is 0.216 of white,
    /// and that is what a quad's light is multiplied by, as a layer's gray or a
    /// kernel's would be.
    @Test(.enabled(if: Snapshot.hasMetal))
    func aQuadReadsItsPictureAsLight() throws {
        let sketch = LensProbe()
        sketch.quads = [SprayQuad(corner: Vector3(-1, -1, 0), edge1: Vector3(2, 0, 0), edge2: Vector3(0, 2, 0),
                                  light: SIMD3(repeating: 1),
                                  pictureBounds: Rectangle(x: 0, y: 0, width: 1, height: 1))]
        sketch.sampling = .perLine(64)
        sketch.picture = gray(side: 4) { _, _ in 128 }
        let points = try sketch.scatter()
        let read = points.reduce(0.0) { $0 + Double($1.color.x) }
        #expect(abs(read - 0.2158) < 0.004, "a gray of 128 was read as \(read) of white")
    }

    /// A patch reads its own texels and no neighbor's: a quad on the black
    /// half of a sheet stays black right up to the seam.
    @Test(.enabled(if: Snapshot.hasMetal))
    func aPatchReadsOnlyItsOwnTexels() throws {
        let sketch = LensProbe()
        sketch.quads = [SprayQuad(corner: Vector3(-1, -1, 0), edge1: Vector3(2, 0, 0), edge2: Vector3(0, 2, 0),
                                  light: SIMD3(repeating: 1),
                                  pictureBounds: Rectangle(x: 0, y: 0, width: 0.5, height: 1))]
        sketch.sampling = .perLine(256)
        sketch.picture = gray(width: 2, height: 1) { x, _ in x == 0 ? 0 : 255 }
        let points = try sketch.scatter()
        let read = points.reduce(0.0) { $0 + Double($1.color.x) }
        #expect(read == 0, "the black half of the sheet read \(read) of the white half beside it")
    }

    /// A patch's read is held half a texel inside its own edges, the rule a
    /// part of a picture drawn with `drawImage(_:in:source:)` keeps, so a patch
    /// thinner than a texel reads its middle. A picture cut into quads finer
    /// than its texels is then the smooth ramp the picture is when drawn
    /// large, where reading whole texels would step.
    @Test(.enabled(if: Snapshot.hasMetal))
    func aPatchThinnerThanATexelReadsItsMiddle() throws {
        func read(x: Double, width: Double) throws -> Double {
            let sketch = LensProbe()
            sketch.quads = [SprayQuad(corner: Vector3(-1, -1, 0), edge1: Vector3(2, 0, 0), edge2: Vector3(0, 2, 0),
                                      light: SIMD3(repeating: 1),
                                      pictureBounds: Rectangle(x: x, y: 0, width: width, height: 1))]
            sketch.sampling = .perLine(64)
            sketch.picture = gray(width: 2, height: 1) { x, _ in x == 0 ? 0 : 255 }
            let points = try sketch.scatter()
            try #require(points.count == 64)
            #expect(points.allSatisfy { $0.size > 0 }, "the quad's points were not drawn")
            // Every point of the quad reads the one place, so each holds a 64th.
            let each = points.map { Double($0.color.x) * 64 }
            #expect((each.max() ?? 0) - (each.min() ?? 0) < 1e-4, "the quad's points read different places")
            return each.reduce(0, +) / 64
        }
        // Eight slivers between the black texel's center and the white one's:
        // their middles climb evenly from one to the other.
        for sliver in 0 ..< 8 {
            let value = try read(x: 0.25 + Double(sliver) / 16, width: 1.0 / 16)
            let expected = (Double(sliver) + 0.5) / 8
            #expect(abs(value - expected) < 0.01,
                    "sliver \(sliver) of 8 between the two centers read \(value) of white, not \(expected)")
        }
    }

    /// The same texture named again the other way up is another picture: the
    /// average restarts, for the quads' picture and for an opening alike, or
    /// the mean would hold both ways up at once.
    @Test(.enabled(if: Snapshot.hasMetal))
    func aPictureTurnedTheOtherWayUpRestartsTheAverage() throws {
        let texture = try rows(stored: [255, 255, 0, 0])
        let asPicture = LensProbe()
        asPicture.quads = [SprayQuad(corner: Vector3(-1, -1, 0), edge1: Vector3(2, 0, 0), edge2: Vector3(0, 2, 0),
                                     light: SIMD3(repeating: 1),
                                     pictureBounds: Rectangle(x: 0, y: 0, width: 1, height: 1))]
        asPicture.picture = Image(texture: texture, flippedVertically: false)
        asPicture.beforeDraw = { [unowned asPicture] draw in
            if draw == 3 { asPicture.spray.picture = Image(texture: texture, flippedVertically: true) }
        }
        _ = try asPicture.scatter(draws: 5)
        #expect(asPicture.spray.passes == 2, "the mean holds \(asPicture.spray.passes) passes, both ways up among them")

        // Named again the same way up, it is the picture the spray has.
        let unchanged = LensProbe()
        unchanged.quads = asPicture.quads
        unchanged.picture = Image(texture: texture, flippedVertically: false)
        unchanged.beforeDraw = { [unowned unchanged] draw in
            if draw == 3 { unchanged.spray.picture = Image(texture: texture, flippedVertically: false) }
        }
        _ = try unchanged.scatter(draws: 5)
        #expect(unchanged.spray.passes == 5, "naming the same picture again restarted the mean")

        let asOpening = LensProbe()
        asOpening.lines = [SprayLine(from: .zero, to: .zero, light: SIMD3(repeating: 1))]
        asOpening.bokeh = Bokeh(focalDistance: 2, strength: 0.09, minSize: 0,
                                aperture: .picture(Image(texture: texture, flippedVertically: false)))
        asOpening.beforeDraw = { [unowned asOpening] draw in
            if draw == 3 {
                asOpening.spray.bokeh.aperture = .picture(Image(texture: texture, flippedVertically: true))
            }
        }
        _ = try asOpening.scatter(draws: 5)
        #expect(asOpening.spray.passes == 2, "the mean holds \(asOpening.spray.passes) passes, both ways up among them")

        let sameOpening = LensProbe()
        sameOpening.lines = asOpening.lines
        sameOpening.bokeh = Bokeh(focalDistance: 2, strength: 0.09, minSize: 0,
                                  aperture: .picture(Image(texture: texture, flippedVertically: false)))
        sameOpening.beforeDraw = { [unowned sameOpening] draw in
            if draw == 3 {
                sameOpening.spray.bokeh.aperture = .picture(Image(texture: texture, flippedVertically: false))
            }
        }
        _ = try sameOpening.scatter(draws: 5)
        #expect(sameOpening.spray.passes == 5, "naming the same opening again restarted the mean")
    }

    /// A picture whose rows run from the bottom (a live texture that says so)
    /// is read the way it is drawn: the top of the picture is the top.
    @Test(.enabled(if: Snapshot.hasMetal))
    func aPictureWithRowsFromTheBottomIsReadTheWayItIsDrawn() throws {
        let device = try #require(MTLCreateSystemDefaultDevice())
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba8Unorm, width: 1, height: 2,
                                                                  mipmapped: false)
        descriptor.usage = [.shaderRead]
        let texture = try #require(device.makeTexture(descriptor: descriptor))
        // The first row stored is white and the second black, so drawn with its
        // rows from the bottom the picture is black above white.
        let bytes: [UInt8] = [255, 255, 255, 255, 0, 0, 0, 255]
        texture.replace(region: MTLRegionMake2D(0, 0, 1, 2), mipmapLevel: 0, withBytes: bytes, bytesPerRow: 4)
        let sketch = LensProbe()
        sketch.quads = [SprayQuad(corner: Vector3(-1, -1, 0), edge1: Vector3(2, 0, 0), edge2: Vector3(0, 2, 0),
                                  light: SIMD3(repeating: 1),
                                  pictureBounds: Rectangle(x: 0, y: 0, width: 1, height: 0.5))]
        sketch.sampling = .perLine(64)
        sketch.picture = Image(texture: texture, flippedVertically: true)
        let points = try sketch.scatter()
        let read = points.reduce(0.0) { $0 + Double($1.color.x) }
        #expect(read == 0, "the top half of the picture, which is black, read \(read)")
    }

    // MARK: What an opening passes

    /// An opening's picture is read the right way up. Behind the plane of
    /// focus a light takes the opening's own shape: a hole open at the top
    /// throws the light up the canvas, and one open on the right, to the right.
    @Test(.enabled(if: Snapshot.hasMetal))
    func anOpeningIsReadTheRightWayUp() throws {
        let top = try center(of: .picture(gray(side: 32) { _, y in y < 16 ? 255 : 0 }), focalDistance: 2)
        let right = try center(of: .picture(gray(side: 32) { x, _ in x >= 16 ? 255 : 0 }), focalDistance: 2)
        #expect(top.y < 48 - 1, "open at the top, the light sits at y \(top.y) of 96")
        #expect(abs(top.x - 48) < 0.5)
        #expect(right.x > 48 + 1, "open on the right, the light sits at x \(right.x) of 96")
        #expect(abs(right.y - 48) < 0.5)
    }

    /// An opening whose rows run from the bottom is read the way it is drawn
    /// too: stored dark rows first and drawn with its rows from the bottom, the
    /// picture is open at the top, and that is where the light goes.
    @Test(.enabled(if: Snapshot.hasMetal))
    func anOpeningWithRowsFromTheBottomIsReadTheWayItIsDrawn() throws {
        let texture = try rows(stored: [0, 0, 0, 0, 255, 255, 255, 255])
        let top = try center(of: .picture(Image(texture: texture, flippedVertically: true)), focalDistance: 2)
        #expect(top.y < 48 - 1, "open at the top as drawn, the light sits at y \(top.y) of 96")
    }

    /// In front of the plane of focus the picture of the opening is turned
    /// half around, as a lens turns it.
    @Test(.enabled(if: Snapshot.hasMetal))
    func inFrontOfTheFocusAnOpeningIsTurnedHalfAround() throws {
        let top = try center(of: .picture(gray(side: 32) { _, y in y < 16 ? 255 : 0 }), focalDistance: 14)
        let right = try center(of: .picture(gray(side: 32) { x, _ in x >= 16 ? 255 : 0 }), focalDistance: 14)
        #expect(top.y > 48 + 1, "open at the top and in front of the focus, the light sits at y \(top.y)")
        #expect(right.x < 48 - 1, "open on the right and in front of the focus, the light sits at x \(right.x)")
    }

    /// An opening's texels are light too: a file's gray of 128 passes 0.216
    /// of what a white one passes, the same as a gray a sketch draws.
    @Test(.enabled(if: Snapshot.hasMetal))
    func anOpeningsGrayIsLight() throws {
        func passed(_ value: UInt8) throws -> Double {
            let sketch = LensProbe()
            sketch.lines = [SprayLine(from: .zero, to: .zero, light: SIMD3(repeating: 1))]
            sketch.sampling = .perLine(256)
            sketch.bokeh = Bokeh(focalDistance: 2, strength: 0.09, minSize: 0,
                                 aperture: .picture(gray(side: 8) { _, _ in value }))
            return try sketch.scatter().reduce(0.0) { $0 + Double($1.color.x) }
        }
        let white = try passed(255), half = try passed(128)
        #expect(abs(white - 1) < 0.01)
        #expect(abs(half / white - 0.2158) < 0.004, "a gray of 128 passed \(half / white) of the light")
    }

    // MARK: The blades

    /// A bladed iris is a regular polygon with the round opening's area, an
    /// edge's middle on the picture's left. Behind the focus a light takes
    /// that shape, so three blades point a corner at the right; in front it is
    /// turned half around. Read from where the points landed: every one inside
    /// the polygon, and the polygon filled out to its corners.
    @Test(.enabled(if: Snapshot.hasMetal))
    func theBladesAreThePolygonEveryLensDraws() throws {
        for (blades, focalDistance, turn) in [(3, 2.0, 0.0), (3, 14.0, 0.0), (6, 2.0, 0.0), (5, 2.0, 0.4),
                                              (5, 14.0, 0.4)] {
            let sketch = LensProbe()
            sketch.lines = [SprayLine(from: .zero, to: .zero, light: SIMD3(repeating: 1))]
            sketch.sampling = .perLine(8192)
            sketch.bokeh = Bokeh(focalDistance: focalDistance, strength: 0.09, minSize: 0,
                                 aperture: .blades(count: blades, rotation: turn))
            let points = try sketch.scatter()
            // The round opening's radius on the canvas at the dot's depth.
            let round = 0.09 * abs(8 - focalDistance) * sketch.pixelsPerUnit(atDepth: 8)
            let n = Double(blades)
            let corner = (Double.pi / (n * sin(.pi / n) * cos(.pi / n))).squareRoot()
            // The middle of an edge points left behind the focus and right in
            // front of it, turned counterclockwise on the canvas by the turn.
            let edge = (focalDistance < 8 ? Double.pi : 0) + turn
            var worst = 0.0, farthest = 0.0, toTheRight = 0.0, toTheLeft = 0.0, inTheMiddle = 0
            for point in points {
                let dx = (Double(point.position.x) - 48) / round, dy = (48 - Double(point.position.y)) / round
                let r = (dx * dx + dy * dy).squareRoot()
                var a = atan2(dy, dx) - edge
                a -= 2 * .pi / n * (a / (2 * .pi / n)).rounded()
                let reach = corner * cos(.pi / n) / cos(a)
                worst = max(worst, r / reach)
                if r / reach < 0.5 { inTheMiddle += 1 }
                farthest = max(farthest, r)
                toTheRight = max(toTheRight, dx)
                toTheLeft = max(toTheLeft, -dx)
            }
            let name = "\(blades) blades, focus at \(focalDistance), turned \(turn)"
            #expect(worst < 1.002, "\(name): a point landed at \(worst) of the polygon's reach")
            // Filled evenly: the polygon at half its size holds a quarter of them.
            let middle = Double(inTheMiddle) / Double(points.count)
            #expect(abs(middle - 0.25) < 0.025, "\(name): the middle half holds \(middle) of the points")
            #expect(farthest > corner * 0.94 && farthest < corner * 1.002,
                    "\(name): the points reach \(farthest) of the round radius, the corners are at \(corner)")
            if turn == 0, blades == 3 {
                let (toACorner, toAnEdge) = focalDistance < 8 ? (toTheRight, toTheLeft) : (toTheLeft, toTheRight)
                #expect(toACorner > corner * 0.94, "\(name): the corner side reaches \(toACorner)")
                #expect(abs(toAnEdge - corner * 0.5) < 0.02, "\(name): the flat side reaches \(toAnEdge)")
            }
            if turn == 0, blades == 6 {
                #expect(abs(toTheRight - corner * cos(.pi / 6)) < 0.02,
                        "\(name): a flat side faces right, and the points reach \(toTheRight)")
            }
        }
    }

    /// The spray's bladed light against the canvas blur's, one camera and one
    /// light drawn both ways: the same size and pointing the same way, behind
    /// the focus and in front of it.
    @Test(.enabled(if: Snapshot.hasMetal), arguments: [12.0, 4.0])
    func aBladedLightMatchesTheCanvasBlurs(lightDistance: Double) throws {
        let drawn = try IrisShape(drawn: IrisProbe.make(lightDistance: lightDistance))
        let sprayed = try IrisShape(drawn: SprayIrisProbe.make(lightDistance: lightDistance))
        if lightDistance > 6 {
            #expect(Double(drawn.right) > Double(drawn.left) * 1.3)
        } else {
            #expect(Double(drawn.left) > Double(drawn.right) * 1.3)
        }
        #expect(abs(sprayed.right - drawn.right) <= 5 && abs(sprayed.left - drawn.left) <= 5,
                "sprayed reaches \(sprayed.left) left and \(sprayed.right) right, drawn \(drawn.left) and \(drawn.right)")
        let ratio = Double(sprayed.area) / Double(max(drawn.area, 1))
        #expect(ratio > 0.85 && ratio < 1.15, "the sprayed light covers \(sprayed.area) pixels, the drawn one \(drawn.area)")
        let overlap = sprayed.overlap(with: drawn)
        #expect(overlap >= 0.88, "the two lights share \(overlap) of the pixels either one covers")
    }

    // MARK: Support

    /// `values`, sorted, hold one value in each of `pieces` equal parts of 0...1.
    private func expectOnePointInEachPiece(_ values: [Double], pieces: Int, _ name: String) {
        guard values.count == pieces else {
            Issue.record("\(name): \(values.count) points for \(pieces) pieces")
            return
        }
        let slack = 1e-3 / Double(pieces)
        for (piece, value) in values.sorted().enumerated() {
            let low = Double(piece) / Double(pieces), high = Double(piece + 1) / Double(pieces)
            guard value >= low - slack, value <= high + slack else {
                Issue.record("\(name): piece \(piece) of \(pieces) holds no point (the nearest sits at \(value))")
                return
            }
        }
    }

    /// `points`, in the order a pass wrote them, sit one to a cell of a quad
    /// `width` by `height`: every row holds `each` cells and the first
    /// `longRows` one more. `place` is a point's place across and up its quad,
    /// each 0...1.
    private func expectOnePointInEachCell(_ points: [OllinParticle], width: Double, height: Double,
                                          _ name: String, place: (OllinParticle) -> (u: Double, v: Double)) {
        let count = points.count
        guard count > 0 else {
            Issue.record("\(name): no points")
            return
        }
        let rows = LineSpray.quadRows(points: count, edge1: width, edge2: height)
        let each = count / rows, longRows = count - each * rows, longEnd = longRows * (each + 1)
        for (rank, point) in points.enumerated() {
            let cells = rank < longEnd ? each + 1 : each
            let start = rank < longEnd ? rank / cells * cells : longEnd + (rank - longEnd) / cells * cells
            let next = start + cells
            let row = rank < longEnd ? rank / cells : longRows + (rank - longEnd) / cells
            let (u, v) = place(point)
            let slack = 1e-3
            let column = Double(rank - start)
            #expect(u >= (column - slack) / Double(cells) && u <= (column + 1 + slack) / Double(cells),
                    "\(name): point \(rank) of \(count) sits at u \(u), outside cell \(rank - start) of \(cells)")
            #expect(v >= (Double(start) - slack) / Double(count)
                    && v <= (Double(next) + slack) / Double(count),
                    "\(name): point \(rank) of \(count) sits at v \(v), outside row \(row)")
        }
    }

    /// Where the light of one blurred dot sits on the canvas, read from the
    /// points, each weighed by the light it carries.
    private func center(of aperture: Aperture, focalDistance: Double) throws -> (x: Double, y: Double) {
        let sketch = LensProbe()
        sketch.lines = [SprayLine(from: .zero, to: .zero, light: SIMD3(repeating: 1))]
        sketch.sampling = .perLine(8192)
        sketch.bokeh = Bokeh(focalDistance: focalDistance, strength: 0.09, minSize: 0, aperture: aperture)
        var x = 0.0, y = 0.0, weight = 0.0
        for point in try sketch.scatter() where point.size > 0 {
            let light = Double(point.color.x)
            x += Double(point.position.x) * light
            y += Double(point.position.y) * light
            weight += light
        }
        try #require(weight > 0, "the opening passed no light at all")
        return (x / weight, y / weight)
    }

    /// A live texture one texel wide whose rows, in the order they are stored,
    /// are these grays.
    private func rows(stored: [UInt8]) throws -> MTLTexture {
        let device = try #require(MTLCreateSystemDefaultDevice())
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba8Unorm, width: 1,
                                                                  height: stored.count, mipmapped: false)
        descriptor.usage = [.shaderRead]
        let texture = try #require(device.makeTexture(descriptor: descriptor))
        var bytes: [UInt8] = []
        for gray in stored { bytes += [gray, gray, gray, 255] }
        texture.replace(region: MTLRegionMake2D(0, 0, 1, stored.count), mipmapLevel: 0,
                        withBytes: bytes, bytesPerRow: 4)
        return texture
    }

    private func gray(side: Int, _ value: (Int, Int) -> UInt8) -> Image {
        gray(width: side, height: side, value)
    }

    /// An opaque gray picture made of bytes, as a decoded file is.
    private func gray(width: Int, height: Int, _ value: (Int, Int) -> UInt8) -> Image {
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        for y in 0 ..< height {
            for x in 0 ..< width {
                let i = (y * width + x) * 4, v = value(x, y)
                bytes[i] = v; bytes[i + 1] = v; bytes[i + 2] = v; bytes[i + 3] = 255
            }
        }
        return try! Image(width: width, height: height, premultipliedRGBA: bytes)
    }
}

// MARK: - Probe sketches

/// One spray through a still camera eight units back from the origin, on a
/// canvas 96 square, with no lens unless one is asked for, so a point lands
/// where its sample was taken.
@MainActor
private final class LensProbe: Sketch {
    var spray: LineSpray!
    var lines: [SprayLine] = []
    var quads: [SprayQuad] = []
    var bokeh = Bokeh(focalDistance: 8, strength: 0, minSize: 0)
    var sampling: LineSpray.Sampling = .perLine(64)
    var passes = 1
    var picture: Image?
    var view = Camera3D.perspective(eye: Vector3(0, 0, 8), target: .zero, fieldOfView: .pi / 4)
    var reseedsEveryDraw = false
    var seedValue = 7
    /// Called at the top of each draw with how many came before it.
    var beforeDraw: ((Int) -> Void)?
    private var drawsDone = 0
    override var canvasSize: CanvasSize { .square(96) }

    override func setup() {
        randomSeed(seedValue)
        spray = makeLineSpray(lines, sampling: sampling, passesPerFrame: passes, bokeh: bokeh)
        if !quads.isEmpty { spray.setQuads(quads) }
        spray.picture = picture
    }

    override func draw() {
        beforeDraw?(drawsDone)
        drawsDone += 1
        if reseedsEveryDraw { randomSeed(seedValue) }
        background(.black)
        camera(view)
        drawLineSpray(spray)
        drawImage(spray.image, 0, 0)
    }

    /// Drive the sketch through `draws` frames and hand back the points the
    /// last one scattered: the lines' first, then the quads'.
    func scatter(draws: Int = 1) throws -> [OllinParticle] {
        _ = try OllinApp.image(of: self, frame: draws - 1)
        guard let store = spray.particleStore as? PingPong<OllinParticle> else { return [] }
        return Array((store.read.snapshot() ?? []).prefix(spray.pointsInAPass * spray.passesPerFrame))
    }

    /// Canvas pixels to a world unit at `depth` from the eye.
    func pixelsPerUnit(atDepth depth: Double) -> Double { 48 / tan(.pi / 8) / depth }

    /// How far along a world x range at the origin's depth a point landed, 0...1.
    func along(_ point: OllinParticle, from: Double, to: Double) -> Double {
        let scale = pixelsPerUnit(atDepth: 8)
        return (Double(point.position.x) - (48 + from * scale)) / ((to - from) * scale)
    }

    func across(_ point: OllinParticle, from: Double, to: Double) -> Double { along(point, from: from, to: to) }

    /// The same up a world y range: up the canvas is toward smaller y.
    func up(_ point: OllinParticle, from: Double, to: Double) -> Double {
        let scale = pixelsPerUnit(atDepth: 8)
        return ((48 - from * scale) - Double(point.position.y)) / ((to - from) * scale)
    }
}

/// The camera and the light of `IrisProbe`, drawn by a spray: one dot on the
/// view axis through three blades. The canvas lens's opening is 1.2 across a
/// focus of 6, which is a spray strength of 0.2: both spread a light at 12 and
/// at 4 from the eye over the same 31 pixels.
@MainActor
private final class SprayIrisProbe: Sketch {
    var lightDistance = 12.0
    private var spray: LineSpray!

    static func make(lightDistance: Double) -> SprayIrisProbe {
        let probe = SprayIrisProbe()
        probe.lightDistance = lightDistance
        return probe
    }

    override var canvasSize: CanvasSize { .square(256) }

    override func setup() {
        let dot = Vector3(0, 0, 6 - lightDistance)
        spray = makeLineSpray([SprayLine(from: dot, to: dot, light: SIMD3(repeating: 1500))],
                              sampling: .perLine(40_000), passesPerFrame: 8,
                              bokeh: Bokeh(focalDistance: 6, strength: 0.2, minSize: 0, aperture: .blades(3)))
    }

    override func draw() {
        background(.black)
        camera(.perspective(eye: Vector3(0, 0, 6), target: .zero, fieldOfView: .pi / 4, near: 1, far: 30))
        drawLineSpray(spray)
        drawImage(spray.image, 0, 0)
    }
}
