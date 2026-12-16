import COllinShaders
import CoreGraphics
import Foundation
import ImageIO
import Metal
@testable import Ollin
import Testing
import UniformTypeIdentifiers

/// The smaller levels of a picture's texture, held against the mean of the area
/// each of their texels covers.
///
/// A picture drawn small is read from these, so what they hold is what the
/// picture looks like small. The reference here is worked out from where a texel
/// of the smaller level lies on the larger one, in doubles, with no knowledge of
/// how the framework fills them: texel `i` of `d` covers `i * s / d` to
/// `(i + 1) * s / d` of a side `s` long, and takes each texel under it by the
/// length it overlaps. A side of an odd length is the case that tells a mean
/// from two texels read at every size, which leaves texels of an odd side out.
@Suite(.serialized)
struct ImageLevelTests {

    // MARK: Reading a texture

    /// Every level of `texture` as RGBA bytes, the first included.
    static func levels(of texture: MTLTexture, on device: MTLDevice) throws -> [[UInt8]] {
        let queue = try #require(device.makeCommandQueue())
        var out: [[UInt8]] = []
        for level in 0 ..< texture.mipmapLevelCount {
            let w = max(1, texture.width >> level), h = max(1, texture.height >> level)
            let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: texture.pixelFormat,
                                                            width: w, height: h, mipmapped: false)
            d.storageMode = .shared
            let copy = try #require(device.makeTexture(descriptor: d))
            let buffer = try #require(queue.makeCommandBuffer())
            let blit = try #require(buffer.makeBlitCommandEncoder())
            blit.copy(from: texture, sourceSlice: 0, sourceLevel: level,
                      sourceOrigin: MTLOrigin(x: 0, y: 0, z: 0),
                      sourceSize: MTLSize(width: w, height: h, depth: 1),
                      to: copy, destinationSlice: 0, destinationLevel: 0,
                      destinationOrigin: MTLOrigin(x: 0, y: 0, z: 0))
            blit.endEncoding()
            buffer.commit()
            buffer.waitUntilCompleted()
            var bytes = [UInt8](repeating: 0, count: w * h * 4)
            bytes.withUnsafeMutableBytes { raw in
                copy.getBytes(raw.baseAddress!, bytesPerRow: w * 4,
                              from: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0)
            }
            if texture.pixelFormat == .bgra8Unorm_srgb || texture.pixelFormat == .bgra8Unorm {
                var i = 0
                while i < bytes.count { bytes.swapAt(i, i + 2); i += 4 }
            }
            out.append(bytes)
        }
        return out
    }

    // MARK: The reference

    static func decoded(_ byte: UInt8) -> Double { Color.srgbToLinear(Double(byte) / 255) }
    static func encoded(_ light: Double) -> Double { Color.linearToSrgb(max(0, min(1, light))) * 255 }

    /// The texels of a side `size` long that texel `index` of a side `smaller`
    /// long lies over, each with the share of the texel's span it fills.
    static func cover(_ index: Int, of smaller: Int, over size: Int) -> [(texel: Int, share: Double)] {
        let span = Double(size) / Double(smaller)
        let from = Double(index) * span, to = Double(index + 1) * span
        var out: [(Int, Double)] = []
        var texel = Int(from.rounded(.down))
        while texel < size, Double(texel) < to - 1e-12 {
            let overlap = min(to, Double(texel + 1)) - max(from, Double(texel))
            if overlap > 1e-12 { out.append((texel, overlap / span)) }
            texel += 1
        }
        return out
    }

    /// One level down from `values` (four doubles a texel, `width` by
    /// `height`): each texel the mean of the area it covers.
    static func areaMean(_ values: [Double], width: Int, height: Int) -> (values: [Double], width: Int, height: Int) {
        let w = max(1, width / 2), h = max(1, height / 2)
        var out = [Double](repeating: 0, count: w * h * 4)
        for y in 0 ..< h {
            let rows = cover(y, of: h, over: height)
            for x in 0 ..< w {
                let columns = cover(x, of: w, over: width)
                for (row, rowShare) in rows {
                    for (column, columnShare) in columns {
                        let from = (row * width + column) * 4, to = (y * w + x) * 4
                        for c in 0 ..< 4 { out[to + c] += values[from + c] * rowShare * columnShare }
                    }
                }
            }
        }
        return (out, w, h)
    }

    /// The chain below `base` (a texture's first level, RGBA bytes) as bytes:
    /// a color texture's texels read as light times coverage, a value map's as
    /// they are stored; each level the area mean of the one above, never
    /// rounded on the way down, and rounded once to be compared.
    static func chain(below base: [UInt8], width: Int, height: Int, isColor: Bool) -> [[UInt8]] {
        var values = [Double](repeating: 0, count: base.count)
        for i in 0 ..< base.count {
            values[i] = isColor && i % 4 != 3 ? decoded(base[i]) : Double(base[i]) / 255
        }
        var w = width, h = height
        var out: [[UInt8]] = []
        while w > 1 || h > 1 {
            (values, w, h) = areaMean(values, width: w, height: h)
            var bytes = [UInt8](repeating: 0, count: w * h * 4)
            for p in 0 ..< w * h {
                let coverage = (values[p * 4 + 3] * 255).rounded() / 255
                for c in 0 ..< 3 {
                    let v = isColor ? encoded(min(values[p * 4 + c], coverage)) : values[p * 4 + c] * 255
                    bytes[p * 4 + c] = UInt8(max(0, min(255, v.rounded())))
                }
                bytes[p * 4 + 3] = UInt8(max(0, min(255, (values[p * 4 + 3] * 255).rounded())))
            }
            out.append(bytes)
        }
        return out
    }

    /// How far `levels` (a texture's, the first included) sit from the area
    /// means below their own first level: the worst texel, and the mean, in
    /// codes.
    static func distance(of levels: [[UInt8]], width: Int, height: Int, isColor: Bool) -> (worst: Int, mean: Double) {
        let want = chain(below: levels[0], width: width, height: height, isColor: isColor)
        // A texture with fewer levels than its size has is as far off as it can be.
        guard levels.count == want.count + 1 else { return (255, 255) }
        var worst = 0, total = 0.0, count = 0.0
        for (level, bytes) in want.enumerated() where level + 1 < levels.count {
            for i in 0 ..< bytes.count {
                let d = abs(Int(bytes[i]) - Int(levels[level + 1][i]))
                worst = max(worst, d); total += Double(d); count += 1
            }
        }
        return (worst, count > 0 ? total / count : 0)
    }

    // MARK: Pictures

    /// A picture of noise, decoded from a PNG: opaque, or with every coverage.
    static func noise(_ width: Int, _ height: Int, translucent: Bool, seed: UInt64 = 7) throws -> Image {
        var state = seed &* 0x9E37_79B9_7F4A_7C15 | 1
        var bytes = [UInt8](repeating: 255, count: width * height * 4)
        for p in 0 ..< width * height {
            state ^= state << 13; state ^= state >> 7; state ^= state << 17
            bytes[p * 4] = UInt8(truncatingIfNeeded: state)
            bytes[p * 4 + 1] = UInt8(truncatingIfNeeded: state >> 8)
            bytes[p * 4 + 2] = UInt8(truncatingIfNeeded: state >> 16)
            if translucent { bytes[p * 4 + 3] = UInt8(truncatingIfNeeded: state >> 24) }
        }
        return try decoded(straight: bytes, width: width, height: height)
    }

    /// Straight RGBA bytes written to a PNG and decoded: the route a file takes.
    static func decoded(straight bytes: [UInt8], width: Int, height: Int) throws -> Image {
        let provider = try #require(CGDataProvider(data: Data(bytes) as CFData))
        let source = try #require(CGImage(
            width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4,
            space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.last.rawValue),
            provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent))
        let data = NSMutableData()
        let destination = try #require(CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, source, nil)
        #expect(CGImageDestinationFinalize(destination))
        return try Image(data: data as Data)
    }

    /// A strip one texel high: white, black, white, and so on, white first.
    static func strip(_ width: Int) throws -> Image {
        var bytes = [UInt8](repeating: 255, count: width * 4)
        for x in 0 ..< width where x % 2 == 1 { bytes[x * 4] = 0; bytes[x * 4 + 1] = 0; bytes[x * 4 + 2] = 0 }
        return try decoded(straight: bytes, width: width, height: 1)
    }

    // MARK: What a level holds

    /// The last level of a strip is the strip's light, whatever its length. A
    /// strip of three is two whites and a black, two thirds of white, which is
    /// 213 written down; reading two texels at every size made it 0.
    @Test(.enabled(if: Snapshot.hasMetal), arguments: [3, 7, 511, 512, 513])
    func aStripsLastLevelIsItsLight(width: Int) throws {
        let device = try #require(MTLCreateSystemDefaultDevice())
        let texture = try #require(try Self.strip(width).texture(for: device))
        let last = try #require(try Self.levels(of: texture, on: device).last)
        let whites = Double((width + 1) / 2) / Double(width)
        let want = Int(Self.encoded(whites).rounded())
        #expect(abs(Int(last[0]) - want) <= 1, "a strip of \(width) holds \(want), and its last level reads \(last[0])")
    }

    /// Every level is the area mean of the one above, to the code, at sizes
    /// whose chains pass through odd sides in one direction, in both, and in
    /// neither.
    @Test(.enabled(if: Snapshot.hasMetal),
          arguments: [(513, 7), (5, 5), (1081, 1081), (1080, 1080), (1023, 777), (1, 9)], [false, true])
    func everyLevelIsTheAreaMeanOfTheOneAbove(size: (Int, Int), translucent: Bool) throws {
        let device = try #require(MTLCreateSystemDefaultDevice())
        let picture = try Self.noise(size.0, size.1, translucent: translucent)
        let texture = try #require(picture.texture(for: device))
        let levels = try Self.levels(of: texture, on: device)
        #expect(levels.count == texture.mipmapLevelCount)
        let off = Self.distance(of: levels, width: size.0, height: size.1, isColor: true)
        #expect(off.worst <= 1, "the worst texel of \(size) is \(off.worst) codes from the area mean")
        #expect(off.mean < 0.1, "the levels of \(size) sit \(off.mean) codes from the area mean on average")
    }

    /// A value map's levels are the means of its stored values, with no curve.
    @Test(.enabled(if: Snapshot.hasMetal), arguments: [(513, 7), (1081, 541), (64, 64)])
    func aValueMapsLevelsAverageItsValues(size: (Int, Int)) throws {
        let device = try #require(MTLCreateSystemDefaultDevice())
        let picture = try Self.noise(size.0, size.1, translucent: false, seed: 11)
        let texture = try #require(picture.linearTexture(for: device))
        let levels = try Self.levels(of: texture, on: device)
        let off = Self.distance(of: levels, width: size.0, height: size.1, isColor: false)
        #expect(off.worst <= 1, "the worst texel of \(size) is \(off.worst) codes from the mean of the values")
        #expect(off.mean < 0.1)
    }

    /// Each level holds the light of the picture: the mean of a level's light
    /// is the mean of the first's. The stock blit left texels of an odd side
    /// out, and with them this.
    @Test(.enabled(if: Snapshot.hasMetal), arguments: [(1081, 1081), (513, 7), (1023, 777)])
    func everyLevelHoldsThePicturesLight(size: (Int, Int)) throws {
        let device = try #require(MTLCreateSystemDefaultDevice())
        // Smooth and bright on one side, so a column left out shows in the mean.
        var bytes = [UInt8](repeating: 255, count: size.0 * size.1 * 4)
        for y in 0 ..< size.1 {
            for x in 0 ..< size.0 {
                let v: UInt8 = (x + y) % 2 == 0 ? UInt8(40 + 200 * x / max(1, size.0 - 1)) : 12
                let i = (y * size.0 + x) * 4
                bytes[i] = v; bytes[i + 1] = v; bytes[i + 2] = v
            }
        }
        let texture = try #require(try Self.decoded(straight: bytes, width: size.0, height: size.1).texture(for: device))
        let levels = try Self.levels(of: texture, on: device)
        func light(_ level: [UInt8]) -> Double {
            var sum = 0.0
            var i = 0
            while i < level.count { sum += Self.decoded(level[i]); i += 4 }
            return sum / Double(level.count / 4)
        }
        let whole = light(levels[0])
        for (index, level) in levels.enumerated().dropFirst() {
            // Half a code of rounding a texel is all a level may be off by.
            let off = abs(Self.encoded(light(level)) - Self.encoded(whole))
            #expect(off < 0.75, "level \(index) of \(size) holds \(Self.encoded(light(level))) where the picture holds \(Self.encoded(whole))")
        }
    }

    /// A level texel whose coverage rounds to nothing keeps no color, and no
    /// texel holds more light than its coverage: a faint mark on a clear ground
    /// averages to a coverage of none while its light still rounds to a code.
    @Test(.enabled(if: Snapshot.hasMetal))
    func aLevelTexelHoldsNoMoreLightThanItsCoverage() throws {
        let device = try #require(MTLCreateSystemDefaultDevice())
        var bytes = [UInt8](repeating: 0, count: 16 * 16 * 4)
        for (x, y) in [(3, 3), (12, 5), (7, 11)] {
            let i = (y * 16 + x) * 4
            bytes[i] = 255; bytes[i + 1] = 255; bytes[i + 2] = 255; bytes[i + 3] = 5
        }
        let texture = try #require(try Self.decoded(straight: bytes, width: 16, height: 16).texture(for: device))
        let levels = try Self.levels(of: texture, on: device)
        var cleared = 0
        for (index, level) in levels.enumerated().dropFirst() {
            for p in 0 ..< level.count / 4 {
                let coverage = Double(level[p * 4 + 3]) / 255
                if level[p * 4 + 3] == 0 { cleared += 1 }
                for c in 0 ..< 3 {
                    // A stored color is the nearest code to its light, so it
                    // may sit half a code above the coverage it was held to.
                    #expect(Double(level[p * 4 + c]) <= Self.encoded(coverage) + 0.5,
                            "level \(index) holds color \(level[p * 4 + c]) at coverage \(level[p * 4 + 3])")
                }
            }
        }
        #expect(cleared > 0, "some level texel must round to no coverage, or this proves nothing")
    }

    /// A flat picture is the same code in every level, whatever the code and
    /// whatever the coverage: averaging equal texels and rounding once leaves
    /// each texel as it was.
    @Test(.enabled(if: Snapshot.hasMetal), arguments: [255, 128, 37, 1])
    func aFlatPictureKeepsItsCodeInEveryLevel(coverage: Int) throws {
        let device = try #require(MTLCreateSystemDefaultDevice())
        for value in stride(from: 0, through: 255, by: 15) {
            var bytes = [UInt8](repeating: 0, count: 13 * 9 * 4)
            for p in 0 ..< 13 * 9 {
                bytes[p * 4] = UInt8(value); bytes[p * 4 + 1] = UInt8(255 - value)
                bytes[p * 4 + 2] = UInt8((value * 7) % 256); bytes[p * 4 + 3] = UInt8(coverage)
            }
            let texture = try #require(try Self.decoded(straight: bytes, width: 13, height: 9).texture(for: device))
            let levels = try Self.levels(of: texture, on: device)
            let first = Array(levels[0][0 ..< 4])
            for (index, level) in levels.enumerated().dropFirst() {
                for p in 0 ..< level.count / 4 {
                    let texel = Array(level[p * 4 ..< p * 4 + 4])
                    #expect(texel == first, "level \(index) of a flat \(first) holds \(texel)")
                    if texel != first { return }
                }
            }
        }
    }

    // MARK: Levels when a picture is read small

    /// How many levels the texture of `picture` has now, without asking for any.
    private func levelCount(of picture: Image) throws -> Int {
        let device = try #require(MTLCreateSystemDefaultDevice())
        return try #require(picture.texture(for: device)).mipmapLevelCount
    }

    /// Noise as bytes a sketch owns, and the same noise decoded from a file.
    private static func written(_ side: Int, seed: UInt64 = 3) throws -> (written: Image, decoded: Image) {
        var state = seed &* 0x9E37_79B9_7F4A_7C15 | 1
        var bytes = [UInt8](repeating: 255, count: side * side * 4)
        for p in 0 ..< side * side {
            state ^= state << 13; state ^= state >> 7; state ^= state << 17
            bytes[p * 4] = UInt8(truncatingIfNeeded: state)
            bytes[p * 4 + 1] = UInt8(truncatingIfNeeded: state >> 8)
            bytes[p * 4 + 2] = UInt8(truncatingIfNeeded: state >> 16)
        }
        return (try Image(width: side, height: side, straightRGBA: bytes),
                try decoded(straight: bytes, width: side, height: side))
    }

    /// The most two frames differ by, in codes.
    private func apart(_ a: CGImage, _ b: CGImage) -> Int {
        let pa = pixels(of: a), pb = pixels(of: b)
        var worst = 0
        for i in 0 ..< min(pa.count, pb.count) { worst = max(worst, abs(Int(pa[i]) - Int(pb[i]))) }
        return worst
    }

    /// A picture a sketch wrote, drawn at its own size or larger, turned or
    /// not, keeps the one level it was uploaded with: nothing reads a smaller
    /// one, so none is made.
    @Test(.enabled(if: Snapshot.hasMetal), arguments: [1.0, 1.5, 3.0])
    @MainActor
    func aWrittenPictureDrawnAtItsSizeOrLargerKeepsOneLevel(shrink: Double) throws {
        final class Turned: Sketch {
            var picture = Image(width: 1, height: 1)
            var shrink = 1.0
            override var canvasSize: CanvasSize { .square(512) }
            override func draw() {
                background(.black)
                let side = Double(picture.width) * shrink
                drawImage(picture, 8, 8, side, side)
                translate(256, 256)
                rotate(0.4)
                drawImage(picture, -side / 2, -side / 2, side, side)
            }
        }
        let sketch = Turned()
        sketch.picture = try Self.written(96).written
        sketch.shrink = shrink
        _ = try OllinApp.image(of: sketch, frame: 1)
        #expect(try levelCount(of: sketch.picture) == 1)
    }

    /// Drawn smaller than it is, the same picture gets its levels, and reads as
    /// the decoded picture of the same pixels does. One level under a draw at
    /// 0.37 is one texel in seven, which shimmers when the picture moves.
    @Test(.enabled(if: Snapshot.hasMetal), arguments: [0.37, 0.5, 0.93])
    @MainActor
    func aWrittenPictureDrawnSmallReadsAsTheDecodedOne(shrink: Double) throws {
        let pair = try Self.written(512)
        func frame(_ picture: Image) throws -> CGImage {
            let sketch = Small()
            sketch.picture = picture
            sketch.shrink = shrink
            return try OllinApp.image(of: sketch, frame: 1)
        }
        let written = try frame(pair.written), decoded = try frame(pair.decoded)
        #expect(try levelCount(of: pair.written) > 1)
        #expect(apart(written, decoded) <= 1, "the written picture reads \(apart(written, decoded)) codes from the decoded one")
    }

    /// Run `sketch` for `frames` frames, each one rendered, and hand back the last.
    @MainActor
    private func lastFrame(of sketch: Sketch, frames: Int) throws -> CGImage {
        var last: CGImage?
        try OllinApp.renderFrames(sketch, frames: frames, fps: 60, skipSeconds: 0) { frame, _ in
            last = try #require(frame.image)
        }
        return try #require(last)
    }

    /// A picture written on every frame and drawn small on every frame is as
    /// smooth as a file of the pixels it ends with: each write reaches the
    /// texture, and the levels are made again for what was written.
    @Test(.enabled(if: Snapshot.hasMetal))
    @MainActor
    func aPictureWrittenAndDrawnSmallEveryFrameKeepsItsLevels() throws {
        final class Painted: Sketch {
            var picture = Image(width: 1, height: 1)
            var paints = true
            var drawn = 0
            override var canvasSize: CanvasSize { .square(512) }
            override func draw() {
                background(.black)
                if paints {
                    // A white block, further along on each frame.
                    for y in 40 ..< 104 { for x in drawn * 96 ..< drawn * 96 + 64 { picture[x, y] = .white } }
                }
                drawn += 1
                drawImage(picture, 16, 16, 190, 190)
            }
        }
        let pair = try Self.written(512, seed: 5)
        let painted = Painted()
        painted.picture = pair.written
        let got = try lastFrame(of: painted, frames: 4)
        #expect(try levelCount(of: pair.written) > 1)
        // The same pixels as a file, drawn once.
        let final = try #require(pair.written.straightPixels())
        let still = Painted()
        still.picture = try Self.decoded(straight: final, width: 512, height: 512)
        still.paints = false
        let want = try lastFrame(of: still, frames: 1)
        #expect(apart(got, want) <= 1, "the picture painted over four frames reads \(apart(got, want)) codes from a file of its pixels")
        // And the blocks are there: the painting changed the picture.
        #expect(final != (try #require(pair.decoded.straightPixels())))
    }

    /// What is remembered across a write is what was asked for, never what
    /// happened to be made, read after each of four frames that write the
    /// picture and draw it.
    ///
    /// Bytes drawn small on the first frame only: the write after it makes the
    /// picture with its levels at once, since it was read small a frame ago,
    /// and the write after that goes back to one level, since nothing then
    /// asked. A file drawn at its own size has its levels from the start,
    /// asked for or not, and its first write leaves it one level.
    @Test(.enabled(if: Snapshot.hasMetal), arguments: [true, false])
    @MainActor
    func aPictureDrawnSmallOnceGoesBackToOneLevel(startsAsAFile: Bool) throws {
        final class Once: Sketch {
            var picture = Image(width: 1, height: 1)
            var drawn = 0
            var smallOnFirstFrame = true
            override var canvasSize: CanvasSize { .square(512) }
            override func draw() {
                background(.black)
                if drawn > 0 { picture[drawn, 0] = .white }
                let small = drawn == 0 && smallOnFirstFrame
                drawImage(picture, 16, 16, small ? 60 : 256, small ? 60 : 256)
                drawn += 1
            }
        }
        let pair = try Self.written(256, seed: 23)
        let sketch = Once()
        sketch.picture = startsAsAFile ? pair.decoded : pair.written
        sketch.smallOnFirstFrame = !startsAsAFile
        var leveled: [Bool] = []
        try OllinApp.renderFrames(sketch, frames: 4, fps: 60, skipSeconds: 0) { _, _ in
            leveled.append(try self.levelCount(of: sketch.picture) > 1)
        }
        #expect(leveled == (startsAsAFile ? [true, false, false, false] : [true, true, false, false]),
                "after each frame the picture had its levels: \(leveled)")
    }

    /// A symmetry's copies are measured for themselves. Under a transform
    /// that stretches one way, a quarter turn lays a copy along the squeezed
    /// direction: the quad drawn is at the picture's own size and its copies
    /// are a quarter of it one way.
    @Test(.enabled(if: Snapshot.hasMetal))
    @MainActor
    func aSymmetrysCopiesAreMeasuredForThemselves() throws {
        final class Folded: Sketch {
            var picture = Image(width: 1, height: 1)
            var folds = 4
            override var canvasSize: CanvasSize { .square(768) }
            override func draw() {
                background(.black)
                translate(384, 384)
                scale(4, 1)
                if folds > 1 { symmetry(folds) }
                drawImage(picture, 8, 8, 16, 64)
            }
        }
        let plain = Folded()
        plain.picture = try Self.written(64, seed: 29).written
        plain.folds = 1
        _ = try OllinApp.image(of: plain, frame: 1)
        #expect(try levelCount(of: plain.picture) == 1, "the quad itself is at the picture's own size")
        let folded = Folded()
        folded.picture = try Self.written(64, seed: 29).written
        _ = try OllinApp.image(of: folded, frame: 1)
        #expect(try levelCount(of: folded.picture) > 1, "its quarter turns are a quarter of it one way")
    }

    /// The backdrop of a depth scene is read over its box like any picture, so
    /// one a sketch wrote is given its levels when the box is smaller than it,
    /// and reads as a file of the same pixels does.
    @Test(.enabled(if: Snapshot.hasMetal))
    @MainActor
    func aDepthScenesBackdropDrawnSmallReadsItsLevels() throws {
        final class Staged: Sketch {
            var picture = Image(width: 1, height: 1)
            let depth = Image(width: 8, height: 8, color: Color(white: 0.5))
            override var canvasSize: CanvasSize { .square(256) }
            override func draw() {
                background(.black)
                drawDepthScene(color: picture, depth: depth, in: Rectangle(x: 16, y: 16, width: 190, height: 190))
            }
        }
        let pair = try Self.written(512, seed: 31)
        func frame(_ picture: Image) throws -> CGImage {
            let sketch = Staged()
            sketch.picture = picture
            return try OllinApp.image(of: sketch, frame: 1)
        }
        #expect(apart(try frame(pair.written), try frame(pair.decoded)) <= 1)
        #expect(try levelCount(of: pair.written) > 1)
        // The same pixels with one level are another picture here, or the
        // box is not small enough to tell.
        let single = try Self.oneLevel(of: try #require(pair.written.straightPixels()), side: 512)
        #expect(apart(try frame(single), try frame(pair.decoded)) > 16)
    }

    /// A texture of one level holding `bytes`, wrapped: drawn as it stands,
    /// since a wrapped texture is not the framework's to fill.
    static func oneLevel(of bytes: [UInt8], side: Int, format: MTLPixelFormat = .rgba8Unorm_srgb) throws -> Image {
        let device = try #require(MTLCreateSystemDefaultDevice())
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format, width: side, height: side, mipmapped: false)
        descriptor.usage = .shaderRead
        let texture = try #require(device.makeTexture(descriptor: descriptor))
        bytes.withUnsafeBytes { raw in
            texture.replace(region: MTLRegionMake2D(0, 0, side, side), mipmapLevel: 0,
                            withBytes: raw.baseAddress!, bytesPerRow: side * 4)
        }
        return Image(texture: texture)
    }

    /// A slit scan's delay map is stretched over its layer, so a map larger
    /// than the layer is read small: fine stripes of 0 and 1 are the delay in
    /// between, for a map a sketch wrote as for a file.
    @Test(.enabled(if: Snapshot.hasMetal))
    @MainActor
    func aSlitScansMapLargerThanItsLayerReadsItsLevels() throws {
        final class Scanned: Sketch {
            var map = Image(width: 1, height: 1)
            var history: LayerHistory!
            override var canvasSize: CanvasSize { .square(64) }
            override func setup() { history = makeLayerHistory(capacity: 8) }
            override func draw() {
                background(.black)
                let scene = makeRenderTarget(width: 64, height: 64)
                withTarget(scene) { background(Color(white: Double(frameCount % 8) / 8)) }
                drawImage(scene.filtered(.slitScan(history, delay: .map(map))).image, 0, 0)
            }
        }
        var bytes = [UInt8](repeating: 255, count: 256 * 256 * 4)
        for y in 0 ..< 256 {
            for x in 0 ..< 256 where x % 4 == 1 || x % 4 == 2 {
                let i = (y * 256 + x) * 4
                bytes[i] = 0; bytes[i + 1] = 0; bytes[i + 2] = 0
            }
        }
        func frame(_ map: Image) throws -> CGImage {
            let sketch = Scanned()
            sketch.map = map
            return try lastFrame(of: sketch, frames: 9)
        }
        let written = try frame(try Image(width: 256, height: 256, straightRGBA: bytes))
        let decoded = try frame(try Self.decoded(straight: bytes, width: 256, height: 256))
        #expect(apart(written, decoded) <= 1, "a written map reads \(apart(written, decoded)) codes from the same map as a file")
        // The same map with one level reads a stripe, not the delay between
        // them, and shows another frame: the map is read, and read small.
        let single = try frame(try Self.oneLevel(of: bytes, side: 256, format: .rgba8Unorm))
        #expect(apart(single, decoded) > 16, "one level reads \(apart(single, decoded)) codes from the levels, which tells nothing apart")
    }

    /// A picture drawn at its own size and then small in one frame, or the
    /// other way about, is right in both places: the first draw's texture is
    /// left to the draw that took it when the second asks for more.
    @Test(.enabled(if: Snapshot.hasMetal), arguments: [true, false])
    @MainActor
    func aPictureDrawnBothWaysInOneFrameIsRightInBoth(smallFirst: Bool) throws {
        final class Both: Sketch {
            var picture = Image(width: 1, height: 1)
            var smallFirst = true
            override var canvasSize: CanvasSize { .square(512) }
            override func draw() {
                background(.black)
                // A shape between the two, so they are two runs: the second
                // asks for a texture the first was already handed.
                fill(.red); noStroke()
                if smallFirst { drawImage(picture, 300, 16, 96, 96) } else { drawImage(picture, 16, 16, 256, 256) }
                drawRect(400, 400, 8, 8)
                if smallFirst { drawImage(picture, 16, 16, 256, 256) } else { drawImage(picture, 300, 16, 96, 96) }
            }
        }
        let pair = try Self.written(256, seed: 9)
        func frame(_ picture: Image) throws -> CGImage {
            let sketch = Both()
            sketch.picture = picture
            sketch.smallFirst = smallFirst
            return try OllinApp.image(of: sketch, frame: 1)
        }
        #expect(apart(try frame(pair.written), try frame(pair.decoded)) <= 1)
    }

    /// A kept batch is replayed at any size, so the picture in it has its
    /// levels whatever size it was recorded at.
    @Test(.enabled(if: Snapshot.hasMetal))
    @MainActor
    func aKeptBatchReplayedSmallReadsItsPicturesLevels() throws {
        final class Kept: Sketch {
            var picture = Image(width: 1, height: 1)
            var kept: Batch?
            override var canvasSize: CanvasSize { .square(512) }
            override func setup() {
                kept = makeBatch { self.drawImage(self.picture, 0, 0, 512, 512) }
            }
            override func draw() {
                background(.black)
                guard let kept else { return }
                translate(16, 16)
                scale(0.37)
                drawBatch(kept)
            }
        }
        let pair = try Self.written(512, seed: 13)
        func frame(_ picture: Image) throws -> CGImage {
            let sketch = Kept()
            sketch.picture = picture
            return try OllinApp.image(of: sketch, frame: 1)
        }
        #expect(apart(try frame(pair.written), try frame(pair.decoded)) <= 1)
    }

    /// Hard squares when enlarged, and the levels when drawn small: the
    /// nearest read only changes a picture drawn larger than it is.
    @Test(.enabled(if: Snapshot.hasMetal))
    @MainActor
    func aNearestReadDrawnSmallStillReadsTheLevels() throws {
        final class Hard: Sketch {
            var picture = Image(width: 1, height: 1)
            override var canvasSize: CanvasSize { .square(512) }
            override func draw() {
                background(.black)
                imageSampling(.nearest)
                drawImage(picture, 16, 16, 190, 190)
            }
        }
        let pair = try Self.written(512, seed: 17)
        func frame(_ picture: Image) throws -> CGImage {
            let sketch = Hard()
            sketch.picture = picture
            return try OllinApp.image(of: sketch, frame: 1)
        }
        #expect(apart(try frame(pair.written), try frame(pair.decoded)) <= 1)
        #expect(try levelCount(of: pair.written) > 1)
    }

    /// A build committed on one queue and not waited for is whole by the time
    /// a reader with no queue is handed the texture: that reader waits. The
    /// queue is held behind an event, so the build cannot have run when the
    /// call that committed it returns, on any machine, and runs only once the
    /// event is signaled a moment into the reader's wait.
    @Test(.enabled(if: Snapshot.hasMetal))
    func aReaderOffTheBuildsQueueWaitsForIt() throws {
        let device = try #require(MTLCreateSystemDefaultDevice())
        let queue = try #require(device.makeCommandQueue())
        let gate = try #require(device.makeSharedEvent())
        let hold = try #require(queue.makeCommandBuffer())
        hold.encodeWaitForEvent(gate, value: 1)
        hold.commit()

        let picture = try Self.written(701, seed: 21).written
        let first = try #require(picture.texture(for: device, minified: true, ordering: queue))
        #expect(picture.hasUnsettledLevels, "the build is behind the held queue, so it has not run")
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.2) { gate.signaledValue = 1 }
        let again = try #require(picture.texture(for: device))
        #expect(first === again)
        #expect(!picture.hasUnsettledLevels, "a reader with no queue was handed a texture still being filled")
        let levels = try Self.levels(of: again, on: device)
        #expect(Self.distance(of: levels, width: 701, height: 701, isColor: true).worst <= 1)
    }

    // MARK: How small a quad reads its picture

    private func quad(_ corners: [(Float, Float)], uv: (Float, Float, Float, Float) = (0, 0, 1, 1)) -> [OllinImageVertex] {
        let tint = SIMD4<Float>(1, 1, 1, 1)
        func vertex(_ i: Int, _ u: Float, _ v: Float) -> OllinImageVertex {
            OllinImageVertex(position: SIMD2(corners[i].0, corners[i].1), uv: SIMD2(u, v), tint: tint)
        }
        let tl = vertex(0, uv.0, uv.1), tr = vertex(1, uv.2, uv.1)
        let br = vertex(2, uv.2, uv.3), bl = vertex(3, uv.0, uv.3)
        return [tl, tr, br, tl, br, bl]
    }

    /// The texels a quad lands on a canvas unit: one at the picture's own size,
    /// two at half, the same however the quad is turned or mirrored, and the
    /// squeezed side's count when only one side is squeezed.
    @Test func theTexelsAQuadLandsOnACanvasUnit() {
        func rate(_ corners: [(Float, Float)], uv: (Float, Float, Float, Float) = (0, 0, 1, 1)) -> Float {
            Drawer.texelRate(of: quad(corners, uv: uv)[...], width: 100, height: 50)
        }
        #expect(abs(rate([(0, 0), (100, 0), (100, 50), (0, 50)]) - 1) < 1e-4)
        #expect(abs(rate([(0, 0), (50, 0), (50, 25), (0, 25)]) - 2) < 1e-4)
        #expect(abs(rate([(0, 0), (300, 0), (300, 150), (0, 150)]) - 1.0 / 3) < 1e-4)
        // Squeezed along one side to a quarter: four texels to a unit that way.
        #expect(abs(rate([(0, 0), (100, 0), (100, 12.5), (0, 12.5)]) - 4) < 1e-4)
        #expect(abs(rate([(0, 0), (400, 0), (400, 12.5), (0, 12.5)]) - 4) < 1e-4)
        // Turned by 30 degrees at its own size, and mirrored.
        let c = Float(0.8660254), s = Float(0.5)
        #expect(abs(rate([(0, 0), (100 * c, 100 * s), (100 * c - 50 * s, 100 * s + 50 * c), (-50 * s, 50 * c)]) - 1) < 1e-3)
        #expect(abs(rate([(100, 0), (0, 0), (0, 50), (100, 50)]) - 1) < 1e-4)
        // A part of the picture counts its own texels: a quarter of it on the
        // whole box is half a texel a unit, and half of it across on the whole
        // box is still one texel a unit down.
        #expect(abs(rate([(0, 0), (100, 0), (100, 50), (0, 50)], uv: (0, 0, 0.5, 0.5)) - 0.5) < 1e-4)
        #expect(abs(rate([(0, 0), (100, 0), (100, 50), (0, 50)], uv: (0.25, 0, 0.75, 1)) - 1) < 1e-4)
        // Sheared almost flat: its sides keep their lengths and it is read very small.
        #expect(rate([(0, 0), (100, 0), (199, 5), (99, 5)]) > 9)
        // No area, nothing drawn, nothing asked for.
        #expect(rate([(0, 0), (100, 0), (100, 0), (0, 0)]) == 0)
    }

    // MARK: What a draw shows

    final class Small: Sketch {
        var picture = Image(width: 1, height: 1)
        var shrink = 0.25
        override var canvasSize: CanvasSize { .square(512) }
        override func draw() {
            background(.black)
            let side = Double(picture.width) * shrink
            drawImage(picture, 16, 16, side, side)
        }
    }

    /// A one-pixel checker of an odd size drawn at a quarter is the flat gray
    /// a checker is, 188. With texels of each odd side left out of the levels
    /// it ran from 189 to 255 in bands.
    @Test(.enabled(if: Snapshot.hasMetal), arguments: [1081, 1023, 1080])
    @MainActor
    func aCheckerOfAnOddSizeDrawnSmallIsFlat(side: Int) throws {
        var bytes = [UInt8](repeating: 255, count: side * side * 4)
        for y in 0 ..< side {
            for x in 0 ..< side where (x + y) % 2 == 1 {
                let i = (y * side + x) * 4
                bytes[i] = 0; bytes[i + 1] = 0; bytes[i + 2] = 0
            }
        }
        let sketch = Small()
        sketch.picture = try Self.decoded(straight: bytes, width: side, height: side)
        let frame = try OllinApp.image(of: sketch, frame: 1)
        let p = pixels(of: frame)
        var low = 255, high = 0, sum = 0, count = 0
        let reach = side / 4
        for y in stride(from: 24, to: 16 + reach - 8, by: 3) {
            for x in stride(from: 24, to: 16 + reach - 8, by: 3) {
                let v = Int(p[(y * frame.width + x) * 4])
                low = min(low, v); high = max(high, v); sum += v; count += 1
            }
        }
        let mean = Double(sum) / Double(count)
        #expect(abs(mean - 188) < 2, "a checker of \(side) drawn small is 188, and reads \(mean)")
        #expect(high - low <= 5, "and flat: it runs \(low) to \(high)")
    }
}
