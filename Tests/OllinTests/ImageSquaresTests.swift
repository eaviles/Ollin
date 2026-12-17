import CoreGraphics
import Foundation
import Metal
@testable import Ollin
import Testing

/// Which pixel of an enlarged picture a canvas pixel shows under
/// `imageSampling(.nearest)`, held against whole-number arithmetic.
///
/// The rule is the one a rectangle keeps: a canvas pixel belongs to the square its
/// center is in, and a center exactly on the line between two squares to the one
/// on its right, or below it. Every place and size here is counted in twelfths of a
/// canvas pixel, so a center on a line is exactly on it, and the expected square
/// comes out of integers that no rounding touches. At one and a half times a
/// picture's size one center in three is such a tie.
@Suite(.serialized)
@MainActor
struct ImageSquaresTests {

    static let columns = 13, rows = 9

    /// The eight corner colors, which the dither leaves exact, arranged so that no
    /// two pixels within two of each other along a row or a column are alike: a
    /// read one square off is another color.
    static func color(_ x: Int, _ y: Int) -> [UInt8] { ImageSamplingTests.corners[(x + y * 3) % 8] }

    /// A sheet of `width` by `height` whose part at `x`, `y` is the picture above
    /// and everything else a gray none of the eight is.
    static func sheet(_ width: Int, _ height: Int, x: Int, y: Int) throws -> Image {
        var bytes = [UInt8](repeating: 90, count: width * height * 4)
        for i in stride(from: 3, to: bytes.count, by: 4) { bytes[i] = 255 }
        for row in 0 ..< rows {
            for column in 0 ..< columns {
                let i = ((y + row) * width + x + column) * 4
                let c = color(column, row)
                bytes[i] = c[0]; bytes[i + 1] = c[1]; bytes[i + 2] = c[2]
            }
        }
        return try Image(width: width, height: height, straightRGBA: bytes)
    }

    /// The square a canvas pixel belongs to along one axis, in twelfths: the run
    /// starts at `start` and each of its `count` squares is `size` long. `nil`
    /// for a pixel that is not wholly inside the run. `reversed` is a run whose
    /// first square is the last one on the canvas.
    static func square(_ pixel: Int, start: Int, size: Int, count: Int, reversed: Bool) -> Int? {
        let end = start + size * count, center = 12 * pixel + 6
        guard 12 * pixel >= start, 12 * (pixel + 1) <= end else { return nil }
        // The place on the canvas, counted from the left: a center on a line
        // divides exactly and lands in the square to its right.
        let fromLeft = (center - start) / size
        return reversed ? count - 1 - fromLeft : fromLeft
    }

    enum Route: CaseIterable, CustomTestStringConvertible {
        case whole, cropped, smallSheet, largeSheet, largeMirrored, sourceMirrored, sourceUpended, canvasMirrored, turned, kept, laid

        var testDescription: String { "\(self)" }
    }

    final class Scene: Sketch {
        var route = Route.whole
        var size = 12
        var picture: Image!
        var batch: Batch?
        /// Where the picture starts, one place a cell of the canvas.
        static let starts = [0, 3, 4, 6, 130]
        static let side = 160
        override var canvasSize: CanvasSize { .size(Scene.side * Scene.starts.count, Scene.side) }

        override func draw() {
            background(.black)
            imageSampling(.nearest)
            for (cell, start) in Scene.starts.enumerated() {
                withState {
                    if route != .laid { translate(Double(cell * Scene.side), 0) }
                    place(start, cell: cell)
                }
            }
        }

        private func place(_ start: Int, cell: Int) {
            let k = Double(size) / 12, at = Double(start) / 12
            let w = Double(ImageSquaresTests.columns) * k, h = Double(ImageSquaresTests.rows) * k
            let c = Double(ImageSquaresTests.columns), r = Double(ImageSquaresTests.rows)
            switch route {
            case .whole, .cropped: drawImage(picture, at, at, w, h)
            case .smallSheet: drawImage(picture, at, at, w, h, 431, 85, c, r)
            case .largeSheet: drawImage(picture, at, at, w, h, 15_001, 7, c, r)
            case .largeMirrored: drawImage(picture, at, at, w, h, 15_001 + c, 7, -c, r)
            case .sourceMirrored: drawImage(picture, at, at, w, h, 431 + c, 85, -c, r)
            case .sourceUpended: drawImage(picture, at, at, w, h, 431, 85 + r, c, -r)
            case .canvasMirrored:
                translate(at + w, at); scale(-1, 1)
                drawImage(picture, 0, 0, w, h)
            case .turned:
                // A quarter turn clockwise: the picture's rows run right to left.
                translate(at + h, at); rotate(.pi / 2)
                drawImage(picture, 0, 0, w, h)
            case .kept:
                if batch == nil {
                    batch = makeBatch {
                        imageSampling(.nearest)
                        drawImage(picture, 0, 0, w, h, 431, 85, c, r)
                    }
                }
                translate(at, at)
                drawBatch(batch!)
            case .laid:
                // Points of space under a straight view, one unit a pixel.
                camera(.orthographic(eye: Vector3(0, 0, 100), height: height))
                let left = Double(cell * Scene.side) - width / 2
                func point(_ x: Double, _ y: Double) -> Vector3 { Vector3(left + x, height / 2 - y, 0) }
                drawImage(picture, topLeft: point(at, at), topRight: point(at + w, at),
                          bottomRight: point(at + w, at + h), bottomLeft: point(at, at + h))
            }
        }
    }

    static func picture(for route: Route) throws -> Image {
        switch route {
        case .whole, .canvasMirrored, .turned, .laid: try sheet(columns, rows, x: 0, y: 0)
        case .cropped: try sheet(509, 127, x: 431, y: 85).cropped(x: 431, y: 85, width: columns, height: rows)
        case .smallSheet, .sourceMirrored, .sourceUpended, .kept: try sheet(509, 127, x: 431, y: 85)
        // As wide as a texture goes: there a place counted from the sheet's own
        // corner is rounded to a thousandth of a pixel, before it is enlarged.
        case .largeSheet, .largeMirrored: try sheet(16_381, 23, x: 15_001, y: 7)
        }
    }

    /// Every size and place on every route: each canvas pixel wholly inside the
    /// picture shows the square the arithmetic names.
    @Test(.enabled(if: Snapshot.hasMetal), arguments: Route.allCases)
    func everyPixelShowsTheSquareItsCenterIsIn(_ route: Route) throws {
        let picture = try Self.picture(for: route)
        for size in [12, 16, 18, 20, 24, 30, 36, 54, 64, 108, 132] {
            let scene = Scene()
            scene.route = route
            scene.size = size
            scene.picture = picture
            let shown = Pixels(try OllinApp.image(of: scene, frame: 0))
            for (cell, start) in Scene.starts.enumerated() {
                var wrong = 0, checked = 0, ties = 0
                var first = ""
                for y in 0 ..< Scene.side {
                    for x in 0 ..< Scene.side {
                        let column: Int?, row: Int?
                        if route == .turned {
                            row = Self.square(x, start: start, size: size, count: Self.rows, reversed: true)
                            column = Self.square(y, start: start, size: size, count: Self.columns, reversed: false)
                        } else {
                            column = Self.square(x, start: start, size: size, count: Self.columns,
                                                 reversed: [.sourceMirrored, .canvasMirrored, .largeMirrored].contains(route))
                            row = Self.square(y, start: start, size: size, count: Self.rows,
                                              reversed: route == .sourceUpended)
                        }
                        guard let column, let row else { continue }
                        checked += 1
                        if (12 * x + 6 - start) % size == 0 || (12 * y + 6 - start) % size == 0 { ties += 1 }
                        let want = Self.color(column, row).map(Int.init)
                        let got = (0 ..< 3).map { shown.channel($0, cell * Scene.side + x, y) }
                        if got != want {
                            wrong += 1
                            if first.isEmpty { first = "at \(x), \(y) wanted \(want), got \(got)" }
                        }
                    }
                }
                #expect(checked > 0)
                #expect(wrong == 0, "\(route), \(Double(size) / 12) times from \(Double(start) / 12): \(wrong) of \(checked) (\(ties) ties); \(first)")
            }
        }
    }

    /// A picture turned an eighth of a turn, at the size that puts pixel centers on
    /// the lines between its squares in both directions. A line that leans belongs
    /// to the square on its right whichever way it leans, as a rectangle's leaning
    /// edge does, so the two families of lines are asked for apart: along one of
    /// them a step to the right and a step down pull opposite ways.
    @Test(.enabled(if: Snapshot.hasMetal), arguments: [1, 3, 5, 7])
    func aLeaningLineBelongsToTheSquareOnItsRight(eighths: Int) throws {
        final class Turned: Sketch {
            var picture: Image!
            var eighths = 1
            /// Two squares of the picture to three steps along the canvas's own
            /// diagonal: a center's place in the picture is a whole number of thirds.
            static let size = 1.5 * 2.0.squareRoot()
            override var canvasSize: CanvasSize { .square(160) }
            override func draw() {
                background(.black)
                imageSampling(.nearest)
                translate(80.5, 80.5)          // a pixel's center
                rotate(Double(eighths) * .pi / 4)
                scale(Turned.size)
                // A line of the picture's squares runs through the point it turns about.
                drawImage(picture, -20, -20)
            }
        }
        let turned = Turned()
        turned.eighths = eighths
        let side = 40
        turned.picture = try Image(width: side, height: side, straightRGBA: (0 ..< side * side).flatMap {
            Self.color($0 % side, $0 / side) + [255]
        })
        let shown = Pixels(try OllinApp.image(of: turned, frame: 0))
        // The turn's cosine and sine, in halves of the square root of two.
        let (c, s) = [1: (1, 1), 3: (-1, 1), 5: (-1, -1), 7: (1, -1)][eighths]!
        /// The square at `place` thirds, which grows by `right` thirds in a step
        /// to the right and by `down` in one down: on a line, the one to the right.
        func square(_ place: Int, right: Int) -> Int {
            let floor = Int((Double(place) / 3).rounded(.down))
            return place % 3 == 0 && right < 0 ? floor - 1 : floor
        }
        var wrong = 0, ties = 0, first = ""
        for y in 0 ..< 160 {
            for x in 0 ..< 160 {
                let dx = x - 80, dy = y - 80
                guard abs(dx) + abs(dy) < 40 else { continue }
                // Undone: the place is (c dx + s dy, c dy - s dx) halves of root two,
                // over a square of one and a half root twos, which is thirds.
                let across = c * dx + s * dy, down = c * dy - s * dx
                if across % 3 == 0 || down % 3 == 0 { ties += 1 }
                let want = Self.color(square(across, right: c) + 20, square(down, right: -s) + 20).map(Int.init)
                let got = (0 ..< 3).map { shown.channel($0, x, y) }
                if got != want {
                    wrong += 1
                    if first.isEmpty { first = "at \(dx), \(dy) (places \(across), \(down)) wanted \(want), got \(got)" }
                }
            }
        }
        #expect(ties > 1000)
        #expect(wrong == 0, "\(eighths) eighths: \(wrong) wrong of \(ties) ties; \(first)")
    }

    /// A part smaller than a pixel, or one that crosses a line by a hair, shows what
    /// it names: the pixel it lies in, and a quarter of the box for a quarter of
    /// the span, however little of a pixel that is.
    @Test(.enabled(if: Snapshot.hasMetal))
    func aSliverOfAPixelIsThatPixel() throws {
        final class Slivers: Sketch {
            let pair = try! Image(width: 2, height: 1, straightRGBA: [255, 0, 0, 255, 0, 0, 255, 255])
            let wide = try! Image(width: 16_384, height: 1, straightRGBA: (0 ..< 16_384).flatMap { x -> [UInt8] in
                x % 2 == 0 ? [255, 0, 0, 255] : [0, 0, 255, 255]
            })
            override var canvasSize: CanvasSize { .size(100, 50) }
            override func draw() {
                background(.black)
                imageSampling(.nearest)
                drawImage(pair, 0, 0, 100, 10, 0.999, 0, 0.0005, 1)
                drawImage(pair, 0, 10, 100, 10, 1.999, 0, 0.0005, 1)
                drawImage(pair, 0, 20, 100, 10, 0.999, 0, 0.004, 1)
                // On the widest sheet a sliver is thinner than the rounding of a side.
                drawImage(wide, 0, 30, 100, 10, 0.999, 0, 0.0005, 1)
                drawImage(wide, 0, 40, 100, 10, 16_383.9990234375, 0, 0.0009765625, 1)
            }
        }
        let shown = Pixels(try OllinApp.image(of: Slivers(), frame: 0))
        let rows = [5, 15, 25, 35, 45].map { y in (0 ..< 100).filter { shown.channel(0, $0, y) == 255 && shown.channel(2, $0, y) == 0 }.count }
        #expect(rows == [100, 0, 25, 100, 0], "red pixels in each: \(rows)")
        #expect((0 ..< 100).allSatisfy { shown.channel(2, $0, 15) == 255 && shown.channel(2, $0, 45) == 255 })
    }

    /// A center a 128th of a canvas pixel past a line is past it, at the far end of
    /// the widest sheet as at its start: the part read backward there is the part
    /// cropped out and read backward.
    @Test(.enabled(if: Snapshot.hasMetal))
    func theFarEndOfAWideSheetIsAsFineAsItsStart() throws {
        final class Wide: Sketch {
            var sheet: Image!, pair: Image!
            override var canvasSize: CanvasSize { .size(80, 70) }
            override func draw() {
                background(.black)
                imageSampling(.nearest)
                drawImage(sheet, 0.4921875, 0, 64, 32, 15_002, 0, -2, 1)
                drawImage(pair, 0.4921875, 35, 64, 32, 2, 0, -2, 1)
            }
        }
        let wide = Wide()
        wide.pair = try Image(width: 2, height: 1, straightRGBA: [255, 0, 0, 255, 0, 0, 255, 255])
        wide.sheet = try Image(width: 16_384, height: 1, straightRGBA: (0 ..< 16_384).flatMap { x -> [UInt8] in
            x == 15_000 ? [255, 0, 0, 255] : x == 15_001 ? [0, 0, 255, 255] : [0, 255, 0, 255]
        })
        let shown = Pixels(try OllinApp.image(of: wide, frame: 0))
        for x in 1 ..< 64 {
            let blue = x < 32
            for y in [16, 50] {
                #expect((shown.channel(2, x, y) == 255) == blue && (shown.channel(0, x, y) == 255) == !blue, "pixel \(x), \(y)")
            }
        }
    }

    /// The choice between squares and a blend is one choice for the whole picture.
    /// A very wide picture at its own size, half a pixel off, is squares all the way
    /// across; one squeezed along a diagonal by a quarter, though it is enlarged
    /// along the other, is blended, as the levels made for it say.
    @Test(.enabled(if: Snapshot.hasMetal))
    func thePictureIsReadOneWayAllOver() throws {
        final class Own: Sketch {
            var picture: Image!
            override var canvasSize: CanvasSize { .size(1024, 4) }
            var shift = 0
            override func draw() {
                background(.black)
                imageSampling(.nearest)
                drawImage(picture, -0.5 - Double(shift), 0)
            }
        }
        let own = Own()
        own.picture = try Image(width: 14_336, height: 4, straightRGBA: (0 ..< 14_336 * 4).flatMap { i -> [UInt8] in
            let v: UInt8 = i % 14_336 % 2 == 0 ? 0 : 255
            return [v, v, v, 255]
        })
        for shift in [0, 5120, 7000, 13_000] {
            own.shift = shift
            let shown = Pixels(try OllinApp.image(of: own, frame: 0))
            let wrong = (0 ..< 1024).filter { shown.gray($0, 1) != (($0 + shift + 1) % 2 == 0 ? 0 : 255) }.count
            #expect(wrong == 0, "\(wrong) pixels of the stretch from \(shift) are not one column's")
        }

        final class Squeezed: Sketch {
            var sampling = ImageSampling.linear
            let picture = try! ImageSquaresTests.sheet(60, 60, x: 20, y: 20)
            override var canvasSize: CanvasSize { .square(160) }
            override func draw() {
                background(.black)
                imageSampling(sampling)
                translate(80, 80); rotate(.pi / 4); scale(0.8, 2)
                drawImage(picture, center: .zero)
            }
        }
        let squeezed = Squeezed()
        let linear = Pixels(try OllinApp.image(of: squeezed, frame: 0))
        let again = Squeezed()
        again.sampling = .nearest
        #expect(Pixels(try OllinApp.image(of: again, frame: 0)).bytes == linear.bytes)

        // Reduced by one column in six hundred and forty, whatever its height is
        // stretched to: a size beside it where the two stretches nearly meet is no
        // less reduced.
        final class Near: Sketch {
            var sampling = ImageSampling.linear
            let picture = try! Image(width: 640, height: 640, straightRGBA: (0 ..< 640 * 640).flatMap { i -> [UInt8] in
                let v: UInt8 = i % 640 % 2 == 0 ? 0 : 255
                return [v, v, v, 255]
            })
            var tall = 640.0
            override var canvasSize: CanvasSize { .size(640, 642) }
            override func draw() {
                background(.black)
                imageSampling(sampling)
                drawImage(picture, 0, 0, 639, tall)
            }
        }
        for tall in [640.0, 641, 642] {
            let frames = try ImageSampling.allCases.map { mode -> [UInt8] in
                let near = Near()
                near.tall = tall
                near.sampling = mode
                return Pixels(try OllinApp.image(of: near, frame: 0)).bytes
            }
            #expect(frames[0] == frames[1], "at 639 by \(tall) the picture is read as squares")
        }
    }

    /// The soft edge of an enlarged cell is the cell's own color, and never the
    /// next cell's. A corner reaches the shader as a share of the sheet, and 45 of
    /// 77 and 57 of 77 come back from that a hair under and a hair over the whole
    /// number, so a read held to the corner as it arrives takes one pixel of the
    /// neighbor wherever the edge covers less than half of a canvas pixel.
    @Test(.enabled(if: Snapshot.hasMetal))
    func aCellsSoftEdgeIsItsOwnColor() throws {
        final class Cell: Sketch {
            var sheet: Image!
            override var canvasSize: CanvasSize { .size(520, 130) }
            override func draw() {
                background(.black)
                imageSampling(.nearest)
                for (i, start) in [10.6, 10.7, 10.3, 10.45].enumerated() {
                    drawImage(sheet, start + Double(i) * 130, start, 108, 108, 45, 45, 12, 12)
                }
            }
        }
        let cell = Cell()
        cell.sheet = try Image(width: 77, height: 77, straightRGBA: (0 ..< 77 * 77).flatMap { i -> [UInt8] in
            (45 ..< 57).contains(i % 77) && (45 ..< 57).contains(i / 77) ? [255, 0, 0, 255] : [0, 255, 0, 255]
        })
        let shown = Pixels(try OllinApp.image(of: cell, frame: 0))
        var green = 0, soft = 0
        for y in 0 ..< shown.height {
            for x in 0 ..< shown.width {
                if shown.channel(1, x, y) > 2 { green += 1 }
                if (3 ... 252).contains(shown.channel(0, x, y)) { soft += 1 }
            }
        }
        #expect(soft > 400, "only \(soft) pixels are soft")
        #expect(green == 0, "\(green) pixels take the color of the cell beside it")
    }

    /// A part that begins and ends inside a pixel shows that pixel's share of its
    /// square and nothing of the pixels past it, and a part narrower than a pixel
    /// is that pixel.
    @Test(.enabled(if: Snapshot.hasMetal))
    func aPartThatCutsThroughAPixelShowsItsShare() throws {
        final class Cut: Sketch {
            var picture: Image!
            override var canvasSize: CanvasSize { .size(64, 24) }
            override func draw() {
                background(.black)
                imageSampling(.nearest)
                drawImage(picture, 0, 0, 32, 8, 2.5, 0, 4, 1)        // half of 2, then 3, 4, 5, then half of 6
                drawImage(picture, 0, 12, 40, 8, 4.25, 0, 0.5, 1)    // the middle half of 4
            }
        }
        let cut = Cut()
        cut.picture = try Self.sheet(Self.columns, Self.rows, x: 0, y: 0)
        let shown = Pixels(try OllinApp.image(of: cut, frame: 0))
        for x in 0 ..< 32 {
            let got = (0 ..< 3).map { UInt8(shown.channel($0, x, 4)) }
            #expect(got == Self.color((x + 20) / 8, 0), "pixel \(x) of the cut part: \(got)")
        }
        for x in 0 ..< 40 {
            let got = (0 ..< 3).map { UInt8(shown.channel($0, x, 16)) }
            #expect(got == Self.color(4, 0), "pixel \(x) of the narrow part: \(got)")
        }
    }
}
