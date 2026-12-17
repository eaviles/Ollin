import CoreGraphics
import Foundation
import ImageIO
import Metal
@testable import Ollin
import Testing

/// What a file holds past eight bits of sRGB reaches the picture: the steps of
/// a 16-bit file, the colors of a wide one, the highlights of an HDR one.
///
/// The references are from outside the picture path: the sRGB curve and the
/// published Display P3 matrix evaluated here, the PQ curve of SMPTE ST 2084
/// with its reference white at 203 cd/m² (ITU-R BT.2408), and a rectangle
/// filled with the same color on the same canvas, which no picture code draws.
@Suite
@MainActor
struct ImageLightTests {

    nonisolated private static func light(_ encoded: Double) -> Double {
        encoded <= 0.04045 ? encoded / 12.92 : pow((encoded + 0.055) / 1.055, 2.4)
    }

    /// The light of a Display P3 color in sRGB's primaries.
    nonisolated private static func lightOfP3(_ r: Double, _ g: Double, _ b: Double) -> [Double] {
        let (r, g, b) = (light(r), light(g), light(b))
        return [1.2249402 * r - 0.2249402 * g, -0.0420570 * r + 1.0420570 * g, -0.0196376 * r - 0.0786360 * g + 1.0982736 * b]
    }

    nonisolated private static let p3 = CGColorSpace(name: CGColorSpace.displayP3)!

    /// An opaque 8-bit file of one color in `space`.
    private static func flat(_ color: [UInt8], in space: CGColorSpace, side: Int = 16, as type: String = "public.png") throws -> Data {
        let bytes: [UInt8] = PictureFile.pixels(side * side) { _ in color + [255] }
        return try PictureFile.data(PictureFile.image(bytes, width: side, height: side,
                                                      layout: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
                                                      space: space), as: type)
    }

    /// A 16-bit gray-in-RGB PQ file of one luminance.
    private static func pqFile(_ nits: Double, side: Int = 16) throws -> Data {
        let code = UInt16((PictureFile.pq(nits) * 65_535).rounded())
        return try PictureFile.data(PictureFile.image(words: [UInt16](repeating: code, count: side * side * 3), width: side,
                                                      height: side, channels: 3,
                                                      space: CGColorSpace(name: CGColorSpace.itur_2100_PQ)!), as: "public.png")
    }

    /// Level `level` of a picture's color texture as light times coverage.
    private static func texels(_ picture: Image, level: Int = 0) throws -> [SIMD4<Double>] {
        let device = try #require(MTLCreateSystemDefaultDevice())
        let texture = try #require(picture.texture(for: device))
        try #require(texture.pixelFormat == .rgba16Float)
        let w = max(1, texture.width >> level), h = max(1, texture.height >> level)
        var out = [Float16](repeating: 0, count: w * h * 4)
        out.withUnsafeMutableBytes {
            texture.getBytes($0.baseAddress!, bytesPerRow: w * 8, from: MTLRegionMake2D(0, 0, w, h), mipmapLevel: level)
        }
        return stride(from: 0, to: out.count, by: 4).map { i in
            SIMD4(Double(out[i]), Double(out[i + 1]), Double(out[i + 2]), Double(out[i + 3]))
        }
    }

    /// A frame's pixel at `x`, `y` in extended linear Display P3.
    private static func pixel(_ frame: CGImage, _ x: Int, _ y: Int) throws -> [Double] {
        let context = try #require(CGContext(
            data: nil, width: frame.width, height: frame.height, bitsPerComponent: 32, bytesPerRow: frame.width * 16,
            space: CGColorSpace(name: CGColorSpace.extendedLinearDisplayP3)!,
            bitmapInfo: CGBitmapInfo.floatComponents.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
                | CGImageAlphaInfo.premultipliedLast.rawValue))
        context.draw(frame, in: CGRect(x: 0, y: 0, width: frame.width, height: frame.height))
        let values = try #require(context.data).assumingMemoryBound(to: Float.self)
        return (0 ..< 3).map { Double(values[(y * frame.width + x) * 4 + $0]) }
    }

    // MARK: Depth

    /// 1,024 codes a 16-bit file tells apart, all of them within four 8-bit
    /// steps of black.
    private static func darkRamp() throws -> Image {
        let words: [UInt16] = PictureFile.pixels(1_024) { [UInt16](repeating: UInt16($0), count: 3) }
        return try Image(data: PictureFile.data(PictureFile.image(words: words, width: 1_024, height: 1, channels: 3), as: "public.png"))
    }

    @Test func aSixteenBitFileKeepsItsSteps() throws {
        let ramp = try Self.darkRamp()
        var read: Set<Double> = [], worst = 0.0
        for x in 0 ..< 1_024 {
            let got = ramp[x, 0].green
            read.insert(got)
            worst = max(worst, abs(got * 65_535 - Double(x)))
        }
        #expect(read.count > 900, "\(read.count) steps of 1,024 were told apart")
        #expect(worst < 0.6, "a code came back \(worst) codes off")
    }

    @Test(.enabled(if: Snapshot.hasMetal))
    func aSixteenBitFilesTextureHoldsItsLight() throws {
        let texels = try Self.texels(Self.darkRamp())
        for x in 0 ..< 1_024 {
            let want = Self.light(Double(x) / 65_535)
            #expect(abs(texels[x].x - want) <= max(want * 0.001, 1e-7) && texels[x].w == 1)
        }
    }

    /// A 16-bit file with coverage: the color comes back at every coverage, and
    /// the texture holds its light times it.
    @Test(.enabled(if: Snapshot.hasMetal))
    func aTranslucentSixteenBitFileHoldsLightTimesCoverage() throws {
        let words: [UInt16] = PictureFile.pixels(64) { [40_000, 20_000, 1_000, UInt16(($0 + 1) * 1_000)] }
        let picture = try Image(data: PictureFile.data(
            PictureFile.image(words: words, width: 64, height: 1, channels: 4, alpha: .last), as: "public.png"))
        let texels = try Self.texels(picture)
        for x in 0 ..< 64 {
            let coverage = Double((x + 1) * 1_000) / 65_535, got = picture[x, 0]
            #expect(abs(got.red - 40_000.0 / 65_535) < 0.0005 && abs(got.blue - 1_000.0 / 65_535) < 0.0005)
            #expect(abs(got.alpha - coverage) < 0.0005)
            #expect(abs(texels[x].x - Self.light(40_000.0 / 65_535) * coverage) < 0.0005)
        }
    }

    // MARK: Colors outside sRGB

    @Test(arguments: [ColorOutput.wide, .extended])
    func aWideFileKeepsItsColorsForAnOutputThatShowsThem(output: ColorOutput) throws {
        for color in [[0, 255, 0], [255, 0, 0], [20, 200, 90], [255, 255, 255]] as [[UInt8]] {
            let picture = try Image(data: Self.flat(color, in: Self.p3), for: output)
            let want = Self.lightOfP3(Double(color[0]) / 255, Double(color[1]) / 255, Double(color[2]) / 255)
            let got = picture[3, 3].linearRGB
            for channel in 0 ..< 3 { #expect(abs(got[channel] - want[channel]) < 0.001, "\(color) channel \(channel)") }
        }
    }

    /// For an ordinary sketch such a file is what it always was: cut to sRGB in
    /// eight bits, the bytes the system's own draw into an sRGB bitmap leaves,
    /// and no component a sketch does not expect.
    @Test(.enabled(if: Snapshot.hasMetal))
    func aWideFileIsCutToSRGBForAnOrdinarySketch() throws {
        var bytes: [UInt8] = []
        for y in 0 ..< 16 { for x in 0 ..< 16 { bytes += [UInt8(x * 17), UInt8(y * 17), UInt8(255 - x * 17), 255] } }
        let file = try PictureFile.data(
            PictureFile.image(bytes, width: 16, height: 16, layout: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
                              space: Self.p3), as: "public.png")
        let picture = try Image(data: file)
        let device = try #require(MTLCreateSystemDefaultDevice())
        let texture = try #require(picture.texture(for: device))
        #expect(texture.pixelFormat == .bgra8Unorm_srgb)
        let context = try #require(CGContext(data: nil, width: 16, height: 16, bitsPerComponent: 8, bytesPerRow: 64,
                                             space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                             bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.draw(picture.cgImage, in: CGRect(x: 0, y: 0, width: 16, height: 16))
        let want = UnsafeBufferPointer(start: try #require(context.data).assumingMemoryBound(to: UInt8.self), count: 1_024)
        let levels = try ImageLevelTests.levels(of: texture, on: device)
        #expect(levels[0] == Array(want))
        for y in 0 ..< 16 { for x in 0 ..< 16 { #expect(!picture[x, y].isOutsideSRGB) } }
    }

    /// A sketch that says its canvas is wide loads what it can show, and draws
    /// it as a rectangle of the same color is drawn.
    @Test(.enabled(if: Snapshot.hasMetal), arguments: [ColorOutput.standard, .wide, .extended])
    func aPictureLoadedInASketchMatchesARectangleOfItsColor(output: ColorOutput) throws {
        final class Beside: Sketch {
            var output = ColorOutput.standard
            var path = ""
            var picture: Image!
            override var colorOutput: ColorOutput { output }
            override var canvasSize: CanvasSize { .size(64, 32) }
            override func setup() throws { picture = try loadImage(path) }
            override func draw() {
                background(.black)
                noStroke()
                fill(Color(displayP3: 0, green: 1, blue: 0))
                drawRect(0, 0, 32, 32)
                drawImage(picture, 32, 0, 32, 32)
            }
        }
        let url = ollinTempURL("beside-\(output).png")
        try Self.flat([0, 255, 0], in: Self.p3).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        let sketch = Beside()
        sketch.output = output
        sketch.path = url.path
        let frame = try OllinApp.image(of: sketch)
        let rectangle = try Self.pixel(frame, 16, 16), picture = try Self.pixel(frame, 48, 16)
        for channel in 0 ..< 3 {
            #expect(abs(rectangle[channel] - picture[channel]) < 0.003, "channel \(channel): \(rectangle) beside \(picture)")
        }
        // On a wide canvas that is P3's own green, and on an ordinary one it
        // is not, or the comparison says nothing.
        #expect((picture[0] < 0.01 && picture[1] > 0.99) == (output != .standard), "\(picture)")
        #expect(sketch.picture.madeFor == output)
    }

    // MARK: Brighter than white

    @Test func anHDRFileKeepsItsHighlightsForAnOutputThatShowsThem() throws {
        for nits in [50.0, 203, 600, 1_000, 4_000] {
            let picture = try Image(data: Self.pqFile(nits), for: .extended)
            #expect(abs(picture[2, 2].linearRGB.y - nits / 203) < nits / 203 * 0.004, "\(nits) cd/m2")
        }
    }

    /// For the other outputs an HDR file is brought under white, at its full
    /// depth, by the same curve an 8-bit draw of it takes.
    @Test(arguments: [ColorOutput.standard, .wide])
    func anHDRFileIsBroughtUnderWhiteForTheOthers(output: ColorOutput) throws {
        var last = -1.0
        for nits in [1.0, 10, 100, 203, 600, 1_000] {
            let data = try Self.pqFile(nits)
            let picture = try Image(data: data, for: output)
            let got = picture[2, 2].green
            #expect(got <= 1 && got > last, "\(nits) cd/m2 is \(got) after \(last)")
            last = got
            let context = try #require(CGContext(data: nil, width: 16, height: 16, bitsPerComponent: 8, bytesPerRow: 64,
                                                 space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                                 bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
            context.draw(picture.cgImage, in: CGRect(x: 0, y: 0, width: 16, height: 16))
            let byte = try #require(context.data).load(as: UInt8.self)
            #expect(abs(got * 255 - Double(byte)) < 1)
        }
    }

    /// A photograph whose highlights ride beside it in a gain map: the ordinary
    /// picture for an ordinary sketch, the two put together for an extended one,
    /// turned upright either way.
    @Test(arguments: PictureFile.writable(["public.heic", "public.jpeg"],
                                          properties: [kCGImageDestinationEncodeRequest: kCGImageDestinationEncodeToISOGainmap]))
    func aGainMapIsPutBackForAnOutputThatShowsIt(type: String) throws {
        let side = 128
        var floats: [Float] = []
        for y in 0 ..< side { for x in 0 ..< side {
            let v: Float = x < side / 2 ? 0.2 : y < side / 2 ? 0.9 : 4
            floats += [v, v, v, 1]
        } }
        let bright = try #require(CGImageCreateCopyWithContentHeadroom(
            4, PictureFile.image(floats: floats, width: side, height: side, space: CGColorSpace.extendedLinearDisplayP3)))
        let data = try PictureFile.data(bright, as: type, orientation: 3,
                                        properties: [kCGImageDestinationEncodeRequest: kCGImageDestinationEncodeToISOGainmap])
        // Orientation 3 is half a turn, so the bright corner is seen top left.
        let extended = try Image(data: data, for: .extended), ordinary = try Image(data: data)
        #expect(extended[20, 20].linearRGB.y > 2, "the highlight came back \(extended[20, 20].linearRGB.y)")
        #expect(abs(extended[100, 20].linearRGB.y - 0.2) < 0.03)
        #expect(ordinary[20, 20].green <= 1 && !ordinary.holdsLight)
        #expect(ordinary[20, 20].green > ordinary[100, 20].green)
    }

    /// What an output does not show does not reach its canvas: the texture of a
    /// deep file for an ordinary sketch lies within white and sRGB, and for a
    /// wide one within white and Display P3.
    @Test(.enabled(if: Snapshot.hasMetal))
    func aDeepPicturesTextureStaysWithinItsOutput() throws {
        let green = try PictureFile.data(
            PictureFile.image(words: PictureFile.pixels(16) { _ in [0, 65_535, 0] }, width: 4, height: 4, channels: 3, space: Self.p3),
            as: "public.png")
        let render = try PictureFile.data(
            PictureFile.image(floats: PictureFile.pixels(16) { _ in [5, 2, 0.5, 1] }, width: 4, height: 4), as: "com.ilm.openexr-image")
        for (file, name) in [(green, "P3 green"), (render, "a render")] {
            for texel in try Self.texels(Image(data: file)) {
                for channel in 0 ..< 3 { #expect(texel[channel] >= 0 && texel[channel] <= 1, "\(name) is \(texel)") }
            }
            for texel in try Self.texels(Image(data: file, for: .wide)) {
                let shown = Color(linear: texel.x, green: texel.y, blue: texel.z).displayP3Components
                for value in [shown.red, shown.green, shown.blue] { #expect(value > -0.01 && value < 1.001, "\(name) is \(shown) in P3") }
            }
        }
        // The same for a pixel half clear, which is as bright as white at half.
        let layout = CGBitmapInfo.floatComponents.rawValue | CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.last.rawValue
        let floats: [Float] = [5, 2, 0.5, 0.5]
        let half = try PictureFile.image(floats.withUnsafeBytes { Array($0) }, width: 1, height: 1, bits: 32,
                                         layout: CGBitmapInfo(rawValue: layout), space: CGColorSpace(name: CGColorSpace.extendedLinearSRGB)!)
        let texel = try Self.texels(Image(cgImage: half))[0]
        #expect(texel.x == 0.5 && texel.y == 0.5 && abs(texel.z - 0.25) < 0.001 && texel.w == 0.5, "\(texel)")
    }

    /// A picture handed over as 32-bit floats whose fourth channel is padding
    /// comes down by the curve like any other. The system draws such a one as
    /// nothing.
    @Test(arguments: [ColorOutput.standard, .wide])
    func aFloatHDRBitmapWithNoCoverageIsDrawn(output: ColorOutput) throws {
        let code = Float(PictureFile.pq(203))
        let bitmap = try PictureFile.image(floats: PictureFile.pixels(16) { _ in [code, code, code, 1] }, width: 4, height: 4,
                                           space: CGColorSpace.itur_2100_PQ)
        let want = try Image(data: Self.pqFile(203), for: output)[1, 1].green
        let picture = Image(cgImage: bitmap, for: output)
        #expect(abs(picture[1, 1].green - want) < 0.002 && picture[1, 1].alpha == 1)
        #expect(abs(Double(try #require(picture.straightPixels())[1]) - want * 255) < 1)
    }

    /// A component that is not a number, which a render leaves now and then, is
    /// zero and stays one pixel: the smaller levels around it do not know it.
    @Test(.enabled(if: Snapshot.hasMetal))
    func aPixelThatIsNotANumberStaysOnePixel() throws {
        var floats = [Float](repeating: 0.5, count: 16 * 16 * 4)
        floats[(5 * 16 + 5) * 4] = .nan
        floats[(9 * 16 + 9) * 4 + 1] = .infinity
        let data = try PictureFile.data(PictureFile.image(floats: floats, width: 16, height: 16), as: "com.ilm.openexr-image")
        let picture = try Image(data: data, for: .extended)
        #expect(picture[5, 5].red == 0)
        #expect(picture[9, 9].green.isFinite && picture[9, 9].green > 100)
        for level in 0 ..< 5 { for texel in try Self.texels(picture, level: level) { #expect(texel.x.isFinite && texel.y.isFinite) } }
        #expect(abs(try Self.texels(picture, level: 2)[3].x - 0.5) < 0.001)
    }

    // MARK: Written, copied, read as bytes

    @Test func aColorWrittenToAWidePictureReadsBack() throws {
        let red = Color(displayP3: 1, green: 0, blue: 0, alpha: 0.25), bright = Color(white: 3)
        // Made wide, read wide, and an ordinary file that is written a color
        // it has no bytes for.
        let blank = Image(width: 8, height: 8, for: .extended)
        let wide = try Image(data: Self.flat([90, 120, 30], in: Self.p3), for: .extended)
        let plain = try Image(data: Self.flat([90, 120, 30], in: CGColorSpace(name: CGColorSpace.sRGB)!), for: .extended)
        #expect(blank[1, 1] == .clear && !plain.holdsLight)
        for picture in [blank, wide, plain] {
            let before = picture[5, 5]
            picture[2, 2] = red
            picture[3, 2] = bright
            let got = picture[2, 2], lit = picture[3, 2]
            #expect(abs(got.red - red.red) < 0.001 && abs(got.green - red.green) < 0.001 && abs(got.blue - red.blue) < 0.001)
            #expect(abs(got.alpha - 0.25) < 0.0005 && abs(lit.green - 3) < 0.003)
            let after = picture[5, 5]
            #expect(abs(after.red - before.red) < 0.0005 && abs(after.blue - before.blue) < 0.0005)
        }
        // An ordinary picture keeps its place in sRGB.
        let ordinary = try Image(data: Self.flat([90, 120, 30], in: CGColorSpace(name: CGColorSpace.sRGB)!))
        ordinary[2, 2] = red
        #expect(!ordinary.holdsLight && !ordinary[2, 2].isOutsideSRGB)
    }

    /// A write to a deep or a wide picture moves that pixel and no other, in
    /// the texture as in the subscript.
    @Test(.enabled(if: Snapshot.hasMetal))
    func aWriteMovesOnePixelOfTheTexture() throws {
        let ramp = try Self.darkRamp()
        let before = try Self.texels(ramp)
        ramp[500, 0] = .white
        let after = try Self.texels(ramp)
        #expect(after[500].x == 1)
        for x in 0 ..< 1_024 where x != 500 { #expect(after[x] == before[x]) }
    }

    @Test func aCopyKeepsWhatItsPictureHolds() throws {
        // Two greens of P3 side by side, and a highlight beside black.
        var bytes: [UInt8] = []
        for _ in 0 ..< 32 { for x in 0 ..< 32 { bytes += x % 2 == 0 ? [0, 255, 0, 255] : [0, 0, 0, 255] } }
        let striped = try PictureFile.data(
            PictureFile.image(bytes, width: 32, height: 32, layout: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
                              space: Self.p3), as: "public.png")
        let want = Self.lightOfP3(0, 1, 0).map { $0 / 2 }
        let whole = try Image(data: striped, for: .wide)
        let copies = [("resized", whole.resized(width: 16, height: 16)),
                      ("loaded small", try Image(data: striped, maxSide: 16, for: .wide)),
                      ("made from a crop", whole.cropped(x: 4, y: 4, width: 16, height: 16).resized(width: 8, height: 8))]
        for (name, copy) in copies {
            let got = copy[3, 3].linearRGB
            for channel in 0 ..< 3 { #expect(abs(got[channel] - want[channel]) < 0.002, "\(name), channel \(channel)") }
            #expect(copy.madeFor == .wide)
        }
        // A crop of a written picture is its light as it was written.
        whole[10, 10] = Color(white: 2)
        let crop = whole.cropped(x: 8, y: 8, width: 8, height: 8)
        #expect(abs(crop[2, 2].green - 2) < 0.002 && abs(crop[0, 0].linearRGB.y - Self.lightOfP3(0, 1, 0)[1]) < 0.001)
        // So is a faint one, which the file's own bytes have no step for.
        let faint = try Image(data: Self.flat([90, 120, 30], in: CGColorSpace(name: CGColorSpace.sRGB)!), for: .extended)
        faint[9, 9] = Color(white: 2)
        faint[3, 3] = Color(white: 1, alpha: 0.001)
        #expect(abs(faint.cropped(x: 2, y: 2, width: 3, height: 3)[1, 1].alpha - 0.001) < 1e-5)
        // So is a crop of one made here.
        let made = Image(width: 8, height: 8, for: .wide)
        made[3, 3] = Color(white: 2)
        #expect(abs(made.cropped(x: 2, y: 2, width: 3, height: 3)[1, 1].green - 2) < 0.002)
        // And a picture as large, an enlargement: between two pixels, light.
        #expect(whole.resized(width: 64, height: 64)[30, 30].isOutsideSRGB)
    }

    @Test(.enabled(if: Snapshot.hasMetal))
    func theSmallerLevelsOfAWidePictureAreItsMeanLight() throws {
        var words: [UInt16] = []
        for y in 0 ..< 33 { for x in 0 ..< 33 { words += [(x + y) % 2 == 0 ? 60_000 : 0, 0, UInt16(x * 1_900), 65_535] } }
        let picture = try Image(data: PictureFile.data(
            PictureFile.image(words: words, width: 33, height: 33, channels: 4, alpha: .last), as: "public.png"))
        let base = try Self.texels(picture)
        for channel in [0, 2] {
            let mean = base.map { $0[channel] }.reduce(0, +) / Double(base.count)
            #expect(abs(try Self.texels(picture, level: 5)[0][channel] - mean) < 0.0005)
        }
        // Below zero and past one as well.
        let wide = Image(width: 33, height: 33, for: .extended)
        for y in 0 ..< 33 { for x in 0 ..< 33 { wide[x, y] = (x + y) % 2 == 0 ? Color(displayP3: 0, green: 1, blue: 0) : Color(white: 2) } }
        let device = try #require(MTLCreateSystemDefaultDevice())
        #expect(try #require(wide.texture(for: device, minified: true)).mipmapLevelCount == 6)
        let first = try Self.texels(wide), last = try Self.texels(wide, level: 5)[0]
        #expect(first[0].x < -0.2 && first[1].x > 4)
        for channel in 0 ..< 3 {
            var sum = 0.0
            for texel in first { sum += texel[channel] }
            let mean = sum / Double(first.count), off = abs(last[channel] - mean)
            #expect(off < 0.003, "channel \(channel) of the last level is \(off) from the mean")
        }
    }

    /// A wide picture longer than a texture is drawn through a copy that fits,
    /// which is its light averaged, colors outside sRGB included.
    @Test(.enabled(if: Snapshot.hasMetal))
    func aWidePictureLongerThanATextureKeepsItsColors() throws {
        let long = 2 * Image.maxSide
        let bytes: [UInt8] = PictureFile.pixels(long) { $0 % 2 == 0 ? [0, 255, 0, 255] : [0, 0, 0, 255] }
        let picture = try Image(data: PictureFile.data(
            PictureFile.image(bytes, width: long, height: 1, layout: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
                              space: Self.p3), as: "public.png"), for: .wide)
        let texels = try Self.texels(picture)
        #expect(texels.count == Image.maxSide && picture.width == long)
        let want = Self.lightOfP3(0, 1, 0).map { $0 / 2 }
        for x in [3, 8_000, 16_380] { for channel in 0 ..< 3 { #expect(abs(texels[x][channel] - want[channel]) < 0.001) } }
    }

    /// The transforms that work on bytes read such a picture as the bytes
    /// nearest its colors, before a write and after one.
    @Test func theBytesOfADeepPictureAreItsColorsRounded() throws {
        let words: [UInt16] = PictureFile.pixels(256) { x in
            let red = UInt16(x * 257), green = UInt16(x * 200)
            return [red, green, 65_535 - red]
        }
        let picture = try Image(data: PictureFile.data(PictureFile.image(words: words, width: 256, height: 1, channels: 3), as: "public.png"))
        func check(_ name: String) throws {
            let bytes = try #require(picture.straightPixels())
            for x in 0 ..< 256 {
                let color = picture[x, 0]
                for (channel, value) in [color.red, color.green, color.blue].enumerated() {
                    #expect(abs(Double(bytes[x * 4 + channel]) - value * 255) < 1, "\(name) \(x)")
                }
            }
        }
        try check("as decoded")
        picture[7, 0] = Color(red: 0.2, green: 0.9, blue: 0.4)
        try check("after a write")
        #expect(try #require(picture.premultipliedPixels())[7 * 4 + 1] == 230)
        #expect(picture.dithered(.atkinson, levels: 2).width == 256)
    }

    /// A layer read back on a wide canvas has the colors it was drawn with.
    @Test(.enabled(if: Snapshot.hasMetal))
    func aSnapshotOfAWideLayerKeepsItsColors() throws {
        final class Read: Sketch {
            var layer: RenderTarget!
            var taken: Image?
            override var colorOutput: ColorOutput { .wide }
            override var canvasSize: CanvasSize { .square(32) }
            override func setup() { layer = makeRenderTarget(width: 16, height: 16) }
            override func draw() {
                background(.black)
                withTarget(layer) { background(Color(displayP3: 0, green: 1, blue: 0)) }
                if let picture = layer.snapshot() { taken = picture }
                drawImage(layer.image, 0, 0)
            }
        }
        let sketch = Read()
        try OllinApp.renderFrames(sketch, frames: 4, fps: 60, skipSeconds: 0) { _, _ in }
        let got = try #require(sketch.taken)[8, 8].displayP3Components
        #expect(abs(got.green - 1) < 0.005 && abs(got.red) < 0.02 && abs(got.blue) < 0.02, "\(got)")
    }

    /// The same from a frame on its way to an HDR video, whose own encoding is
    /// not a picture's: white is white, a highlight is above it, and what the
    /// layer left clear is clear.
    @Test(.enabled(if: Snapshot.hasMetal))
    func aSnapshotDuringAnHDRVideoIsThePictureTheLayerHolds() throws {
        final class Read: Sketch {
            var layer: RenderTarget!
            var taken: Image?
            override var colorOutput: ColorOutput { .extended }
            override var canvasSize: CanvasSize { .square(32) }
            override func setup() { layer = makeRenderTarget(width: 24, height: 8) }
            override func draw() {
                background(.black)
                withTarget(layer) {
                    noStroke()
                    fill(.white)
                    drawRect(0, 0, 8, 8)
                    fill(Color(linear: 3, green: 3, blue: 3))
                    drawRect(8, 0, 8, 8)
                }
                if let picture = layer.snapshot() { taken = picture }
                drawImage(layer.image, 0, 0)
            }
        }
        let sketch = Read()
        try OllinApp.renderFrames(sketch, frames: 4, fps: 60, skipSeconds: 0, encoding: .pqRec2020) { _, _ in }
        let taken = try #require(sketch.taken)
        #expect(abs(taken[4, 4].linearRGB.y - 1) < 0.01, "white came back \(taken[4, 4].linearRGB.y)")
        #expect(abs(taken[12, 4].linearRGB.y - 3) < 0.03, "three times white came back \(taken[12, 4].linearRGB.y)")
        #expect(taken[20, 4].alpha == 0)
    }

    /// A translucent mark of a layer comes back with the coverage it was drawn
    /// at: light past white is no reason to cover more, where a picture can
    /// hold it, and neither is a color past sRGB that the output can show.
    @Test(.enabled(if: Snapshot.hasMetal), arguments: [ColorOutput.wide, .extended])
    func aTranslucentWideMarkKeepsItsCoverageInASnapshot(output: ColorOutput) throws {
        final class Read: Sketch {
            var output = ColorOutput.wide
            var layer: RenderTarget!
            var taken: Image?
            override var colorOutput: ColorOutput { output }
            override var canvasSize: CanvasSize { .square(32) }
            override func setup() { layer = makeRenderTarget(width: 16, height: 8) }
            override func draw() {
                background(.black)
                withTarget(layer) {
                    noStroke()
                    fill(Color(displayP3: 1, green: 0, blue: 0, alpha: 0.5))
                    drawRect(0, 0, 8, 8)
                    fill(Color(linear: 3, green: 3, blue: 3, alpha: 0.25))
                    drawRect(8, 0, 8, 8)
                }
                if let picture = layer.snapshot() { taken = picture }
                drawImage(layer.image, 0, 0)
            }
        }
        let sketch = Read()
        sketch.output = output
        try OllinApp.renderFrames(sketch, frames: 4, fps: 60, skipSeconds: 0) { _, _ in }
        let taken = try #require(sketch.taken)
        let red = taken[4, 4], shown = red.displayP3Components
        #expect(abs(red.alpha - 0.5) < 0.003 && abs(shown.red - 1) < 0.005 && abs(shown.green) < 0.03, "\(red.alpha), \(shown)")
        if output == .extended {
            #expect(abs(taken[12, 4].alpha - 0.25) < 0.002 && abs(taken[12, 4].linearRGB.y - 3) < 0.03, "\(taken[12, 4])")
        }
    }

    /// A tone curve is for light above zero, and a color outside sRGB has a
    /// channel below it: the green of Display P3 stays green under every curve,
    /// dim and bright, on an ordinary canvas and a wide one.
    @Test(.enabled(if: Snapshot.hasMetal), arguments: [ToneMap.reinhard, .aces, .neutral], [ColorOutput.standard, .wide])
    func aWideColorKeepsItsHueUnderAToneCurve(curve: ToneMap, output: ColorOutput) throws {
        final class Toned: Sketch {
            var curve = ToneMap.aces
            var output = ColorOutput.standard
            var picture: Image!
            override var colorOutput: ColorOutput { output }
            override var canvasSize: CanvasSize { .size(64, 16) }
            override func draw() {
                toneMap(curve)
                background(.black)
                noStroke()
                for (i, exposure) in [0.5, 1, 5].enumerated() {
                    let light = Color(displayP3: 0, green: 1, blue: 0).linearRGB * exposure
                    fill(Color(linear: light))
                    drawRect(Double(i) * 16, 0, 16, 16)
                }
                drawImage(picture, 48, 0, 16, 16)
            }
        }
        let sketch = Toned()
        sketch.curve = curve
        sketch.output = output
        sketch.picture = try Image(data: Self.flat([0, 255, 0], in: Self.p3), for: .extended)
        let frame = try OllinApp.image(of: sketch)
        for x in [8, 24, 40, 56] {
            let got = try Self.pixel(frame, x, 8)
            // Neutral whitens a color far past the ceiling, on purpose.
            let most = curve == .neutral && x == 40 ? 0.75 : 0.25
            #expect(got[0] < got[1] * most && got[2] < got[1] * most, "at \(x) the green is \(got)")
        }
        let drawn = try Self.pixel(frame, 24, 8), picture = try Self.pixel(frame, 56, 8)
        for channel in 0 ..< 3 { #expect(abs(drawn[channel] - picture[channel]) < 0.005) }
    }

    /// A float file that says it is PQ has the system's tone curve to come down
    /// by, as a 16-bit one has, and is not cut at white.
    @Test(arguments: [ColorOutput.standard, .wide])
    func aFloatHDRFileTakesTheCurveToo(output: ColorOutput) throws {
        let code = Float(PictureFile.pq(203))
        let floats: [Float] = PictureFile.pixels(16) { _ in [code, code, code, 1] }
        let file = try PictureFile.data(
            PictureFile.image(floats: floats, width: 4, height: 4, space: CGColorSpace.itur_2100_PQ), as: "public.tiff")
        let want = try Image(data: Self.pqFile(203), for: output)[1, 1].green
        let got = try Image(data: file, for: output)[1, 1].green
        #expect(want < 0.9 && abs(got - want) < 0.002, "\(got), where sixteen bits give \(want)")
    }

    /// Lab names every color there is, so a Lab picture keeps its wide ones.
    @Test func aLabPictureKeepsItsColorsForAWideOutput() throws {
        let lab = try #require(CGColorSpace(labWhitePoint: [0.9642, 1, 0.8249], blackPoint: [0, 0, 0], range: [-128, 127, -128, 127]))
        #expect(Image.reachesPastSRGB(lab) && !Image.storesSRGB(lab))
        // A green far outside sRGB: L 70%, a and b near their ends.
        let picture = try PictureFile.image(PictureFile.pixels(16) { _ in [180, 10, 220] }, width: 4, height: 4, channels: 3,
                                            layout: CGBitmapInfo(rawValue: CGImageAlphaInfo.none.rawValue), space: lab)
        #expect(Image(cgImage: picture, for: .wide)[1, 1].isOutsideSRGB)
        #expect(!Image(cgImage: picture)[1, 1].isOutsideSRGB)
    }

    // MARK: Which spaces

    @Test func aSpaceIsAskedWhatItHolds() {
        func space(_ name: CFString) -> CGColorSpace { CGColorSpace(name: name)! }
        for name in [CGColorSpace.displayP3, CGColorSpace.adobeRGB1998, CGColorSpace.rommrgb, CGColorSpace.itur_2020,
                     CGColorSpace.extendedLinearSRGB] { #expect(Image.reachesPastSRGB(space(name)), "\(name)") }
        for name in [CGColorSpace.sRGB, CGColorSpace.linearSRGB, CGColorSpace.genericGrayGamma2_2, CGColorSpace.linearGray] {
            #expect(!Image.reachesPastSRGB(space(name)), "\(name)")
        }
        for name in [CGColorSpace.sRGB, CGColorSpace.genericGrayGamma2_2] { #expect(Image.storesSRGB(space(name)), "\(name)") }
        for name in [CGColorSpace.linearSRGB, CGColorSpace.displayP3, CGColorSpace.adobeRGB1998, CGColorSpace.linearGray,
                     CGColorSpace.genericCMYK] { #expect(!Image.storesSRGB(space(name)), "\(name)") }
        #expect(Image.storesSRGB(CGColorSpaceCreateDeviceRGB()) && Image.storesSRGB(CGColorSpaceCreateDeviceGray()))
        #expect(Image.storesSRGB(nil) && !Image.reachesPastSRGB(nil))
    }
}
