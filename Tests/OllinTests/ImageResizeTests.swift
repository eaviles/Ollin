import CoreGraphics
import Foundation
import ImageIO
import Metal
@testable import Ollin
import Testing
import UniformTypeIdentifiers

/// A picture made smaller or larger on the CPU: `resized`, a file loaded under
/// a `maxSide`, and the copy a picture too large for a texture is drawn through.
///
/// The reference is the light under each pixel of the result, in doubles: for a
/// smaller copy the mean of the area the pixel covers, for a larger one the
/// reading between the four pixel centers it lies among. Colors are compared as
/// light, since the resampler may place a sample a hundredth of a pixel off
/// where a side does not divide evenly, which is a code or two only where a
/// dark pixel sits beside a bright one.
@Suite
struct ImageResizeTests {

    // MARK: Pictures and readings

    static func light(_ byte: UInt8) -> Double { Color.srgbToLinear(Double(byte) / 255) }
    static func code(_ light: Double) -> Double { Color.linearToSrgb(max(0, min(1, light))) * 255 }

    static func noise(_ width: Int, _ height: Int, translucent: Bool = false, seed: UInt64 = 7) -> [UInt8] {
        var state = seed &* 0x9E37_79B9_7F4A_7C15 | 1
        var bytes = [UInt8](repeating: 255, count: width * height * 4)
        for p in 0 ..< width * height {
            state ^= state << 13; state ^= state >> 7; state ^= state << 17
            bytes[p * 4] = UInt8(truncatingIfNeeded: state)
            bytes[p * 4 + 1] = UInt8(truncatingIfNeeded: state >> 8)
            bytes[p * 4 + 2] = UInt8(truncatingIfNeeded: state >> 16)
            if translucent { bytes[p * 4 + 3] = UInt8(truncatingIfNeeded: state >> 24) }
        }
        return bytes
    }

    /// One-pixel bars, white first: across when `vertical`, else down.
    static func bars(_ width: Int, _ height: Int, vertical: Bool = true, dark: UInt8 = 0) -> [UInt8] {
        var bytes = [UInt8](repeating: 255, count: width * height * 4)
        for y in 0 ..< height {
            for x in 0 ..< width where (vertical ? x : y) % 2 == 1 {
                let i = (y * width + x) * 4
                bytes[i] = dark; bytes[i + 1] = dark; bytes[i + 2] = dark
            }
        }
        return bytes
    }

    static func picture(_ bytes: [UInt8], _ width: Int, _ height: Int) throws -> Image {
        try Image(width: width, height: height, straightRGBA: bytes)
    }

    static func bytes(of image: Image) throws -> [UInt8] { try #require(image.straightPixels()) }

    /// The share of each pixel of a side `size` long under pixel `index` of a
    /// side `smaller` long.
    static func cover(_ index: Int, of smaller: Int, over size: Int) -> [(pixel: Int, share: Double)] {
        let span = Double(size) / Double(smaller)
        let from = Double(index) * span, to = Double(index + 1) * span
        var out: [(Int, Double)] = []
        var pixel = Int(from.rounded(.down))
        while pixel < size, Double(pixel) < to - 1e-12 {
            let overlap = min(to, Double(pixel + 1)) - max(from, Double(pixel))
            if overlap > 1e-12 { out.append((pixel, overlap / span)) }
            pixel += 1
        }
        return out
    }

    /// The two pixels of a side `size` long that pixel `index` of a longer side
    /// lies between, each by how near it is, the ends repeated past the edge.
    static func between(_ index: Int, of larger: Int, over size: Int) -> [(pixel: Int, share: Double)] {
        let at = (Double(index) + 0.5) * Double(size) / Double(larger) - 0.5
        let first = Int(at.rounded(.down)), part = at - Double(first)
        return [(max(0, min(size - 1, first)), 1 - part), (max(0, min(size - 1, first + 1)), part)]
    }

    /// What `bytes` (straight RGBA) should be at a new size, as light times
    /// coverage and coverage, four doubles a pixel.
    static func reference(_ bytes: [UInt8], _ width: Int, _ height: Int, to newWidth: Int, _ newHeight: Int) -> [Double] {
        func taps(_ index: Int, _ new: Int, _ old: Int) -> [(pixel: Int, share: Double)] {
            new == old ? [(index, 1)] : new < old ? cover(index, of: new, over: old) : between(index, of: new, over: old)
        }
        var out = [Double](repeating: 0, count: newWidth * newHeight * 4)
        for y in 0 ..< newHeight {
            let rows = taps(y, newHeight, height)
            for x in 0 ..< newWidth {
                for (row, rowShare) in rows {
                    for (column, columnShare) in taps(x, newWidth, width) {
                        let i = (row * width + column) * 4, o = (y * newWidth + x) * 4
                        let coverage = Double(bytes[i + 3]) / 255, share = rowShare * columnShare
                        for c in 0 ..< 3 { out[o + c] += light(bytes[i + c]) * coverage * share }
                        out[o + 3] += coverage * share
                    }
                }
            }
        }
        return out
    }

    /// The worst a resized picture's bytes sit from the reference, as light
    /// times coverage, and as coverage.
    static func distance(_ got: [UInt8], from want: [Double]) -> Double {
        var worst = 0.0
        for p in 0 ..< got.count / 4 {
            let coverage = Double(got[p * 4 + 3]) / 255
            worst = max(worst, abs(coverage - want[p * 4 + 3]))
            for c in 0 ..< 3 { worst = max(worst, abs(light(got[p * 4 + c]) * coverage - want[p * 4 + c])) }
        }
        return worst
    }

    // MARK: Smaller

    /// One-pixel bars of black and white at half size are half the light, 188
    /// written down, in every pixel, the edges included. Averaging the numbers
    /// the picture stores gave 128.
    @Test(arguments: [true, false])
    func fineBarsAtHalfSizeAreHalfTheLight(vertical: Bool) throws {
        let small = try Self.picture(Self.bars(64, 48, vertical: vertical), 64, 48).resized(width: 32, height: 24)
        let got = try Self.bytes(of: small)
        for p in 0 ..< 32 * 24 {
            #expect(abs(Int(got[p * 4]) - 188) <= 1, "pixel \(p % 32), \(p / 32) reads \(got[p * 4])")
            if abs(Int(got[p * 4]) - 188) > 1 { return }
        }
    }

    /// A side that divides evenly gives the mean of the area under each pixel
    /// to the code, across and down alike, for an opaque picture and a
    /// translucent one.
    @Test(arguments: [(64, 48, 32, 24), (64, 48, 16, 12), (81, 27, 27, 9), (64, 48, 64, 12), (64, 48, 8, 48),
                      (60, 100, 12, 20), (35, 63, 5, 9)], [false, true])
    func aSmallerCopyOfAnEvenShareIsTheAreaMean(sizes: (Int, Int, Int, Int), translucent: Bool) throws {
        let source = Self.noise(sizes.0, sizes.1, translucent: translucent)
        let small = try Self.picture(source, sizes.0, sizes.1).resized(width: sizes.2, height: sizes.3)
        #expect(small.width == sizes.2 && small.height == sizes.3)
        let off = Self.distance(try Self.bytes(of: small),
                                from: Self.reference(source, sizes.0, sizes.1, to: sizes.2, sizes.3))
        // A code is 0.0003 of light near black and 0.009 near white.
        #expect(off < 0.006, "the worst pixel of \(sizes) is \(off) of light from the area mean")
    }

    /// Any other share is that mean of a picture moved by under a hundredth of
    /// a pixel: on noise, where every pixel differs from the next by half the
    /// range, that is about a hundredth of the range.
    @Test(arguments: [(64, 48, 21, 17), (65, 33, 32, 16), (513, 9, 256, 4), (100, 100, 99, 51), (1081, 3, 270, 1)])
    func aSmallerCopyOfAnyShareIsTheAreaMean(sizes: (Int, Int, Int, Int)) throws {
        let source = Self.noise(sizes.0, sizes.1, translucent: true, seed: 5)
        let small = try Self.picture(source, sizes.0, sizes.1).resized(width: sizes.2, height: sizes.3)
        let off = Self.distance(try Self.bytes(of: small),
                                from: Self.reference(source, sizes.0, sizes.1, to: sizes.2, sizes.3))
        #expect(off < 0.016, "the worst pixel of \(sizes) is \(off) of light from the area mean")
    }

    /// A picture at one pixel is its mean light, whatever its shape.
    @Test(arguments: [(64, 64), (250, 3), (3, 251), (97, 61)])
    func aCopyOfOnePixelIsThePicturesLight(size: (Int, Int)) throws {
        let source = Self.noise(size.0, size.1, seed: 9)
        let one = try Self.bytes(of: Self.picture(source, size.0, size.1).resized(width: 1, height: 1))
        for c in 0 ..< 3 {
            var sum = 0.0
            for p in 0 ..< size.0 * size.1 { sum += Self.light(source[p * 4 + c]) }
            let want = Self.code(sum / Double(size.0 * size.1))
            #expect(abs(Double(one[c]) - want) <= 1, "channel \(c) of \(size) reads \(one[c]) where the light is \(want)")
        }
    }

    /// A half-size copy is the second level of the picture's own texture: the
    /// same mean, made in two places.
    @Test(.enabled(if: Snapshot.hasMetal))
    func aHalfSizeCopyIsTheTexturesSecondLevel() throws {
        let device = try #require(MTLCreateSystemDefaultDevice())
        let source = Self.noise(128, 96, seed: 13)
        let picture = try Self.picture(source, 128, 96)
        let small = try Self.bytes(of: picture.resized(width: 64, height: 48))
        let texture = try #require(picture.texture(for: device, minified: true))
        let second = try ImageLevelTests.levels(of: texture, on: device)[1]
        var worst = 0
        for i in 0 ..< small.count { worst = max(worst, abs(Int(small[i]) - Int(second[i]))) }
        #expect(worst <= 1, "the copy sits \(worst) codes from the texture's second level")
    }

    /// A picture large enough to be worked in several bands of rows, on its
    /// way in and on its way out, is the same picture a small one would be:
    /// every band lands in its own rows.
    @Test(arguments: [(700, 600, 350, 300), (700, 600, 1100, 900), (700, 600, 700, 250), (300, 900, 900, 900),
                      (1400, 300, 700, 600), (500, 1200, 500, 400)])
    func aPictureWorkedInBandsComesOutWhole(sizes: (Int, Int, Int, Int)) throws {
        let source = Self.noise(sizes.0, sizes.1, translucent: true, seed: 17)
        let copy = try Self.picture(source, sizes.0, sizes.1).resized(width: sizes.2, height: sizes.3)
        let off = Self.distance(try Self.bytes(of: copy),
                                from: Self.reference(source, sizes.0, sizes.1, to: sizes.2, sizes.3))
        #expect(off < 0.016, "the worst pixel of \(sizes) is \(off) of light from where it belongs")
    }

    // MARK: Larger

    /// A larger copy reads between the picture's pixel centers, each by how
    /// near it is, in light.
    @Test(arguments: [(8, 6, 16, 12), (8, 6, 20, 15), (21, 5, 64, 5), (10, 10, 10, 37)])
    func aLargerCopyIsReadBetweenPixelCenters(sizes: (Int, Int, Int, Int)) throws {
        let source = Self.noise(sizes.0, sizes.1, translucent: true, seed: 3)
        let large = try Self.picture(source, sizes.0, sizes.1).resized(width: sizes.2, height: sizes.3)
        let off = Self.distance(try Self.bytes(of: large),
                                from: Self.reference(source, sizes.0, sizes.1, to: sizes.2, sizes.3))
        #expect(off < 0.016, "the worst pixel of \(sizes) is \(off) of light from the reading between centers")
    }

    // MARK: What a copy keeps

    /// The same size is the same pixels in a picture of its own, and a side
    /// that does not change keeps its detail to the pixel.
    @Test func theSameSizeIsACopyAndAnUnchangedSideIsLeftAlone() throws {
        let source = Self.noise(40, 30, translucent: true, seed: 11)
        let picture = try Self.picture(source, 40, 30)
        let same = picture.resized(width: 40, height: 30)
        #expect(same !== picture)
        #expect(try Self.bytes(of: same) == source)
        // Bars across, the height halved: every row is the bars still.
        let bars = Self.bars(40, 30)
        let squashed = try Self.bytes(of: Self.picture(bars, 40, 30).resized(width: 40, height: 15))
        #expect(squashed == Self.bars(40, 15))
    }

    /// Every color at every coverage comes through: a flat picture halved or
    /// doubled is the same flat picture. A resize through a bitmap that holds
    /// each color multiplied by its coverage in eight bits lost the color at
    /// low coverage.
    @Test func everyColorAtEveryCoverageComesThrough() throws {
        var worst = 0, at = (0, 0)
        for coverage in [1, 2, 3, 7, 16, 64, 128, 200, 254, 255] {
            for value in stride(from: 0, through: 255, by: 5) {
                var flat = [UInt8](repeating: 0, count: 6 * 4 * 4)
                for p in 0 ..< 24 {
                    flat[p * 4] = UInt8(value); flat[p * 4 + 1] = UInt8(255 - value)
                    flat[p * 4 + 2] = UInt8((value * 3) % 256); flat[p * 4 + 3] = UInt8(coverage)
                }
                let picture = try Self.picture(flat, 6, 4)
                for (w, h) in [(3, 2), (12, 8), (5, 3)] {
                    let got = try Self.bytes(of: picture.resized(width: w, height: h))
                    for p in 0 ..< w * h {
                        for c in 0 ..< 4 {
                            let d = abs(Int(got[p * 4 + c]) - Int(flat[c]))
                            if d > worst { worst = d; at = (value, coverage) }
                        }
                    }
                }
            }
        }
        #expect(worst == 0, "a flat picture came back \(worst) codes off at value \(at.0), coverage \(at.1)")
    }

    /// A clear pixel has no color to give: a dark color beside a clear ground
    /// that a file left white underneath stays the dark color where the two
    /// meet, at whatever coverage the meeting has. Averaged without their
    /// coverage, the hidden white would light every pixel on the edge.
    @Test func aClearPixelsHiddenColorNeverShows() throws {
        var bytes = [UInt8](repeating: 0, count: 16 * 8 * 4)
        for y in 0 ..< 8 {
            for x in 0 ..< 16 {
                let i = (y * 16 + x) * 4
                if x < 7 { bytes[i] = 40; bytes[i + 1] = 90; bytes[i + 2] = 160; bytes[i + 3] = 255 }
                else { bytes[i] = 255; bytes[i + 1] = 255; bytes[i + 2] = 255; bytes[i + 3] = 0 }
            }
        }
        // Wrapped as a file would be, so the hidden white is really in the bytes.
        let picture = try ImageLevelTests.decoded(straight: bytes, width: 16, height: 8)
        for (w, h) in [(8, 4), (5, 3), (40, 20)] {
            let got = try Self.bytes(of: picture.resized(width: w, height: h))
            var mixed = 0
            for p in 0 ..< w * h where got[p * 4 + 3] > 0 {
                if got[p * 4 + 3] < 255 { mixed += 1 }
                let color = [Int(got[p * 4]), Int(got[p * 4 + 1]), Int(got[p * 4 + 2])]
                // A color at a coverage of a few codes is named coarsely by
                // eight bits of each; four codes is far from the white.
                #expect(abs(color[0] - 40) <= 4 && abs(color[1] - 90) <= 4 && abs(color[2] - 160) <= 4,
                        "a covered pixel of \(w) by \(h) reads \(color) at coverage \(got[p * 4 + 3])")
            }
            #expect(mixed > 0, "some pixel must straddle the edge, or this proves nothing")
        }
    }

    /// A pixel of the copy whose coverage rounds to nothing has no color: a
    /// faint mark on a clear ground, averaged over sixteen pixels, is too
    /// little coverage to write down, and its color is not left behind under
    /// a coverage of zero.
    @Test func aPixelOfNoCoverageHasNoColor() throws {
        var bytes = [UInt8](repeating: 0, count: 8 * 8 * 4)
        for (x, y) in [(1, 1), (6, 5)] {
            let i = (y * 8 + x) * 4
            bytes[i] = 200; bytes[i + 1] = 100; bytes[i + 2] = 50; bytes[i + 3] = 2
        }
        let got = try Self.bytes(of: Self.picture(bytes, 8, 8).resized(width: 2, height: 2))
        var cleared = 0
        for p in 0 ..< 4 where got[p * 4 + 3] == 0 {
            cleared += 1
            #expect(got[p * 4] == 0 && got[p * 4 + 1] == 0 && got[p * 4 + 2] == 0,
                    "a pixel of no coverage holds \(Array(got[p * 4 ..< p * 4 + 3]))")
        }
        #expect(cleared == 4, "two parts in 255 over sixteen pixels is no coverage at eight bits")
    }

    /// A dark ground beside a bright edge is no darker for it, and the bright
    /// side no brighter: the weights only average, so a copy holds nothing
    /// outside the two tones the picture has.
    @Test func aBrightEdgeLeavesNoLineBesideIt() throws {
        var bytes = [UInt8](repeating: 255, count: 60 * 6 * 4)
        for y in 0 ..< 6 {
            for x in 0 ..< 60 {
                let i = (y * 60 + x) * 4
                let tone: UInt8 = x < 31 ? 40 : 200
                bytes[i] = tone; bytes[i + 1] = tone; bytes[i + 2] = tone
            }
        }
        let picture = try Self.picture(bytes, 60, 6)
        for (w, h) in [(20, 2), (23, 3), (150, 15), (97, 6)] {
            let got = try Self.bytes(of: picture.resized(width: w, height: h))
            var low = 255, high = 0
            for p in 0 ..< w * h { low = min(low, Int(got[p * 4])); high = max(high, Int(got[p * 4])) }
            #expect(low == 40 && high == 200, "at \(w) by \(h) the picture runs \(low) to \(high)")
        }
    }

    /// A mark stays where it is: the middle of its light lands where the mark's
    /// own middle scales to, across and down, smaller and larger. The smaller
    /// sizes are ones whose pixel edges the mark's own edges fall on: a mean
    /// by area puts a mark's light in the pixels it lies under, whole pixels
    /// at a time, so only such a mark keeps its middle to a fraction of one.
    @Test(arguments: [(20, 30), (10, 15), (80, 120), (40, 15), (10, 60), (93, 141)])
    func aMarkStaysWhereItIs(size: (Int, Int)) throws {
        var bytes = [UInt8](repeating: 0, count: 40 * 60 * 4)
        for p in 0 ..< 40 * 60 { bytes[p * 4 + 3] = 255 }
        for y in 44 ..< 48 { for x in 8 ..< 12 { let i = (y * 40 + x) * 4; bytes[i] = 255; bytes[i + 1] = 255; bytes[i + 2] = 255 } }
        let got = try Self.bytes(of: Self.picture(bytes, 40, 60).resized(width: size.0, height: size.1))
        var sum = 0.0, sumX = 0.0, sumY = 0.0
        for y in 0 ..< size.1 {
            for x in 0 ..< size.0 {
                let l = Self.light(got[(y * size.0 + x) * 4])
                sum += l; sumX += l * (Double(x) + 0.5); sumY += l * (Double(y) + 0.5)
            }
        }
        let wantX = 10.0 * Double(size.0) / 40, wantY = 46.0 * Double(size.1) / 60
        #expect(abs(sumX / sum - wantX) < 0.05, "across: \(sumX / sum) where the mark is at \(wantX)")
        #expect(abs(sumY / sum - wantY) < 0.05, "down: \(sumY / sum) where the mark is at \(wantY)")
        // And all of its light is there: sixteen white pixels' worth, scaled.
        let want = 16.0 * Double(size.0 * size.1) / Double(40 * 60)
        #expect(abs(sum - want) < want * 0.01, "the mark holds \(sum) of light where it had \(want)")
    }

    // MARK: A map of numbers

    /// A map's bytes are numbers, and a smaller map holds their means: bars of
    /// 0 and 255 at half size are 128 in every channel, not the 188 that half
    /// the light of white is, and the copy is still a map.
    @Test func aMapOfNumbersIsResizedAsNumbers() throws {
        var bytes = [UInt8](repeating: 0, count: 32 * 8 * 4)
        for y in 0 ..< 8 { for x in 0 ..< 32 where x % 2 == 0 { let i = (y * 32 + x) * 4; for c in 0 ..< 4 { bytes[i + c] = 255 } } }
        let map = try Image(width: 32, height: 8, numbersRGBA: bytes)
        let small = map.resized(width: 16, height: 4)
        #expect(small.holdsNumbers)
        let got = try #require(small.premultipliedPixels())
        for p in 0 ..< 16 * 4 {
            for c in 0 ..< 4 { #expect(abs(Int(got[p * 4 + c]) - 128) <= 1, "a map's mean of 0 and 255 reads \(got[p * 4 + c])") }
            if abs(Int(got[p * 4]) - 128) > 1 { return }
        }
    }

    // MARK: A file loaded smaller

    /// A picture's bytes as a file of `type`.
    static func file(_ bytes: [UInt8], _ width: Int, _ height: Int, as type: UTType) throws -> Data {
        let provider = try #require(CGDataProvider(data: Data(bytes) as CFData))
        let source = try #require(CGImage(
            width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4,
            space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
            provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent))
        let data = NSMutableData()
        let destination = try #require(CGImageDestinationCreateWithData(data, type.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, source, [kCGImageDestinationLossyCompressionQuality: 1.0] as CFDictionary)
        #expect(CGImageDestinationFinalize(destination))
        return data as Data
    }

    /// A file loaded at half its size has the tone its pixels add up to,
    /// whatever kind of file it is. Bars two pixels wide survive a lossy file,
    /// and a quarter of the size then averages a white pair with a black one.
    /// The system's own smaller decode gave 127 for a PNG, a JPEG, and a TIFF,
    /// and 187 for a HEIC.
    @Test(arguments: ["png", "jpeg", "tiff", "heic"])
    func aFileLoadedSmallerHasTheTonesItsPixelsAddUpTo(kind: String) throws {
        let type = try #require(UTType(filenameExtension: kind))
        var bytes = [UInt8](repeating: 255, count: 256 * 64 * 4)
        for y in 0 ..< 64 { for x in 0 ..< 256 where (x / 2) % 2 == 1 { let i = (y * 256 + x) * 4; bytes[i] = 0; bytes[i + 1] = 0; bytes[i + 2] = 0 } }
        let data = try Self.file(bytes, 256, 64, as: type)
        let small = try Image(data: data, maxSide: 64)
        #expect(small.width == 64 && small.height == 16)
        let got = try Self.bytes(of: small)
        var sum = 0.0, low = 255, high = 0
        for p in 0 ..< 64 * 16 {
            sum += Self.light(got[p * 4 + 1])
            low = min(low, Int(got[p * 4 + 1])); high = max(high, Int(got[p * 4 + 1]))
        }
        let tone = Self.code(sum / Double(64 * 16))
        // A lossy file is not exactly black and white any more; four codes is
        // far from the 60 that averaging its numbers is off by.
        #expect(abs(tone - 188) < 4, "a \(kind) loaded at a quarter reads \(tone)")
        // And every pixel is that tone: a white pair and a black pair under
        // each, to the code for a file that keeps its pixels.
        let slack = kind == "png" || kind == "tiff" ? 1 : 16
        #expect(low >= 188 - slack && high <= 188 + slack, "a \(kind) loaded at a quarter runs \(low) to \(high)")
    }

    // MARK: Sizes that do not fit a habit

    /// Which side goes first is the one that leaves the shorter rows in
    /// between: a tall strip made into a wide one is added up before it is
    /// stretched. Stretched first, a strip of a hundred thousand pixels would
    /// be ten thousand million in between.
    @Test func aTallStripMadeWideIsAddedUpBeforeItIsStretched() throws {
        var bytes = [UInt8](repeating: 255, count: 20_000 * 4)
        for y in 0 ..< 20_000 { let v = UInt8(y * 256 / 20_000); bytes[y * 4] = v; bytes[y * 4 + 1] = v; bytes[y * 4 + 2] = v }
        var light = 0.0
        for y in 0 ..< 20_000 { light += Self.light(bytes[y * 4]) }
        let want = Self.code(light / 20_000)
        let wide = try Self.bytes(of: Self.picture(bytes, 1, 20_000).resized(width: 20_000, height: 1))
        #expect(wide.count == 20_000 * 4)
        for x in stride(from: 0, to: 20_000, by: 997) {
            #expect(abs(Double(wide[x * 4]) - want) <= 1, "pixel \(x) of the wide strip reads \(wide[x * 4]) where the strip's light is \(want)")
        }
        // And the other way about.
        let tall = try Self.bytes(of: Self.picture(bytes, 20_000, 1).resized(width: 1, height: 20_000))
        for y in stride(from: 0, to: 20_000, by: 997) { #expect(abs(Double(tall[y * 4]) - want) <= 1) }
    }

    /// The side done first is the one that leaves the shorter rows in between.
    @Test func theSideThatLeavesShorterRowsGoesFirst() {
        func acrossFirst(_ w: Int, _ h: Int, _ nw: Int, _ nh: Int) -> Bool {
            Image.resamplesAcrossFirst(width: w, height: h, newWidth: nw, newHeight: nh)
        }
        #expect(!acrossFirst(1, 100_000, 100_000, 1), "a tall strip made wide is added up first")
        #expect(acrossFirst(100_000, 1, 1, 100_000), "a wide strip made tall is narrowed first")
        #expect(acrossFirst(8064, 6048, 2048, 1536))
        #expect(acrossFirst(1400, 300, 700, 600) && !acrossFirst(700, 600, 1100, 900))
    }

    /// A row longer than a band is read down its length, not a row at a time:
    /// a strip of hundreds of thousands of pixels is the same area mean as any
    /// picture, made narrower, made into a column, or made a little wider.
    @Test(arguments: [(200_000, 1, 1, 50), (300_000, 2, 150_000, 1), (140_000, 3, 7, 3), (150_000, 1, 150_100, 2)])
    func aRowLongerThanABandIsTheSamePicture(sizes: (Int, Int, Int, Int)) throws {
        let source = Self.noise(sizes.0, sizes.1, translucent: true, seed: 37)
        let copy = try Self.picture(source, sizes.0, sizes.1).resized(width: sizes.2, height: sizes.3)
        #expect(copy.width == sizes.2 && copy.height == sizes.3)
        let off = Self.distance(try Self.bytes(of: copy),
                                from: Self.reference(source, sizes.0, sizes.1, to: sizes.2, sizes.3))
        #expect(off < 0.016, "the worst pixel of \(sizes) is \(off) of light from where it belongs")
    }

    /// A strip of a million and one pixels made one pixel narrower keeps its
    /// last pixel: black with one white pixel at its end, the last pixel of the
    /// copy is white and the one before it black. Placed by single-precision
    /// arithmetic, the white leaked a twentieth of itself into the pixel before.
    @Test func aLongStripReducedByOnePixelKeepsItsEnd() throws {
        let width = 1_000_001
        var bytes = [UInt8](repeating: 0, count: width * 4)
        for x in 0 ..< width { bytes[x * 4 + 3] = 255 }
        for c in 0 ..< 3 { bytes[(width - 1) * 4 + c] = 255 }
        let got = try Self.bytes(of: Self.picture(bytes, width, 1).resized(width: width - 1, height: 1))
        #expect(got[(width - 2) * 4] == 255, "the last pixel reads \(got[(width - 2) * 4])")
        #expect(got[(width - 3) * 4] <= 1, "the pixel before it reads \(got[(width - 3) * 4])")
        #expect(got[(width / 2) * 4] == 0)
    }

    /// A row of two million white pixels added up is white, and opaque: the
    /// shares are a two-millionth each, and added in single precision they
    /// came to 0.98.
    @Test(arguments: [true, false])
    func aLongReductionKeepsWhiteWhole(tall: Bool) throws {
        let length = 2_000_000
        let bytes = [UInt8](repeating: 255, count: length * 4)
        let picture = try Self.picture(bytes, tall ? 1 : length, tall ? length : 1)
        #expect(try Self.bytes(of: picture.resized(width: 1, height: 1)) == [255, 255, 255, 255])
        #expect(try Self.bytes(of: picture.resized(width: tall ? 1 : 3, height: tall ? 3 : 1)).allSatisfy { $0 == 255 })
    }

    /// A width reduced sixty-four times or more is summed outright, and is
    /// the same area mean as any other.
    @Test(arguments: [(6400, 6, 50, 3), (6401, 4, 97, 4), (1000, 3, 7, 1)])
    func aWidthReducedManyTimesOverIsTheAreaMean(sizes: (Int, Int, Int, Int)) throws {
        let source = Self.noise(sizes.0, sizes.1, translucent: true, seed: 19)
        let small = try Self.picture(source, sizes.0, sizes.1).resized(width: sizes.2, height: sizes.3)
        let off = Self.distance(try Self.bytes(of: small),
                                from: Self.reference(source, sizes.0, sizes.1, to: sizes.2, sizes.3))
        #expect(off < 0.006, "the worst pixel of \(sizes) is \(off) of light from the area mean")
    }

    // MARK: A picture too large for a texture

    /// A picture wider than a texture is drawn through a copy that fits, and
    /// that copy is the area mean of its light too: a one-pixel checker 32,768
    /// wide is 188 in a texture 16,384 wide.
    @Test(.enabled(if: Snapshot.hasMetal))
    func theCopyAnOversizePictureIsDrawnThroughHoldsItsLight() throws {
        let device = try #require(MTLCreateSystemDefaultDevice())
        let width = Image.maxSide * 2
        let picture = try Self.picture(Self.bars(width, 2), width, 2)
        let texture = try #require(picture.texture(for: device))
        #expect(texture.width == Image.maxSide && texture.height == 1)
        let first = try ImageLevelTests.levels(of: texture, on: device)[0]
        for x in stride(from: 0, to: Image.maxSide, by: 997) {
            #expect(abs(Int(first[x * 4]) - 188) <= 1, "texel \(x) of the fitted copy reads \(first[x * 4])")
            if abs(Int(first[x * 4]) - 188) > 1 { return }
        }
    }
}
