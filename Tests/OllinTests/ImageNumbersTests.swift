import CoreGraphics
import Foundation
import ImageIO
import Metal
@testable import Ollin
import Testing

/// A map is read as the numbers its file stores.
///
/// Each file here is written with numbers the test chose, in a color space, a
/// depth, or with a fourth channel that would change them if the file were read
/// as a picture, so the reference is the numbers themselves.
@Suite
@MainActor
struct ImageNumbersTests {

    private static func space(_ name: CFString) -> CGColorSpace { CGColorSpace(name: name)! }

    /// The first level of a picture's data texture, every channel 0...1.
    private static func numbers(_ picture: Image) throws -> (values: [Double], format: MTLPixelFormat) {
        let device = try #require(MTLCreateSystemDefaultDevice())
        let texture = try #require(picture.linearTexture(for: device))
        let w = texture.width, h = texture.height, region = MTLRegionMake2D(0, 0, w, h)
        switch texture.pixelFormat {
        case .rgba8Unorm:
            var out = [UInt8](repeating: 0, count: w * h * 4)
            out.withUnsafeMutableBytes { texture.getBytes($0.baseAddress!, bytesPerRow: w * 4, from: region, mipmapLevel: 0) }
            return (out.map { Double($0) / 255 }, .rgba8Unorm)
        case .rgba16Unorm:
            var out = [UInt16](repeating: 0, count: w * h * 4)
            out.withUnsafeMutableBytes { texture.getBytes($0.baseAddress!, bytesPerRow: w * 8, from: region, mipmapLevel: 0) }
            return (out.map { Double($0) / 65_535 }, .rgba16Unorm)
        default:
            try #require(texture.pixelFormat == .rgba16Float)
            var out = [Float16](repeating: 0, count: w * h * 4)
            out.withUnsafeMutableBytes { texture.getBytes($0.baseAddress!, bytesPerRow: w * 8, from: region, mipmapLevel: 0) }
            return (out.map(Double.init), .rgba16Float)
        }
    }

    /// A gray ramp of every byte, in the gray `space`.
    private static func grayRamp(_ space: CGColorSpace) throws -> Image {
        try Image(data: PictureFile.data(
            PictureFile.image((0 ..< 256).map { UInt8($0) }, width: 256, height: 1, channels: 1,
                              layout: CGBitmapInfo(rawValue: 0), space: space), as: "public.png"))
    }

    // MARK: The texture

    @Test(.enabled(if: Snapshot.hasMetal), arguments: [true, false])
    func aGrayMapIsTheGrayItStores(isLinear: Bool) throws {
        let name = isLinear ? CGColorSpace.linearGray : CGColorSpace.genericGrayGamma2_2
        let map = try Self.grayRamp(Self.space(name))
        let read = try Self.numbers(map).values
        for v in 0 ..< 256 {
            for channel in 0 ..< 3 { #expect(read[v * 4 + channel] * 255 == Double(v), "\(name) \(v)") }
            #expect(read[v * 4 + 3] == 1)
            #expect(try #require(map.mapNumbers()).channel(0, at: v) * 255 == Double(v))
        }
    }

    @Test(.enabled(if: Snapshot.hasMetal), arguments: 0 ..< 4)
    func aColorMapsChannelsAreTheNumbersItStores(space: Int) throws {
        let name = [CGColorSpace.sRGB, CGColorSpace.displayP3, CGColorSpace.adobeRGB1998, CGColorSpace.linearSRGB][space]
        // Every channel its own ramp, and the fourth one a number too: a map
        // that packs four things into one file.
        let bytes: [UInt8] = PictureFile.pixels(256) { v in
            let red = UInt8(v), fourth = UInt8((v * 7) % 256)
            return [red, 255 - red, red / 2, fourth]
        }
        let map = try Image(data: PictureFile.data(
            PictureFile.image(bytes, width: 256, height: 1, space: Self.space(name)), as: "public.png"))
        let read = try Self.numbers(map)
        #expect(read.format == .rgba8Unorm)
        #expect(read.values.map { UInt8(($0 * 255).rounded()) } == bytes)
    }

    @Test(.enabled(if: Snapshot.hasMetal))
    func aSixteenBitMapKeepsSixteenBits() throws {
        let words = (0 ..< 512).map { UInt16($0 * 128 + 3) }
        for name in [CGColorSpace.genericGrayGamma2_2, CGColorSpace.linearGray] {
            let map = try Image(data: PictureFile.data(
                PictureFile.image(words: words, width: 512, height: 1, channels: 1, space: Self.space(name)), as: "public.png"))
            let read = try Self.numbers(map)
            #expect(read.format == .rgba16Unorm)
            for i in 0 ..< 512 { #expect((read.values[i * 4] * 65_535).rounded() == Double(words[i])) }
        }
    }

    @Test(.enabled(if: Snapshot.hasMetal))
    func aFloatMapKeepsNumbersPastOne() throws {
        let floats: [Float] = PictureFile.pixels(64) { [Float($0) / 8, 0.25, -1, 1] }
        let map = try Image(data: PictureFile.data(PictureFile.image(floats: floats, width: 64, height: 1), as: "com.ilm.openexr-image"))
        let read = try Self.numbers(map)
        #expect(read.format == .rgba16Float)
        for i in 0 ..< 64 {
            #expect(abs(read.values[i * 4] - Double(i) / 8) < 0.005 && abs(read.values[i * 4 + 2] + 1) < 0.002)
        }
    }

    /// The smaller levels of a 16-bit map are the means of its numbers, at a
    /// size with an odd side all the way down.
    @Test(.enabled(if: Snapshot.hasMetal))
    func theSmallerLevelsOfADeepMapAreItsMeanNumbers() throws {
        let words: [UInt16] = PictureFile.pixels(33 * 33) { [$0 % 2 == 0 ? 60_000 : 1_000] }
        let map = try Image(data: PictureFile.data(
            PictureFile.image(words: words, width: 33, height: 33, channels: 1, space: Self.space(CGColorSpace.linearGray)), as: "public.png"))
        let device = try #require(MTLCreateSystemDefaultDevice())
        let texture = try #require(map.linearTexture(for: device))
        try #require(texture.mipmapLevelCount == 6)
        var last = [UInt16](repeating: 0, count: 4)
        texture.getBytes(&last, bytesPerRow: 8, from: MTLRegionMake2D(0, 0, 1, 1), mipmapLevel: 5)
        let mean = words.map(Double.init).reduce(0, +) / Double(words.count)
        #expect(abs(Double(last[0]) - mean) < 2, "the last level is \(last[0]), the mean \(mean)")
    }

    /// Two heights a step of sixteen bits apart are still two in the smaller
    /// levels.
    @Test(.enabled(if: Snapshot.hasMetal))
    func theSmallerLevelsOfADeepMapTellItsStepsApart() throws {
        let words: [UInt16] = PictureFile.pixels(32) { [$0 % 8 < 4 ? 32_768 : 32_769] }
        let map = try Image(data: PictureFile.data(
            PictureFile.image(words: words, width: 8, height: 4, channels: 1, space: Self.space(CGColorSpace.linearGray)), as: "public.png"))
        let device = try #require(MTLCreateSystemDefaultDevice())
        let texture = try #require(map.linearTexture(for: device))
        var level = [UInt16](repeating: 0, count: 8)
        texture.getBytes(&level, bytesPerRow: 16, from: MTLRegionMake2D(0, 0, 2, 1), mipmapLevel: 2)
        #expect(level[0] == 32_768 && level[4] == 32_769, "\(level[0]) and \(level[4])")
    }

    /// A map longer than a texture is read through a copy whose numbers are the
    /// map's averaged, at more than eight bits.
    @Test(.enabled(if: Snapshot.hasMetal))
    func aMapLongerThanATextureKeepsItsNumbers() throws {
        let long = 2 * Image.maxSide
        let words: [UInt16] = PictureFile.pixels(long) { [UInt16($0 / 2 + ($0 % 2 == 0 ? 400 : 0))] }
        let map = try Image(data: PictureFile.data(
            PictureFile.image(words: words, width: long, height: 1, channels: 1, space: Self.space(CGColorSpace.linearGray)), as: "public.png"))
        let read = try Self.numbers(map)
        #expect(read.values.count == Image.maxSide * 4 && read.format == .rgba16Float)
        for i in stride(from: 5, to: Image.maxSide, by: 997) {
            let want = Double(i + 200) / 65_535
            #expect(abs(read.values[i * 4] - want) < want * 0.001 + 1e-6, "texel \(i)")
        }
    }

    /// The numbers beside a written pixel do not change because it was written,
    /// and the written one is the color's own components.
    @Test(.enabled(if: Snapshot.hasMetal), arguments: [8, 16])
    func aWriteChangesOneNumber(bits: Int) throws {
        let map: Image
        if bits == 8 {
            let bytes: [UInt8] = PictureFile.pixels(200) { [UInt8($0), 255 - UInt8($0), UInt8($0) / 2, 255] }
            map = try Image(data: PictureFile.data(
                PictureFile.image(bytes, width: 20, height: 10, space: Self.space(CGColorSpace.adobeRGB1998)), as: "public.png"))
        } else {
            let words: [UInt16] = PictureFile.pixels(200) { [UInt16($0 * 300), 60_000 - UInt16($0 * 300), UInt16($0)] }
            map = try Image(data: PictureFile.data(
                PictureFile.image(words: words, width: 20, height: 10, channels: 3, space: Self.space(CGColorSpace.displayP3)), as: "public.png"))
        }
        let before = try Self.numbers(map)
        // Between two bytes, for the deep one.
        let color = bits == 8 ? Color(red: 0.2, green: 0.4, blue: 0.6) : Color(red: 0.3012, green: 0.4013, blue: 0.6014)
        map[7, 3] = color
        map[19, 9] = Color(white: 1)
        let after = try Self.numbers(map)
        #expect(after.format == before.format)
        for i in 0 ..< 200 where i != 67 && i != 199 {
            for channel in 0 ..< 4 { #expect(after.values[i * 4 + channel] == before.values[i * 4 + channel], "pixel \(i)") }
        }
        for (channel, want) in [color.red, color.green, color.blue, 1].enumerated() {
            #expect(abs(after.values[67 * 4 + channel] - want) < 0.0003, "channel \(channel)")
        }
        #expect(after.values[199 * 4] == 1)
        #expect(try #require(map.mapNumbers()).channel(1, at: 67) == after.values[67 * 4 + 1])
    }

    // MARK: The readers

    /// A height map's 16 bits reach the surface: a ramp of a thousand heights
    /// between two 8-bit steps is a slope, where eight bits made one stair.
    @Test func aSixteenBitHeightMapIsASlope() throws {
        let words = (0 ..< 1_000).map { UInt16(30_000 + $0 / 4) }
        let map = try Image(data: PictureFile.data(
            PictureFile.image(words: words, width: 1_000, height: 1, channels: 1, space: Self.space(CGColorSpace.genericGrayGamma2_2)),
            as: "public.png"))
        let carved = Mesh.plane(width: 100, depth: 100, segments: 100).displaced(by: map, scale: 10_000)
        let heights = Set(carved.positions.map { ($0.y * 1_000).rounded() })
        #expect(heights.count > 90, "\(heights.count) heights")
        // White is the surface, and darker carves below it by the number.
        let top = try #require(carved.positions.map(\.y).max())
        #expect(abs(top - (30_249.0 / 65_535 - 1) * 10_000) < 0.5)
    }

    /// The two views of one height map, carved and marched, read one number,
    /// whatever else the file says: here a linear gray and a fourth channel.
    @Test func aHeightIsTheRedChannelAsItIsStored() throws {
        let gray = try Self.grayRamp(Self.space(CGColorSpace.linearGray))
        let packed = try Image(data: PictureFile.data(
            PictureFile.image(PictureFile.pixels(256) { [UInt8($0), 9, 9, 100] }, width: 256, height: 1), as: "public.png"))
        for map in [gray, packed] {
            let carved = Mesh.plane(width: 255, depth: 1, segments: 1).displaced(by: map, scale: 255)
            let low = try #require(carved.positions.map(\.y).min()), high = try #require(carved.positions.map(\.y).max())
            #expect(abs(low + 255) < 0.01 && abs(high) < 0.01, "\(low) to \(high)")
        }
        // Half way along a linear gray ramp is half the height.
        let bent = Mesh.plane(width: 255, depth: 1, segments: 255).displaced(by: gray, scale: 255)
        for (position, uv) in zip(bent.positions, bent.uvs) where abs(uv.x - 0.5) < 0.1 {
            let want = uv.x * 256 - 0.5 - 255
            #expect(abs(position.y - want) < 0.6, "at \(uv.x) the height is \(position.y), not \(want)")
        }
    }

    /// A map read for its brightness takes its coverage into it: a half-clear
    /// white is a half, a clear pixel nothing, and a tracker's map, which has
    /// the number in all four channels, is that number.
    @Test func aLevelIsBrightnessTimesCoverage() throws {
        let painted = Image(width: 3, height: 1)
        painted[0, 0] = Color(white: 1, alpha: 0.5)
        painted[1, 0] = Color(white: 0.6)
        let read = try #require(painted.mapNumbers())
        #expect(abs(read.level(at: 0) - 0.5) < 0.003 && abs(read.level(at: 1) - 0.6) < 0.003 && read.level(at: 2) == 0)
        let published = try Image(width: 1, height: 1, numbersRGBA: [128, 128, 128, 128])
        #expect(abs(try #require(published.mapNumbers()).level(at: 0) - 128.0 / 255) < 1e-9)
        // And is still that after a pixel of it was read, which takes the
        // coverage apart from the number in the buffer.
        _ = published[0, 0]
        #expect(abs(try #require(published.mapNumbers()).level(at: 0) - 128.0 / 255) < 1e-9)
    }

    /// The delay a slit scan reads off a map is one number on the CPU and on the
    /// GPU, for a map whose file bends it and for one that is partly clear.
    @Test(.enabled(if: Snapshot.hasMetal), arguments: ["linear gray", "half clear", "a tracker's"])
    func aSlitScanReadsOneDelayOnBothSides(kind: String) throws {
        // Eight delays, each the middle of an eighth of the history.
        let levels = (0 ..< 8).map { UInt8((Double($0) / 7 * 255).rounded()) }
        let map: Image = switch kind {
        case "linear gray":
            try Image(data: PictureFile.data(
                PictureFile.image((0 ..< 64).map { levels[$0 / 8] }, width: 64, height: 1, channels: 1,
                                  layout: CGBitmapInfo(rawValue: 0), space: Self.space(CGColorSpace.linearGray)), as: "public.png"))
        case "half clear":
            try Image(width: 64, height: 1, straightRGBA: PictureFile.pixels(64) { [255, 255, 255, levels[$0 / 8]] })
        default:
            try Image(width: 64, height: 1, numbersRGBA: PictureFile.pixels(64) { [UInt8](repeating: levels[$0 / 8], count: 4) })
        }
        final class Scanned: Sketch {
            var map = Image(width: 1, height: 1)
            var history: LayerHistory!
            override var canvasSize: CanvasSize { .square(64) }
            override func setup() { history = makeLayerHistory(capacity: 8) }
            override func draw() {
                background(.black)
                let scene = makeRenderTarget(width: 64, height: 64)
                withTarget(scene) { background(Color(white: Double(frameCount) / 8)) }
                drawImage(scene.filtered(.slitScan(history, delay: .map(map))).image, 0, 0)
            }
        }
        let sketch = Scanned()
        sketch.map = map
        var last: CGImage?
        try OllinApp.renderFrames(sketch, frames: 8, fps: 60, skipSeconds: 0) { frame, _ in last = try #require(frame.image) }
        let onGPU = Image(cgImage: try #require(last))
        let scan = SlitScan(capacity: 8)
        for frame in 1 ... 8 { scan.append(Image(width: 64, height: 64, color: Color(white: Double(frame) / 8))) }
        let onCPU = try #require(scan.image(delay: map))
        for part in 0 ..< 8 {
            let x = part * 8 + 4, want = Double(8 - part) / 8
            #expect(abs(onCPU[x, 30].red - want) < 0.01, "the CPU reads \(onCPU[x, 30].red) in part \(part), not \(want)")
            #expect(abs(onGPU[x, 30].red - want) < 0.01, "the GPU reads \(onGPU[x, 30].red) in part \(part), not \(want)")
        }
    }

    /// Between two texels of a depth map lies a depth between their two
    /// numbers. The map is two texels, far and near, stretched over the canvas,
    /// so a shape at a half is hidden on one side of the middle and shows on
    /// the other.
    @Test(.enabled(if: Snapshot.hasMetal))
    func aDepthBetweenTwoTexelsIsBetweenTheirNumbers() throws {
        final class Stretched: Sketch {
            let picture = Image(width: 1, height: 1, color: .black)
            var map = Image(width: 1, height: 1)
            override var canvasSize: CanvasSize { .size(256, 16) }
            override func draw() {
                background(.black)
                drawDepthScene(color: picture, depth: map, in: canvasRectangle)
                noStroke()
                fill(.white)
                withState {
                    depth(0.5)
                    drawRect(0, 0, width, height)
                }
            }
        }
        for (low, high) in [(UInt8(0), UInt8(255)), (64, 191)] {
            let file = try PictureFile.data(
                PictureFile.image([low, high], width: 2, height: 1, channels: 1, layout: CGBitmapInfo(rawValue: 0),
                                  space: Self.space(CGColorSpace.genericGrayGamma2_2)), as: "public.png")
            let sketch = Stretched()
            sketch.map = try Image(data: file)
            let frame = Image(cgImage: try OllinApp.image(of: sketch))
            let edge = try #require((0 ..< 256).first { frame[$0, 8].red < 0.5 })
            #expect(abs(edge - 128) <= 2, "the half depth of \(low) to \(high) lies at \(edge) of 256")
        }
    }

    /// A clear pixel of a map is nothing however light its hidden color, so
    /// between a clear white one and an opaque black one there is nothing
    /// either, in a depth and in a delay.
    @Test(.enabled(if: Snapshot.hasMetal))
    func nothingLiesBetweenAClearPixelAndABlackOne() throws {
        final class Staged: Sketch {
            let picture = Image(width: 1, height: 1, color: .black)
            var map = Image(width: 1, height: 1)
            override var canvasSize: CanvasSize { .size(129, 16) }
            override func draw() {
                background(.black)
                drawDepthScene(color: picture, depth: map, in: canvasRectangle)
                noStroke()
                fill(.white)
                withState {
                    depth(0.9)
                    drawRect(0, 0, width, height)
                }
            }
        }
        let map = try Image(width: 2, height: 1, straightRGBA: [255, 255, 255, 0, 0, 0, 0, 255])
        let sketch = Staged()
        sketch.map = map
        let frame = Image(cgImage: try OllinApp.image(of: sketch))
        // The whole scene lies at the far end, so a shape just before it shows.
        let hidden = (0 ..< 129).filter { frame[$0, 8].red < 0.9 }
        #expect(hidden.isEmpty, "\(hidden.count) columns are hidden by a depth no pixel has")

        // One picture read both ways is right both ways, in either order.
        let device = try #require(MTLCreateSystemDefaultDevice())
        func first(_ asLevel: Bool) throws -> UInt8 {
            let texture = try #require(map.linearTexture(for: device, asLevel: asLevel))
            var bytes = [UInt8](repeating: 0, count: 16)
            texture.getBytes(&bytes, bytesPerRow: texture.pixelFormat == .rgba8Unorm ? 8 : 16,
                             from: MTLRegionMake2D(0, 0, 2, 1), mipmapLevel: 0)
            return bytes[0]
        }
        let reads = try [false, true, true, false, true].map(first)
        #expect(reads == [255, 0, 0, 255, 0])
        // An opaque map is one texture for both.
        let opaque = try Self.grayRamp(Self.space(CGColorSpace.linearGray))
        #expect(opaque.linearTexture(for: device) === opaque.linearTexture(for: device, asLevel: true))
    }

    /// A level just under a step is under it on both sides: the GPU holds the
    /// product of a byte and its coverage as finely as the CPU takes it.
    @Test(.enabled(if: Snapshot.hasMetal))
    func aLevelNextToAStepIsOneLevelOnBothSides() throws {
        let map = try Image(width: 2, height: 1, straightRGBA: [128, 128, 128, 127, 128, 128, 128, 127])
        let device = try #require(MTLCreateSystemDefaultDevice())
        let texture = try #require(map.linearTexture(for: device, asLevel: true))
        try #require(texture.pixelFormat == .rgba16Unorm)
        var words = [UInt16](repeating: 0, count: 8)
        texture.getBytes(&words, bytesPerRow: 16, from: MTLRegionMake2D(0, 0, 2, 1), mipmapLevel: 0)
        let level = try #require(map.mapNumbers()).level(at: 0)
        #expect(level < 0.25 && Double(words[0]) / 65_535 < 0.25)
        #expect(abs(Double(words[0]) / 65_535 - level) < 1e-5)
    }

    /// A map longer than a texture keeps a fourth channel past one, and a
    /// product past what a half float holds is the most one holds.
    @Test(.enabled(if: Snapshot.hasMetal))
    func aFloatMapsFourthChannelIsANumberToo() throws {
        func map(_ width: Int, _ pixel: [Float]) throws -> Image {
            let floats: [Float] = PictureFile.pixels(width) { _ in pixel }
            let layout = CGBitmapInfo.floatComponents.rawValue | CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.last.rawValue
            return Image(cgImage: try PictureFile.image(floats.withUnsafeBytes { Array($0) }, width: width, height: 1, bits: 32,
                                                        layout: CGBitmapInfo(rawValue: layout), space: Self.space(CGColorSpace.extendedSRGB)))
        }
        let long = try Self.numbers(map(2 * Image.maxSide, [0.5, 0.25, 0.125, 2])).values
        #expect(long.count == Image.maxSide * 4 && abs(long[403] - 2) < 0.01)
        let bright = try #require(map(2, [40_000, 0, 0, 2]).mapNumbers()?.covered())
        #expect(bright.channel(0, at: 0) == 65_504)
    }

    /// A map or a delay of a sketch's own that is not a number is no delay.
    @Test func aDelayThatIsNotANumberIsNone() throws {
        let floats: [Float] = [.nan, .nan, .nan, 1, .infinity, .infinity, .infinity, 1]
        let map = try Image(data: PictureFile.data(PictureFile.image(floats: floats, width: 2, height: 1), as: "com.ilm.openexr-image"))
        #expect(try #require(map.mapNumbers()).level(at: 0) == 0)
        let scan = SlitScan(capacity: 2)
        scan.append(Image(width: 4, height: 4, color: .red))
        scan.append(Image(width: 4, height: 4, color: .blue))
        let read = try #require(scan.image(delay: map))
        #expect(read[0, 0].blue == 1 && read[3, 0].red == 1)
        #expect(try #require(scan.image(delay: { _ in .nan }))[0, 0].blue == 1)
    }

    // MARK: After something else

    /// Reading a file as a map leaves the color it is drawn in alone: the two
    /// readings share a decode.
    @Test func readingTheNumbersLeavesTheColorsAlone() throws {
        for space in [CGColorSpace.displayP3, CGColorSpace.linearSRGB] {
            let bytes: [UInt8] = PictureFile.pixels(1_024) { [200, 40, 90, $0 % 2 == 0 ? 128 : 255] }
            let file = try PictureFile.data(PictureFile.image(bytes, width: 32, height: 32, space: Self.space(space)), as: "public.png")
            let untouched = try #require(try Image(data: file).straightPixels())
            let read = try Image(data: file)
            let numbers = try #require(read.mapNumbers())
            #expect(numbers.channel(0, at: 5) * 255 == 200)
            #expect(read.straightPixels() == untouched && untouched[0] != 200, "\(space)")
        }
    }

    /// A crop of a written map is the numbers a crop before the write had, and
    /// the written one where it falls inside.
    @Test(arguments: [8, 16])
    func aCropOfAWrittenMapKeepsItsNumbers(bits: Int) throws {
        let space = Self.space(CGColorSpace.linearGray)
        let file = bits == 8
            ? try PictureFile.data(PictureFile.image((0 ..< 64).map { UInt8($0 * 3) }, width: 8, height: 8, channels: 1,
                                                     layout: CGBitmapInfo(rawValue: 0), space: space), as: "public.png")
            : try PictureFile.data(PictureFile.image(words: (0 ..< 64).map { UInt16($0 * 900 + 1) }, width: 8, height: 8,
                                                     channels: 1, space: space), as: "public.png")
        let map = try Image(data: file)
        let before = try #require(map.mapNumbers())
        map[7, 7] = .white
        map[3, 2] = Color(white: 0.5)
        let crop = try #require(map.cropped(x: 2, y: 1, width: 4, height: 4).mapNumbers())
        for y in 0 ..< 4 { for x in 0 ..< 4 where (x, y) != (1, 1) {
            #expect(crop.channel(0, at: y * 4 + x) == before.channel(0, at: (y + 1) * 8 + x + 2), "\(x), \(y)")
        } }
        #expect(abs(crop.channel(0, at: 5) - 0.5) < 0.003)
    }

    /// A color past sRGB written to an 8-bit file's picture takes its other
    /// pixels to more bits, and the channels they hide stay.
    @Test func aWideWriteKeepsTheChannelsOfTheOthers() throws {
        let bytes: [UInt8] = PictureFile.pixels(16) { [222, 20, 64, UInt8($0 * 5)] }
        let map = try Image(data: PictureFile.data(PictureFile.image(bytes, width: 4, height: 4), as: "public.png"), for: .extended)
        map[1, 1] = Color(white: 0.5)
        map[2, 2] = Color(white: 2)
        #expect(map.holdsLight)
        let read = try #require(map.mapNumbers())
        for i in 0 ..< 16 where i != 5 && i != 10 {
            #expect(read.channel(0, at: i) * 255 == 222 && read.channel(2, at: i) * 255 == 64 && read.channel(3, at: i) * 255 == Double(i * 5))
        }
        #expect(abs(read.channel(0, at: 5) - 0.5) < 0.003 && read.channel(0, at: 10) == 1)
    }

    // MARK: 3D files

    /// The same of a picture that stores a palette. The writer turns a
    /// palette's colors to sRGB's on the way into a PNG, so the picture is
    /// asked as it is and not through a file.
    @Test func aPalettesEntriesAreItsNumbers() throws {
        let p3 = Self.space(CGColorSpace.displayP3)
        let indexed = try #require(CGColorSpace(indexedBaseSpace: p3, last: 1, colorTable: [200, 40, 90, 10, 220, 30]))
        let picture = try PictureFile.image([0, 1, 1, 0], width: 4, height: 1, channels: 1, layout: CGBitmapInfo(rawValue: 0), space: indexed)
        let numbers = try #require(Image(cgImage: picture).mapNumbers())
        #expect(numbers.channel(0, at: 0) * 255 == 200 && numbers.channel(1, at: 1) * 255 == 220)
        // As a glTF's texture its colors are those numbers, and as a picture
        // they are P3's.
        let texture = Image(cgImage: try #require(MapNumbers.retold(picture, asIn: Self.space(CGColorSpace.sRGB))))
        #expect(abs(texture[0, 0].red * 255 - 200) < 0.01 && abs(texture[0, 0].green * 255 - 40) < 0.01)
        #expect(Image(cgImage: picture)[0, 0].red * 255 > 210)
    }

    /// A USD material that takes its height from another channel than the red
    /// has the map packed over, at the file's own depth.
    @Test func aRepackedHeightKeepsSixteenBits() throws {
        let folder = ollinTempURL("repacked-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let words: [UInt16] = PictureFile.pixels(16) { [9, UInt16(30_000 + $0), 9] }
        try PictureFile.data(PictureFile.image(words: words, width: 4, height: 4, channels: 3), as: "public.png")
            .write(to: folder.appendingPathComponent("relief.png"))
        let file = folder.appendingPathComponent("model.usda")
        try """
        #usda 1.0
        def Xform "Root"
        {
         def Mesh "quad"
         {
          point3f[] points = [(0, 0, 0), (1, 0, 0), (1, 1, 0), (0, 1, 0)]
          int[] faceVertexCounts = [4]
          int[] faceVertexIndices = [0, 1, 2, 3]
          texCoord2f[] primvars:st = [(0, 0), (1, 0), (1, 1), (0, 1)] ( interpolation = "vertex" )
          rel material:binding = </Root/mat>
         }
         def Material "mat"
         {
          token outputs:surface.connect = </Root/mat/surface.outputs:surface>
          def Shader "surface"
          {
           uniform token info:id = "UsdPreviewSurface"
           float inputs:displacement.connect = </Root/mat/relief.outputs:g>
           token outputs:surface
          }
          def Shader "relief"
          {
           uniform token info:id = "UsdUVTexture"
           asset inputs:file = @./relief.png@
           float outputs:g
          }
         }
        }
        """.write(to: file, atomically: true, encoding: .utf8)
        let height = try #require(try Mesh(contentsOf: file).material?.heightTexture)
        let numbers = try #require(height.mapNumbers())
        for i in 0 ..< 16 { #expect((numbers.channel(0, at: i) * 65_535).rounded() == Double(30_000 + i)) }

        // And a float file what lies outside 0...1.
        let floats: [Float] = PictureFile.pixels(16) { [9, $0 % 2 == 0 ? -0.25 : 1.5, 9, 1] }
        try PictureFile.data(PictureFile.image(floats: floats, width: 4, height: 4, space: CGColorSpace.extendedSRGB), as: "public.tiff")
            .write(to: folder.appendingPathComponent("relief.png"))
        let float = try #require(try Mesh(contentsOf: file).material?.heightTexture?.mapNumbers())
        #expect(abs(float.channel(0, at: 0) + 0.25) < 0.001 && abs(float.channel(0, at: 1) - 1.5) < 0.001)
    }

    /// One written picture as a surface's color and as its height is two files
    /// of a package, each what its reader wants.
    @Test func aPictureThatIsAColorAndAMapIsWrittenAsBoth() throws {
        let both = try Image(data: PictureFile.data(
            PictureFile.image([128, 128, 128, 128], width: 2, height: 2, channels: 1, layout: CGBitmapInfo(rawValue: 0),
                              space: Self.space(CGColorSpace.linearGray)), as: "public.png"))
        both[1, 1] = .white
        var node = SceneNode(name: "panel")
        node.mesh = Mesh.plane(width: 2, depth: 2).textured(both).parallaxMapped(both, scale: 0.1)
        let url = ollinTempURL("both-\(UUID().uuidString).usdz")
        defer { try? FileManager.default.removeItem(at: url) }
        try Scene(nodes: [node]).write(to: url)
        var pending = try Scene(contentsOf: url).nodes, material: MeshMaterial?
        while let node = pending.popLast() {
            material = material ?? node.mesh?.material
            pending += node.children
        }
        let color = try #require(material?.texture), height = try #require(material?.heightTexture)
        #expect(abs(color[0, 0].red * 255 - 188) < 1, "the color came back \(color[0, 0].red * 255)")
        #expect(abs(try #require(height.mapNumbers()).channel(0, at: 0) * 255 - 128) < 0.5)
    }

    /// A 3D file's texture is its image's rows and numbers: an orientation tag
    /// turns a photograph and would turn a texture off its uvs, and glTF says a
    /// profile is to be ignored.
    @Test func aTextureOfA3DFileIsItsStoredRowsAndNumbers() throws {
        let bytes: [UInt8] = PictureFile.pixels(32) { [UInt8($0 * 8), 255 - UInt8($0 * 8), 40, 255] }
        let data = try PictureFile.data(
            PictureFile.image(bytes, width: 8, height: 4, layout: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
                              space: Self.space(CGColorSpace.displayP3)), as: "public.png", orientation: 6)
        let texture = try Image(textureData: data, ignoringProfile: true)
        #expect(texture.width == 8 && texture.height == 4)
        for i in 0 ..< 32 {
            let got = texture[i % 8, i / 8]
            #expect(abs(got.red * 255 - Double(i * 8)) < 0.01 && abs(got.green * 255 - Double(255 - i * 8)) < 0.01)
        }
        // As a picture the same file stands up and is converted.
        let picture = try Image(data: data)
        #expect(picture.width == 4 && picture.height == 8)
        // A file with no answer but its profile keeps it: USD asks the file.
        let converted = try Image(textureData: data)
        #expect(converted.width == 8 && abs(converted[4, 3].red - texture[4, 3].red) > 0.02)
    }

    /// The same through the loaders themselves: a file named by a glTF, a USD
    /// layer, and an OBJ's material, each a picture that says it is to be
    /// turned and is in Display P3.
    @Test(arguments: ["gltf", "usda", "obj"])
    func aLoaderReadsATextureAsItIsStored(format: String) throws {
        let folder = ollinTempURL("textures-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let bytes: [UInt8] = PictureFile.pixels(32) { _ in [200, 40, 90, 255] }
        try PictureFile.data(
            PictureFile.image(bytes, width: 8, height: 4, layout: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
                              space: Self.space(CGColorSpace.displayP3)), as: "public.png", orientation: 6)
            .write(to: folder.appendingPathComponent("paint.png"))
        let file = folder.appendingPathComponent("model.\(format)")
        switch format {
        case "gltf":
            var buffer = Data()
            for v: Float in [0, 0, 0, 1, 0, 0, 0, 1, 0, 0, 0, 1, 0, 0, 1] { withUnsafeBytes(of: v) { buffer.append(contentsOf: $0) } }
            try """
            { "asset": {"version": "2.0"}, "scene": 0, "scenes": [{"nodes": [0]}], "nodes": [{"mesh": 0}],
              "meshes": [{"primitives": [{"attributes": {"POSITION": 0, "TEXCOORD_0": 1}, "material": 0}]}],
              "materials": [{"pbrMetallicRoughness": {"baseColorTexture": {"index": 0}}}],
              "textures": [{"source": 0}], "images": [{"uri": "paint.png"}],
              "accessors": [{"bufferView": 0, "componentType": 5126, "count": 3, "type": "VEC3"},
                            {"bufferView": 1, "componentType": 5126, "count": 3, "type": "VEC2"}],
              "bufferViews": [{"buffer": 0, "byteOffset": 0, "byteLength": 36}, {"buffer": 0, "byteOffset": 36, "byteLength": 24}],
              "buffers": [{"uri": "data:application/octet-stream;base64,\(buffer.base64EncodedString())", "byteLength": 60}] }
            """.write(to: file, atomically: true, encoding: .utf8)
        case "usda":
            try """
            #usda 1.0
            def Xform "Root"
            {
             def Mesh "quad"
             {
              point3f[] points = [(0, 0, 0), (1, 0, 0), (1, 1, 0), (0, 1, 0)]
              int[] faceVertexCounts = [4]
              int[] faceVertexIndices = [0, 1, 2, 3]
              texCoord2f[] primvars:st = [(0, 0), (1, 0), (1, 1), (0, 1)] ( interpolation = "vertex" )
              rel material:binding = </Root/mat>
             }
             def Material "mat"
             {
              token outputs:surface.connect = </Root/mat/surface.outputs:surface>
              def Shader "surface"
              {
               uniform token info:id = "UsdPreviewSurface"
               color3f inputs:diffuseColor.connect = </Root/mat/paint.outputs:rgb>
               token outputs:surface
              }
              def Shader "paint"
              {
               uniform token info:id = "UsdUVTexture"
               asset inputs:file = @./paint.png@
               float3 outputs:rgb
              }
             }
            }
            """.write(to: file, atomically: true, encoding: .utf8)
        default:
            try "newmtl paint\nmap_Kd paint.png\n".write(to: folder.appendingPathComponent("model.mtl"), atomically: true, encoding: .utf8)
            try """
            mtllib model.mtl
            v 0 0 0
            v 1 0 0
            v 0 1 0
            vt 0 0
            vt 1 0
            vt 0 1
            usemtl paint
            f 1/1 2/2 3/3
            """.write(to: file, atomically: true, encoding: .utf8)
        }
        let texture = try #require(try Mesh(contentsOf: file).material?.texture)
        #expect(texture.width == 8 && texture.height == 4, "\(format) read \(texture.width) by \(texture.height)")
        // glTF takes the numbers as sRGB's; the others have only the file's
        // word for its colors, and P3's (200, 40, 90) is a redder sRGB.
        let red = texture[2, 2].red * 255
        #expect(format == "gltf" ? abs(red - 200) < 0.01 : red > 210, "\(format) read \(red)")
    }

    /// A map written into a USD package and read back raw is the same numbers,
    /// after a pixel of it was written as before.
    @Test func aMapGoesThroughAUSDPackageAsItsNumbers() throws {
        let words: [UInt16] = PictureFile.pixels(64) { [UInt16(1_000 + $0 * 900)] }
        let height = try Image(data: PictureFile.data(
            PictureFile.image(words: words, width: 8, height: 8, channels: 1, space: Self.space(CGColorSpace.linearGray)), as: "public.png"))
        height[3, 0] = Color(white: 0.25)
        var node = SceneNode(name: "panel")
        node.mesh = Mesh.plane(width: 2, depth: 2).parallaxMapped(height, scale: 0.1)
        let url = ollinTempURL("map-\(UUID().uuidString).usdz")
        defer { try? FileManager.default.removeItem(at: url) }
        try Scene(nodes: [node]).write(to: url)
        var pending = try Scene(contentsOf: url).nodes, read: Image?
        while let node = pending.popLast() {
            read = read ?? node.mesh?.material?.heightTexture
            pending += node.children
        }
        let map = try #require(read)
        let back = try #require(map.mapNumbers())
        for i in 0 ..< 64 {
            let want = i == 3 ? 0.25 : Double(words[i]) / 65_535
            #expect(abs(back.channel(0, at: i) - want) < 1e-4, "number \(i): \(back.channel(0, at: i)), not \(want)")
        }
    }

    /// What a wide picture and a tracker's crop are in a package: the color a
    /// viewer shows, at more than eight bits, and the number in the red.
    @Test func aPictureOfFloatsIsWrittenAsItLooks() throws {
        let wide = Image(width: 4, height: 4, color: Color(linear: 0.5, green: 0.25, blue: 0.125), for: .extended)
        wide[0, 0] = Color(displayP3: 0, green: 1, blue: 0)
        let file = try #require(wide.pngData())
        let source = try #require(CGImageSourceCreateWithData(file as CFData, nil))
        #expect(try #require(CGImageSourceCreateImageAtIndex(source, 0, nil)).bitsPerComponent == 16)
        let back = try Image(data: file, for: .wide)
        #expect(abs(back[2, 2].linearRGB.x - 0.5) < 0.001 && abs(back[2, 2].linearRGB.z - 0.125) < 0.001)
        #expect(abs(back[0, 0].displayP3Components.green - 1) < 0.001 && back[0, 0].isOutsideSRGB)
        // One with nothing wide in it too, whose dark steps the system would
        // store in linear light at eight bits: nine in ten of these are zero
        // there.
        let dark = Image(width: 64, height: 1, for: .extended)
        for x in 0 ..< 64 { dark[x, 0] = Color(white: Double(x) / 1_000) }
        let read = try Image(data: try #require(dark.pngData()))
        for x in 0 ..< 64 { #expect(abs(read[x, 0].green - Double(x) / 1_000) < 0.0002, "\(read[x, 0].green) for \(Double(x) / 1_000)") }

        let tracked = try Image(width: 4, height: 4, numbersRGBA: [UInt8](repeating: 128, count: 64)).cropped(x: 1, y: 1, width: 2, height: 2)
        let written = try #require(tracked.mapFilePicture())
        let map = try #require(Image.png(of: written))
        #expect(abs(try #require(try Image(textureData: map).mapNumbers()).channel(0, at: 0) * 255 - 128) < 0.5)
        // An untouched file of whole numbers is written as it is.
        #expect(try Self.grayRamp(Self.space(CGColorSpace.linearGray)).mapFilePicture() == nil)
    }
}
