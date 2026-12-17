import CoreGraphics
import Foundation
import ImageIO
import Metal
@testable import Ollin
import Testing

/// A picture that is partly clear holds the light its color stands for, times
/// its coverage.
///
/// The reference is from outside the picture path: the compositing equations,
/// evaluated in floating point on light. A color `C` (as light) at coverage
/// `a` over an opaque ground `d` leaves, with `s = a * C`:
///
///     normal    s + d * (1 - a)
///     add       s + d
///     subtract  d - s
///     multiply  s * d + d * (1 - a)
///     screen    s + d - s * d
///     lightest  max(d, s)
///     darkest   min(d, s + (1 - a))
///
/// each cut to 0...1 and encoded. A rectangle filled with the same color at
/// the same coverage is drawn beside every picture and held to the same
/// numbers, so a mistake in the equations as written here fails the rectangle
/// too, where the picture path is not involved.
///
/// A picture's texel is the product at eight bits, within half a step of it
/// under the curve. Where a mode turns a bright product into a dark result
/// (`.subtract` of a color near white, from white) that half step is taken
/// where the curve is steepest and can show as several display codes; the
/// cases here stay clear of that corner, which no 8-bit picture escapes.
@Suite
@MainActor
struct TranslucentPictureTests {

    // MARK: The reference

    nonisolated private static func light(_ encoded: Double) -> Double {
        encoded <= 0.04045 ? encoded / 12.92 : pow((encoded + 0.055) / 1.055, 2.4)
    }

    nonisolated private static func encoded(_ light: Double) -> Double {
        let v = min(max(light, 0), 1)
        return v <= 0.0031308 ? v * 12.92 : 1.055 * pow(v, 1 / 2.4) - 0.055
    }

    /// The display code a channel shows: `color` (encoded) at `coverage` over
    /// an opaque `ground` (encoded), under `mode`.
    nonisolated static func reference(_ color: Double, coverage a: Double, over ground: Double, _ mode: BlendMode) -> Double {
        let d = light(ground), s = a * light(color)
        let out: Double
        switch mode {
        case .normal: out = s + d * (1 - a)
        case .add: out = s + d
        case .subtract: out = d - s
        case .multiply: out = s * d + d * (1 - a)
        case .screen: out = s + d - s * d
        case .lightest: out = max(d, s)
        case .darkest: out = min(d, s + (1 - a))
        }
        return encoded(out) * 255
    }

    // MARK: The pictures

    /// A straight-alpha PNG of one color, written with the bytes given: what a
    /// paint program saves.
    nonisolated static func writePNG(red: UInt8, green: UInt8, blue: UInt8, alpha: UInt8, side: Int, to url: URL) throws {
        var bytes = [UInt8](repeating: 0, count: side * side * 4)
        for i in stride(from: 0, to: bytes.count, by: 4) {
            bytes[i] = red; bytes[i + 1] = green; bytes[i + 2] = blue; bytes[i + 3] = alpha
        }
        try writePNG(straight: bytes, width: side, height: side, to: url)
    }

    nonisolated static func writePNG(straight bytes: [UInt8], width: Int, height: Int, to url: URL) throws {
        let provider = try #require(CGDataProvider(data: Data(bytes) as CFData))
        let image = try #require(CGImage(
            width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4,
            space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.last.rawValue),
            provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent))
        let destination = try #require(CGImageDestinationCreateWithURL(url as CFURL, "public.png" as CFString, 1, nil))
        CGImageDestinationAddImage(destination, image, nil)
        try #require(CGImageDestinationFinalize(destination))
    }

    /// One translucent color, as a rectangle and as a picture made each way a
    /// picture is made, over one ground, under one mode.
    private final class Swatches: Sketch {
        var ground = Color.white
        var mode = BlendMode.normal
        var ink = Color(red: 1, green: 1, blue: 1, alpha: 0.5)
        var pictures: [Image] = []

        static let side = 40
        static let gap = 8

        override var canvasSize: CanvasSize { .size(Swatches.gap + 5 * (Swatches.side + Swatches.gap), Swatches.side + 2 * Swatches.gap) }

        /// The left edge of swatch `index`: 0 the rectangle, then the pictures.
        static func left(_ index: Int) -> Int { gap + index * (side + gap) }

        func makePictures(file: URL) throws {
            let side = Swatches.side
            let r = UInt8((ink.red * 255).rounded()), g = UInt8((ink.green * 255).rounded())
            let b = UInt8((ink.blue * 255).rounded()), a = UInt8((ink.alpha * 255).rounded())
            // Filled at creation.
            let filled = Image(width: side, height: side, color: ink)
            // Written pixel by pixel.
            let written = Image(width: side, height: side)
            for y in 0 ..< side { for x in 0 ..< side { written[x, y] = ink } }
            // Bytes a bitmap context would hold: each value times the coverage.
            var premultiplied = [UInt8](repeating: 0, count: side * side * 4)
            for i in stride(from: 0, to: premultiplied.count, by: 4) {
                premultiplied[i] = UInt8((Int(r) * Int(a) + 127) / 255)
                premultiplied[i + 1] = UInt8((Int(g) * Int(a) + 127) / 255)
                premultiplied[i + 2] = UInt8((Int(b) * Int(a) + 127) / 255)
                premultiplied[i + 3] = a
            }
            let wrapped = try Image(width: side, height: side, premultipliedRGBA: premultiplied)
            // A file.
            try TranslucentPictureTests.writePNG(red: r, green: g, blue: b, alpha: a, side: side, to: file)
            let loaded = try Image(contentsOf: file)
            pictures = [filled, written, wrapped, loaded]
        }

        override func draw() {
            background(ground)
            blendMode(mode)
            noStroke()
            fill(ink)
            drawRect(Double(Swatches.left(0)), Double(Swatches.gap), Double(Swatches.side), Double(Swatches.side))
            for (index, picture) in pictures.enumerated() {
                drawImage(picture, Double(Swatches.left(index + 1)), Double(Swatches.gap))
            }
        }
    }

    static let pictureNames = ["filled at creation", "written through the subscript", "premultiplied bytes", "a PNG file"]

    /// The mean of channel `c` over the middle of swatch `index`: the present
    /// dithers each pixel about its value, and a mean over 400 of them is the
    /// value.
    private static func mean(_ frame: Pixels, swatch index: Int, channel c: Int) -> Double {
        let x0 = Swatches.left(index) + 10, y0 = Swatches.gap + 10
        var sum = 0
        for y in y0 ..< y0 + 20 { for x in x0 ..< x0 + 20 { sum += frame.channel(c, x, y) } }
        return Double(sum) / 400
    }

    @Test(.enabled(if: Snapshot.hasMetal))
    func aTranslucentPictureLeavesTheLightTheEquationsGive() throws {
        let inks = [
            Color(red: 1, green: 1, blue: 1, alpha: 0.5),
            Color(red: 1, green: 0.5, blue: 0, alpha: 0.5),
            Color(red: 0.2, green: 0.4, blue: 0.8, alpha: 0.25),
            Color(red: 0.9, green: 0.9, blue: 0.2, alpha: 0.1),
        ]
        let grounds = [Color.white, Color.black, Color(red: 0.5, green: 0.5, blue: 0.5)]
        let file = ollinTempURL("translucent-swatch-\(UUID().uuidString).png")
        defer { try? FileManager.default.removeItem(at: file) }
        var worstPicture = 0.0, worstRectangle = 0.0, checked = 0
        for ink in inks {
            // The reference is taken from the bytes a picture holds, which is
            // the color a paint program would show for the file.
            let stored = [ink.red, ink.green, ink.blue].map { ($0 * 255).rounded() / 255 }
            let coverage = (ink.alpha * 255).rounded() / 255
            for ground in grounds {
                for mode in BlendMode.allCases {
                    let sketch = Swatches()
                    sketch.ground = ground
                    sketch.mode = mode
                    sketch.ink = Color(red: stored[0], green: stored[1], blue: stored[2], alpha: coverage)
                    try sketch.makePictures(file: file)
                    let frame = Pixels(try OllinApp.image(of: sketch, frame: 0))
                    let grounds = [ground.red, ground.green, ground.blue]
                    for c in 0 ..< 3 {
                        let want = Self.reference(stored[c], coverage: coverage, over: grounds[c], mode)
                        let rectangle = Self.mean(frame, swatch: 0, channel: c)
                        worstRectangle = max(worstRectangle, abs(rectangle - want))
                        #expect(abs(rectangle - want) <= 0.75,
                                "the rectangle, \(mode) over \(grounds[c]): channel \(c) reads \(rectangle), the equation gives \(want)")
                        for (index, name) in Self.pictureNames.enumerated() {
                            let got = Self.mean(frame, swatch: index + 1, channel: c)
                            // Premultiplied bytes name their color by a
                            // division, and at low coverage they name it
                            // coarsely: the reference for that picture is the
                            // color its bytes name, not the one they were
                            // rounded from.
                            var want = want
                            if index == 2 {
                                let a = (coverage * 255).rounded()
                                let byte = ((stored[c] * 255).rounded() * a / 255).rounded()
                                want = Self.reference(min(1, byte / a), coverage: coverage, over: grounds[c], mode)
                            }
                            worstPicture = max(worstPicture, abs(got - want))
                            checked += 1
                            #expect(abs(got - want) <= 1.25,
                                    "\(name), \(mode) over \(grounds[c]), ink \(stored[c]) at \(coverage): channel \(c) reads \(got), the equation gives \(want)")
                        }
                    }
                }
            }
        }
        // The claim is not vacuous: every case was read (four inks, three
        // grounds, seven modes, three channels, four pictures), and the worst
        // of them is the half code that eight stored bits leave.
        #expect(checked == 4 * 3 * 7 * 3 * 4, "\(checked) pictures were checked")
        #expect(worstRectangle <= 0.75 && worstPicture <= 1.25, "worst rectangle \(worstRectangle), worst picture \(worstPicture)")
        #expect(worstPicture > 0.05, "the pictures read exactly the equations, which eight bits cannot")
    }

    /// A white disc with a soft edge over white is white everywhere: the edge
    /// is white at less coverage over white. Stored as the encoded value times
    /// the coverage it showed a gray ring, down to 220.
    @Test(.enabled(if: Snapshot.hasMetal))
    func aSoftWhiteEdgeOverWhiteShowsNoRing() throws {
        let side = 64
        var bytes = [UInt8](repeating: 255, count: side * side * 4)
        for y in 0 ..< side {
            for x in 0 ..< side {
                let d = (pow(Double(x) - 31.5, 2) + pow(Double(y) - 31.5, 2)).squareRoot()
                let coverage = min(max((28 - d) / 12, 0), 1)
                bytes[(y * side + x) * 4 + 3] = UInt8((coverage * 255).rounded())
            }
        }
        let file = ollinTempURL("soft-disc-\(UUID().uuidString).png")
        defer { try? FileManager.default.removeItem(at: file) }
        try Self.writePNG(straight: bytes, width: side, height: side, to: file)

        final class Disc: Sketch {
            var disc: Image?
            var ground = Color.white
            override var canvasSize: CanvasSize { .square(96) }
            override func draw() {
                background(ground)
                if let disc { drawImage(disc, 16, 16) }
            }
        }
        let sketch = Disc()
        sketch.disc = try Image(contentsOf: file)
        let frame = Pixels(try OllinApp.image(of: sketch, frame: 0))
        var darkest = 255
        for y in 0 ..< 96 {
            for x in 0 ..< 96 {
                for c in 0 ..< 3 { darkest = min(darkest, frame.channel(c, x, y)) }
            }
        }
        #expect(darkest >= 253, "the darkest channel of white on white reads \(darkest)")
        // The disc is there: over black its middle is white and its edge is
        // partway, so a frame of untouched white above is not what passed.
        sketch.ground = .black
        let dark = Pixels(try OllinApp.image(of: sketch, frame: 0))
        for c in 0 ..< 3 {
            #expect(dark.channel(c, 48, 48) >= 254, "channel \(c) of the disc's middle over black reads \(dark.channel(c, 48, 48))")
            #expect((40 ... 220).contains(dark.channel(c, 48 + 22, 48)),
                    "channel \(c) of the disc's edge over black reads \(dark.channel(c, 70, 48))")
            #expect(dark.channel(c, 2, 2) <= 1)
        }
    }

    /// An opaque red pixel beside a clear one whose file keeps green under its
    /// zero coverage, drawn forty times its size: the blend between the two is
    /// red fading out, and the green nobody can see never shows.
    @Test(.enabled(if: Snapshot.hasMetal))
    func aClearPixelsHiddenColorNeverShows() throws {
        final class Pair: Sketch {
            var pair: Image?
            override var canvasSize: CanvasSize { .size(120, 60) }
            override func draw() {
                background(.black)
                if let pair { drawImage(pair, 20, 10, 80, 40) }
            }
        }
        let bytes: [UInt8] = [255, 0, 0, 255, 0, 255, 0, 0]
        let file = ollinTempURL("hidden-\(UUID().uuidString).png")
        defer { try? FileManager.default.removeItem(at: file) }
        try Self.writePNG(straight: bytes, width: 2, height: 1, to: file)
        let loaded = try Image(contentsOf: file)
        // The file does keep the green, or the test asks nothing.
        #expect(loaded.straightPixels() == bytes)
        for (name, picture) in [("bytes", try Image(width: 2, height: 1, straightRGBA: bytes)), ("a file", loaded)] {
            let sketch = Pair()
            sketch.pair = picture
            let frame = Pixels(try OllinApp.image(of: sketch, frame: 0))
            var greenest = 0, reds: [Int] = []
            for x in 0 ..< 120 {
                greenest = max(greenest, frame.channel(1, x, 30))
                reds.append(frame.channel(0, x, 30))
            }
            #expect(greenest <= 1, "\(name): green reaches \(greenest) along the blend")
            // Red is full on its own texel, gone on the clear one, and falls between.
            #expect(reds[30] >= 254 && reds[95] <= 1, "\(name): red reads \(reds[30]) and \(reds[95])")
            #expect((45 ..< 75).allSatisfy { reds[$0] >= reds[$0 + 1] - 1 }, "\(name): red does not fall across the blend")
            #expect(reds[60] > 100 && reds[60] < 230, "\(name): the middle of the blend reads \(reds[60])")
        }
    }

    // MARK: A map of numbers

    /// A map a tracker publishes is numbers, and reads as them wherever it
    /// goes. As a depth map it hides and shows a mark exactly as an opaque
    /// gray map of the same numbers does, in every pixel, the blend between
    /// two texels included: a quarter on the left, three quarters on the
    /// right, a mark at half depth across both. Drawn, one half is the middle
    /// gray over black, as it is on the opaque map.
    @Test(.enabled(if: Snapshot.hasMetal))
    func aPublishedMapReadsAsItsNumbers() throws {
        final class Scene: Sketch {
            var map: Image?
            var draws = false
            let backdrop = Image(width: 2, height: 1, color: Color(red: 0.1, green: 0.2, blue: 0.6))
            override var canvasSize: CanvasSize { .size(120, 60) }
            override func draw() {
                background(.black)
                guard let map else { return }
                if draws {
                    drawImage(map, 0, 0, 120, 60)
                    return
                }
                drawDepthScene(color: backdrop, depth: map)
                depth(0.5)
                noStroke()
                fill(.white)
                drawRect(10, 20, 100, 20)
            }
        }
        // 64 on the left half and 191 on the right, with a column of 128 at each end.
        var values: [UInt8] = [], gray: [UInt8] = []
        for _ in 0 ..< 4 {
            for x in 0 ..< 8 {
                let value: UInt8 = x == 0 || x == 7 ? 128 : x < 4 ? 64 : 191
                values.append(value)
                gray += [value, value, value, 255]
            }
        }
        let opaque = Scene(), published = Scene()
        opaque.map = try Image(width: 8, height: 4, straightRGBA: gray)
        published.map = try #require(SegmentationImages.matteImage(fromGray: values, width: 8, height: 4))
        #expect(published.map?.holdsNumbers == true)
        let a = Pixels(try OllinApp.image(of: opaque, frame: 0)), b = Pixels(try OllinApp.image(of: published, frame: 0))
        // The mark shows over the far half (the map says 0.25, which is behind
        // a mark at half depth) and is hidden by the near half (0.75).
        for (name, frame) in [("an opaque gray map", a), ("a published map", b)] {
            #expect(frame.gray(40, 30) >= 250, "\(name): the mark over the far half reads \(frame.gray(40, 30))")
            #expect(frame.gray(85, 30) <= 60, "\(name): the mark behind the near half reads \(frame.gray(85, 30))")
        }
        var differing = 0
        for i in stride(from: 0, to: a.bytes.count, by: 4) where a.bytes[i ..< i + 3] != b.bytes[i ..< i + 3] { differing += 1 }
        #expect(differing == 0, "\(differing) pixels differ between the two maps as depth")

        // Drawn over black, both show the number as its gray: 128 is 128.
        opaque.draws = true
        published.draws = true
        let c = Pixels(try OllinApp.image(of: opaque, frame: 0)), d = Pixels(try OllinApp.image(of: published, frame: 0))
        for (name, frame) in [("the opaque gray map", c), ("the published map", d)] {
            #expect(abs(frame.gray(3, 30) - 128) <= 2, "\(name): one half draws as \(frame.gray(3, 30))")
            #expect(abs(frame.gray(35, 30) - 64) <= 2 && abs(frame.gray(85, 30) - 191) <= 2,
                    "\(name): a quarter draws as \(frame.gray(35, 30)), three quarters as \(frame.gray(85, 30))")
        }
        differing = 0
        for i in stride(from: 0, to: c.bytes.count, by: 4) where c.bytes[i ..< i + 3] != d.bytes[i ..< i + 3] { differing += 1 }
        #expect(differing == 0, "\(differing) pixels differ between the two maps drawn over black")
    }

    // MARK: The pixels

    /// A color written through the subscript reads back as written, at every
    /// coverage: the picture holds the color and the coverage side by side.
    @Test func aColorWrittenReadsBackAsWrittenAtEveryCoverage() {
        let image = Image(width: 256, height: 1)
        var worst = 0.0, worstAt = (0, 0)
        for coverage in [1, 2, 5, 26, 64, 128, 230, 254, 255] {
            for value in 0 ..< 256 {
                let written = Color(red: Double(value) / 255, green: Double(255 - value) / 255,
                                    blue: Double((value * 7) % 256) / 255, alpha: Double(coverage) / 255)
                image[value, 0] = written
                let read = image[value, 0]
                let error = max(abs(read.red - written.red), abs(read.green - written.green),
                                abs(read.blue - written.blue), abs(read.alpha - written.alpha)) * 255
                if error > worst { worst = error; worstAt = (value, coverage) }
            }
        }
        #expect(worst < 1e-6, "worst round trip is \(worst) steps of 1/255, at value \(worstAt.0), coverage \(worstAt.1)")
    }

    /// A file's translucent pixels read back as the file stores them, down to
    /// the lowest coverage.
    @Test func aFilesTranslucentPixelsReadBackAsStored() throws {
        let coverages: [UInt8] = [1, 2, 3, 5, 26, 64, 128, 254, 255]
        var bytes = [UInt8](repeating: 0, count: 256 * coverages.count * 4)
        for (row, coverage) in coverages.enumerated() {
            for x in 0 ..< 256 {
                let i = (row * 256 + x) * 4
                bytes[i] = UInt8(x); bytes[i + 1] = UInt8(255 - x); bytes[i + 2] = UInt8((x * 7) % 256); bytes[i + 3] = coverage
            }
        }
        let file = ollinTempURL("stored-\(UUID().uuidString).png")
        defer { try? FileManager.default.removeItem(at: file) }
        try Self.writePNG(straight: bytes, width: 256, height: coverages.count, to: file)
        let image = try Image(contentsOf: file)
        var wrong = 0, worst = 0.0
        for (row, coverage) in coverages.enumerated() {
            for x in 0 ..< 256 {
                let color = image[x, row]
                let error = max(abs(color.red * 255 - Double(x)), abs(color.green * 255 - Double(255 - x)),
                                abs(color.blue * 255 - Double((x * 7) % 256)), abs(color.alpha * 255 - Double(coverage)))
                if error > 1e-6 { wrong += 1; worst = max(worst, error) }
            }
        }
        #expect(wrong == 0, "\(wrong) pixels read back off the file's values, by up to \(worst) steps of 1/255")
    }
}

/// The bytes behind a picture: what the CPU holds, what a color texture is
/// given, and what a data texture is given.
@Suite
struct PictureStorageTests {

    private static func light(_ encoded: Double) -> Double {
        encoded <= 0.04045 ? encoded / 12.92 : pow((encoded + 0.055) / 1.055, 2.4)
    }

    private static func encoded(_ light: Double) -> Double {
        light <= 0.0031308 ? light * 12.92 : 1.055 * pow(light, 1 / 2.4) - 0.055
    }

    /// The table holds, for every value at every coverage, the light times the
    /// coverage under the curve, to the nearest byte: so the light a sampler
    /// decodes is within half a display code of the true product, where the
    /// encoded value times the coverage is off by up to 73.
    @Test func theTableHoldsLightTimesCoverageForEveryPair() {
        let table = Image.weightedByte
        #expect(table.count == 65_536)
        var worst = 0.0, worstOld = 0.0
        for coverage in 0 ..< 256 {
            for value in 0 ..< 256 {
                let stored = Double(table[coverage << 8 | value])
                let want = Self.encoded(Self.light(Double(value) / 255) * Double(coverage) / 255) * 255
                worst = max(worst, abs(stored - want))
                // What an 8-bit premultiplied bitmap holds in its place.
                let old = (Double(value) * Double(coverage) / 255).rounded()
                worstOld = max(worstOld, abs(old - want))
            }
        }
        #expect(worst <= 0.5 + 1e-9, "the table is off by up to \(worst) codes")
        #expect(worstOld > 70, "the layout it replaces was off by up to \(worstOld) codes")
        for value in 0 ..< 256 {
            #expect(table[255 << 8 | value] == UInt8(value))
            #expect(table[value] == 0)
        }
        // More coverage or a brighter value never stores less.
        for coverage in 1 ..< 256 {
            for value in 1 ..< 256 {
                #expect(table[coverage << 8 | value] >= table[coverage << 8 | (value - 1)])
                #expect(table[coverage << 8 | value] >= table[(coverage - 1) << 8 | value])
            }
        }
    }

    /// One translucent pixel anywhere is found, at the ends of a buffer and
    /// either side of where the scan folds its blocks.
    @Test func oneTranslucentPixelAnywhereIsFound() {
        for pixels in [1, 2, 4095, 4096, 4097, 8192, 10_000] {
            var bytes = [UInt8](repeating: 255, count: pixels * 4)
            #expect(bytes.withUnsafeBytes(Image.isOpaque), "\(pixels) opaque pixels")
            for at in Set([0, pixels / 2, 4095, 4096, pixels - 1]).filter({ $0 < pixels }) {
                bytes[at * 4 + 3] = 254
                #expect(!bytes.withUnsafeBytes(Image.isOpaque), "pixel \(at) of \(pixels)")
                bytes[at * 4 + 3] = 255
                // A color byte under 255 is not coverage.
                bytes[at * 4] = 0
                #expect(bytes.withUnsafeBytes(Image.isOpaque), "a dark opaque pixel at \(at) of \(pixels)")
                bytes[at * 4] = 255
            }
        }
        #expect([UInt8]().withUnsafeBytes(Image.isOpaque))
        // Bytes that do not start on a word are read all the same.
        var odd = [UInt8](repeating: 255, count: 1 + 5000 * 4)
        #expect(odd.withUnsafeBytes { Image.isOpaque(UnsafeRawBufferPointer(rebasing: $0[1...])) })
        odd[1 + 4999 * 4 + 3] = 0
        #expect(!odd.withUnsafeBytes { Image.isOpaque(UnsafeRawBufferPointer(rebasing: $0[1...])) })
    }

    /// The three layouts convert as they say: straight to premultiplied
    /// multiplies each value by the coverage, the way back divides it out, and
    /// opaque pixels are the same bytes in all three. A bitmap's bytes reach a
    /// texture's in one pass that agrees with the two it stands for.
    @Test func theLayoutsConvertAsTheySay() {
        var straight: [UInt8] = []
        for coverage in [0, 1, 26, 128, 254, 255] {
            for value in stride(from: 0, through: 255, by: 15) {
                straight += [UInt8(value), UInt8(255 - value), 200, UInt8(coverage)]
            }
        }
        let premultiplied = Image.premultipliedBytes(ofStraight: straight)
        let weighted = Image.weightedBytes(ofStraight: straight)
        for i in stride(from: 0, to: straight.count, by: 4) {
            let a = Int(straight[i + 3])
            #expect(premultiplied[i + 3] == straight[i + 3] && weighted[i + 3] == straight[i + 3])
            for c in 0 ..< 3 {
                #expect(Int(premultiplied[i + c]) == (Int(straight[i + c]) * a + 127) / 255)
                #expect(weighted[i + c] == Image.weightedByte[a << 8 | Int(straight[i + c])])
                if a == 255 { #expect(premultiplied[i + c] == straight[i + c] && weighted[i + c] == straight[i + c]) }
                if a == 0 { #expect(premultiplied[i + c] == 0 && weighted[i + c] == 0) }
            }
        }
        // And back: exact where the pixel is opaque, within half a step of the
        // coverage's own grain where it is not, nothing where there is none.
        let back = Image.straightBytes(ofPremultiplied: premultiplied)
        for i in stride(from: 0, to: straight.count, by: 4) {
            let a = Double(straight[i + 3])
            for c in 0 ..< 3 {
                if a == 0 { #expect(back[i + c] == 0); continue }
                #expect(abs(Double(back[i + c]) - Double(straight[i + c])) <= 127.5 / a + 0.5)
            }
        }
        // Dividing and multiplying again gives the bitmap's bytes back.
        #expect(Image.premultipliedBytes(ofStraight: back) == premultiplied)
        // The one pass from a bitmap's bytes is the two passes it stands for,
        // for every byte a bitmap can hold.
        var every: [UInt8] = []
        for coverage in 0 ..< 256 {
            for value in stride(from: 0, through: coverage, by: 1) {
                every += [UInt8(value), UInt8(coverage - value), UInt8(value / 2), UInt8(coverage)]
            }
        }
        #expect(Image.weightedBytes(ofPremultiplied: every)
                    == Image.weightedBytes(ofStraight: Image.straightBytes(ofPremultiplied: every)))
        let opaque: [UInt8] = [10, 20, 30, 255, 200, 100, 50, 255]
        #expect(Image.straightBytes(ofPremultiplied: opaque) == opaque)
        #expect(Image.weightedBytes(ofPremultiplied: opaque) == opaque)
    }

    /// Bytes handed over straight are the picture's pixels as they are;
    /// premultiplied bytes of the same color give the same picture, as nearly
    /// as they name it.
    @Test func straightBytesAreThePicturesOwn() throws {
        let straight: [UInt8] = [200, 100, 50, 128,  255, 255, 255, 3,  40, 80, 120, 255,  9, 9, 9, 0]
        let image = try Image(width: 4, height: 1, straightRGBA: straight)
        #expect(image.straightPixels() == straight)
        #expect(image[0, 0] == Color(red: 200.0 / 255, green: 100.0 / 255, blue: 50.0 / 255, alpha: 128.0 / 255))
        #expect(image[1, 0] == Color(red: 1, green: 1, blue: 1, alpha: 3.0 / 255))
        // No coverage is no color.
        #expect(image[3, 0] == .clear)
        // What a transform written against a bitmap's layout is handed.
        #expect(image.premultipliedPixels() == Image.premultipliedBytes(ofStraight: straight))

        let wrapped = try Image(width: 4, height: 1, premultipliedRGBA: Image.premultipliedBytes(ofStraight: straight))
        #expect(wrapped[2, 0] == image[2, 0])
        #expect(abs(wrapped[0, 0].red - image[0, 0].red) * 255 <= 1)
        #expect(wrapped[0, 0].alpha == image[0, 0].alpha)
        #expect(wrapped[3, 0] == .clear)

        // An opaque picture's two reads are the same bytes.
        let solid = try Image(width: 2, height: 1, premultipliedRGBA: [10, 20, 30, 255, 200, 100, 50, 255])
        #expect(solid.straightPixels() == solid.premultipliedPixels())

        // Bytes that are no picture are refused before anything is done with them.
        #expect(throws: FileError.self) { _ = try Image(width: 4, height: 1, straightRGBA: [1, 2, 3]) }
        #expect(throws: FileError.self) { _ = try Image(width: 0, height: 1, straightRGBA: []) }
        #expect(throws: FileError.self) { _ = try Image(width: 1, height: 1, premultipliedRGBA: [9, 9, 9, 40, 1, 1, 1, 1]) }
    }

    /// Bytes handed over premultiplied are kept as handed over until a pixel
    /// is read: a reader of the bitmap's layout gets them back to the byte,
    /// the texture is the same before the read and after it, and the read
    /// itself is of straight color. Reading the picture as a map is such a
    /// read: its numbers are the straight ones, with the coverage apart.
    @Test(.enabled(if: Snapshot.hasMetal))
    func bytesHandedOverPremultipliedAreStraightenedOnTheirFirstRead() throws {
        let device = try #require(MTLCreateSystemDefaultDevice())
        // (200, 100, 50) at half coverage, white at a hundredth, an opaque pixel, a clear one.
        let handed: [UInt8] = [100, 50, 25, 128,  3, 3, 3, 3,  40, 80, 120, 255,  0, 0, 0, 0]
        let unread = try Image(width: 4, height: 1, premultipliedRGBA: handed)
        #expect(unread.premultipliedPixels() == handed)
        let before = Self.bytes(of: try #require(unread.texture(for: device)))
        #expect(before == Image.weightedBytes(ofPremultiplied: handed))
        // Nothing has read a pixel yet, and its CGImage says so.
        #expect(unread.currentCGImage().alphaInfo == .premultipliedLast)
        let straight: [UInt8] = [199, 100, 50, 128,  255, 255, 255, 3,  40, 80, 120, 255,  0, 0, 0, 0]
        #expect(Self.bytes(of: try #require(unread.linearTexture(for: device))) == straight)

        let read = try Image(width: 4, height: 1, premultipliedRGBA: handed)
        // Exactly the color the bytes name, to the nearest step: 100 / 128 of 255 is 199.2.
        let half = read[0, 0]
        #expect(abs(half.red * 255 - 199) < 1e-6 && abs(half.green * 255 - 100) < 1e-6 && abs(half.blue * 255 - 50) < 1e-6)
        #expect(abs(half.alpha * 255 - 128) < 1e-6)
        #expect(read[1, 0] == Color(red: 1, green: 1, blue: 1, alpha: 3.0 / 255))
        #expect(read[2, 0] == Color(red: 40.0 / 255, green: 80.0 / 255, blue: 120.0 / 255, alpha: 1))
        #expect(read.straightPixels() == straight)
        // The same picture after the read: the same texture, the same numbers.
        #expect(Self.bytes(of: try #require(read.texture(for: device))) == before)
        #expect(read.premultipliedPixels() == handed)
        #expect(Self.bytes(of: try #require(read.linearTexture(for: device))) == straight)
        // And its CGImage says its bytes are the straight ones from the read on.
        #expect(read.currentCGImage().alphaInfo == .last)

        // One picture through all of it: textures made, a pixel read, the same
        // textures still; then a pixel written, and both made again from the
        // straight buffer.
        let one = try Image(width: 4, height: 1, premultipliedRGBA: handed)
        _ = one.texture(for: device)
        _ = one.linearTexture(for: device)
        _ = one[0, 0]
        #expect(Self.bytes(of: try #require(one.texture(for: device))) == before)
        #expect(Self.bytes(of: try #require(one.linearTexture(for: device))) == straight)
        one[3, 0] = Color(red: 1, green: 1, blue: 1, alpha: 128.0 / 255)
        #expect(Self.bytes(of: try #require(one.texture(for: device)))
                    == Array(before[0 ..< 12]) + [188, 188, 188, 128])
        #expect(Self.bytes(of: try #require(one.linearTexture(for: device)))
                    == Array(straight[0 ..< 12]) + [255, 255, 255, 128])
    }

    /// A picture that only exists premultiplied (one a bitmap context made)
    /// reads back as the straight color its bytes name, and its opaque pixels
    /// exactly.
    @Test func aContextMadePictureReadsBackStraight() throws {
        let context = try #require(CGContext(data: nil, width: 2, height: 1, bitsPerComponent: 8, bytesPerRow: 8,
                                             space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                             bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        let bytes = try #require(context.data).assumingMemoryBound(to: UInt8.self)
        // Row 0, two pixels: (200, 100, 50) at half coverage, premultiplied; then opaque.
        bytes[0] = 100; bytes[1] = 50; bytes[2] = 25; bytes[3] = 128
        bytes[4] = 40; bytes[5] = 80; bytes[6] = 120; bytes[7] = 255
        let image = Image(cgImage: try #require(context.makeImage()))
        let half = image[0, 0], solid = image[1, 0]
        // A step of 1/255, where the division's own quotient is 199.2, 99.6, 49.8.
        #expect(abs(half.red * 255 - 199) < 1e-6 && abs(half.green * 255 - 100) < 1e-6 && abs(half.blue * 255 - 50) < 1e-6)
        #expect(abs(half.alpha * 255 - 128) < 1e-6)
        #expect(solid == Color(red: 40.0 / 255, green: 80.0 / 255, blue: 120.0 / 255, alpha: 1))
    }

    /// A picture in a space the straight read refuses (a PQ source) still
    /// arrives straight on the CPU and weighted in its texture: the bitmap a
    /// context draws has the coverage divided back out. Two pixels of one
    /// color, the first at half coverage, read as one color.
    @Test(.enabled(if: Snapshot.hasMetal))
    func aSourceTheStraightReadRefusesIsStillStraightAndWeighted() throws {
        let space = try #require(CGColorSpace(name: CGColorSpace.itur_2100_PQ))
        // Eight bits a channel: a deeper source is held as light and never
        // comes this way (`ImageLightTests`).
        let values: [UInt8] = [117, 78, 39, 128,  117, 78, 39, 255]
        let provider = try #require(CGDataProvider(data: Data(values) as CFData))
        let source = try #require(CGImage(
            width: 2, height: 1, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: 8, space: space,
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.last.rawValue),
            provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent))
        // The premise: this is a source the straight read refuses, kept as bytes.
        #expect(Image.straightBytes(of: source) == nil)

        let image = Image(cgImage: source)
        #expect(!image.holdsLight)
        let half = image[0, 0], solid = image[1, 0]
        #expect(abs(half.alpha * 255 - 128) < 1e-6 && solid.alpha == 1)
        // The color is a color: red well up, blue down, and not a gray.
        #expect(solid.red > 0.3 && solid.red > solid.green + 0.1 && solid.green > solid.blue + 0.03, "\(solid)")
        for (a, b) in [(half.red, solid.red), (half.green, solid.green), (half.blue, solid.blue)] {
            #expect(abs(a - b) * 255 <= 2, "at half coverage a channel reads \(a * 255), opaque \(b * 255)")
        }

        // The texture of a fresh picture (its pixels never read): blue first.
        let device = try #require(MTLCreateSystemDefaultDevice())
        let texture = try #require(Image(cgImage: source).texture(for: device))
        #expect(texture.pixelFormat == .bgra8Unorm_srgb)
        let stored = Self.bytes(of: texture)
        // The opaque texel is the color the CPU reads, with blue and red in
        // their own places, so a black texture or a swapped one fails here.
        let opaque = [solid.blue, solid.green, solid.red].map { Int(($0 * 255).rounded()) }
        for channel in 0 ..< 3 {
            #expect(abs(Int(stored[4 + channel]) - opaque[channel]) <= 1,
                    "channel \(channel) of the opaque texel stores \(stored[4 + channel]), the picture reads \(opaque[channel])")
            let want = Int(Image.weightedByte[128 << 8 | opaque[channel]])
            #expect(abs(Int(stored[channel]) - want) <= 2,
                    "channel \(channel) stores \(stored[channel]) at half coverage, \(want) is \(opaque[channel]) weighted")
        }
        #expect(stored[3] == 128 && stored[7] == 255)
    }

    // MARK: The textures

    private static func bytes(of texture: MTLTexture) -> [UInt8] {
        var out = [UInt8](repeating: 0, count: texture.width * texture.height * 4)
        out.withUnsafeMutableBytes { raw in
            texture.getBytes(raw.baseAddress!, bytesPerRow: texture.width * 4,
                             from: MTLRegionMake2D(0, 0, texture.width, texture.height), mipmapLevel: 0)
        }
        return out
    }

    /// A color texture holds each translucent pixel weighted, and an opaque
    /// one as it is. The data texture holds the numbers themselves, the
    /// coverage beside them and in none of them, in a format that decodes
    /// nothing.
    @Test(.enabled(if: Snapshot.hasMetal))
    func aColorTextureIsWeightedAndADataTextureHoldsTheNumbers() throws {
        let device = try #require(MTLCreateSystemDefaultDevice())
        let straight: [UInt8] = [255, 255, 255, 128,  200, 100, 50, 26,  40, 80, 120, 255,  90, 90, 90, 0]
        let weighted: [UInt8] = [188, 188, 188, 128,
                                 Image.weightedByte[26 << 8 | 200], Image.weightedByte[26 << 8 | 100],
                                 Image.weightedByte[26 << 8 | 50], 26,
                                 40, 80, 120, 255,  0, 0, 0, 0]
        let bitmap: [UInt8] = [128, 128, 128, 128,  20, 10, 5, 26,  40, 80, 120, 255,  0, 0, 0, 0]
        #expect(Image.weightedByte[128 << 8 | 255] == 188)
        #expect(Image.premultipliedBytes(ofStraight: straight) == bitmap)

        // Authored, and from a file of the same bytes.
        let authored = try Image(width: 4, height: 1, straightRGBA: straight)
        let file = ollinTempURL("storage-\(UUID().uuidString).png")
        defer { try? FileManager.default.removeItem(at: file) }
        try TranslucentPictureTests.writePNG(straight: straight, width: 4, height: 1, to: file)
        let loaded = try Image(contentsOf: file)

        for (name, image) in [("authored", authored), ("loaded", loaded)] {
            let color = try #require(image.texture(for: device))
            #expect(color.pixelFormat == .rgba8Unorm_srgb, "\(name): \(color.pixelFormat.rawValue)")
            #expect(Self.bytes(of: color) == weighted, "\(name): the color texture holds \(Self.bytes(of: color))")
            let data = try #require(image.linearTexture(for: device))
            #expect(data.pixelFormat == .rgba8Unorm, "\(name): \(data.pixelFormat.rawValue)")
            #expect(Self.bytes(of: data) == straight, "\(name): the data texture holds \(Self.bytes(of: data))")
        }

        // An opaque picture's color texture is its own bytes, by either door.
        let solid: [UInt8] = [10, 20, 30, 255,  200, 100, 50, 255]
        let opaque = try Image(width: 2, height: 1, premultipliedRGBA: solid)
        #expect(Self.bytes(of: try #require(opaque.texture(for: device))) == solid)
        #expect(Self.bytes(of: try #require(opaque.linearTexture(for: device))) == solid)
    }

    /// A map of numbers keeps its bytes in both textures, by every route: as
    /// published, after a pixel is read and one written, and as the copy a
    /// crop or a resize makes.
    @Test(.enabled(if: Snapshot.hasMetal))
    func aMapOfNumbersKeepsItsBytesInBothTextures() throws {
        let device = try #require(MTLCreateSystemDefaultDevice())
        let values: [UInt8] = [0, 1, 64, 128, 191, 255]
        let bytes = values.flatMap { [$0, $0, $0, $0] }
        let map = try #require(SegmentationImages.matteImage(fromGray: values, width: 6, height: 1))
        #expect(map.holdsNumbers)
        #expect(Self.bytes(of: try #require(map.texture(for: device))) == bytes)
        #expect(Self.bytes(of: try #require(map.linearTexture(for: device))) == bytes)
        #expect(map.premultipliedPixels() == bytes)
        // A picture of white at those coverages, by the door a picture takes,
        // is weighed: the two are different things, and the test would pass
        // on neither if they were one.
        let veil = try Image(width: 6, height: 1, premultipliedRGBA: bytes)
        #expect(!veil.holdsNumbers)
        #expect(Self.bytes(of: try #require(veil.texture(for: device)))[12 ..< 16] == [188, 188, 188, 128])

        // Read as a color it is white at the value's alpha; written back, the
        // textures are made again and hold the same numbers.
        #expect(map[3, 0] == Color(red: 1, green: 1, blue: 1, alpha: 128.0 / 255))
        map[0, 0] = .clear
        #expect(Self.bytes(of: try #require(map.texture(for: device))) == bytes)
        #expect(Self.bytes(of: try #require(map.linearTexture(for: device))) == bytes)

        // A crop is a map, with the bytes of its part; a resize is a map.
        let part = map.cropped(x: 2, y: 0, width: 3, height: 1)
        #expect(part.holdsNumbers)
        #expect(Self.bytes(of: try #require(part.linearTexture(for: device))) == Array(bytes[8 ..< 20]))
        let stored = Self.bytes(of: try #require(part.texture(for: device)))
        // The decoded route uploads blue first; these are grays, so the order does not show.
        #expect(stored == Array(bytes[8 ..< 20]), "the crop's color texture holds \(stored)")
        #expect(map.resized(width: 12, height: 2).holdsNumbers)
        #expect(!veil.cropped(x: 2, y: 0, width: 3, height: 1).holdsNumbers)
    }

    /// A translucent pixel written into an opaque picture is weighed on the
    /// next upload: the picture stops being taken for opaque.
    @Test(.enabled(if: Snapshot.hasMetal))
    func aTranslucentWriteIntoAnOpaquePictureIsWeighed() throws {
        let device = try #require(MTLCreateSystemDefaultDevice())
        for (name, image) in [("filled", Image(width: 2, height: 1, color: .white)),
                              ("bytes", try Image(width: 2, height: 1, straightRGBA: [255, 255, 255, 255, 255, 255, 255, 255])),
                              ("a bitmap's bytes", try Image(width: 2, height: 1, premultipliedRGBA: [255, 255, 255, 255, 255, 255, 255, 255]))] {
            // Uploaded once as the opaque picture it is, to both textures.
            #expect(Self.bytes(of: try #require(image.texture(for: device))) == [255, 255, 255, 255, 255, 255, 255, 255])
            #expect(Self.bytes(of: try #require(image.linearTexture(for: device))) == [255, 255, 255, 255, 255, 255, 255, 255])
            image[0, 0] = Color(red: 1, green: 1, blue: 1, alpha: 128.0 / 255)
            #expect(Self.bytes(of: try #require(image.texture(for: device))) == [188, 188, 188, 128, 255, 255, 255, 255],
                    "\(name): after a half-clear write the texture holds \(Self.bytes(of: image.texture(for: device)!))")
            #expect(Self.bytes(of: try #require(image.linearTexture(for: device))) == [255, 255, 255, 128, 255, 255, 255, 255])
        }
    }
}
