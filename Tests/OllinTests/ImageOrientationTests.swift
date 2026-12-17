import CoreGraphics
import Foundation
import ImageIO
@testable import Ollin
import Testing

/// A file that says which way up it is loads that way up.
///
/// The reference is the specification's own words. Exif names, for each of its
/// eight orientations, the side of the seen picture the first stored row lies
/// on and the side the first stored column lies on, and `sides` is that table.
/// A file is made from a picture whose every block is its own color by storing
/// each pixel where the table says it is, so what loads is held to the picture
/// the file was made from and never to the code that turns it. The system's own
/// thumbnail reader, which applies the orientation, is asked the same question.
@Suite
struct ImageOrientationTests {

    private enum Side { case top, bottom, left, right }

    /// Where the first stored row and the first stored column are seen.
    private static let sides: [Int: (row: Side, column: Side)] = [
        1: (.top, .left), 2: (.top, .right), 3: (.bottom, .right), 4: (.bottom, .left),
        5: (.left, .top), 6: (.right, .top), 7: (.right, .bottom), 8: (.left, .bottom),
    ]

    /// The seen place of stored `row`, `column` in a picture seen `width` by
    /// `height`.
    private static func seen(row: Int, column: Int, orientation: Int, width: Int, height: Int) -> (x: Int, y: Int) {
        let (rows, columns) = sides[orientation]!
        var x = 0, y = 0
        switch rows {
        case .top: y = row
        case .bottom: y = height - 1 - row
        case .left: x = row
        case .right: x = width - 1 - row
        }
        switch columns {
        case .top: y = column
        case .bottom: y = height - 1 - column
        case .left: x = column
        case .right: x = width - 1 - column
        }
        return (x, y)
    }

    /// A value for each seen pixel: blocks of `block` pixels, no two alike.
    private static func level(x: Int, y: Int, block: Int) -> Int { 20 + (x / block) * 30 + (y / block) * 90 }

    private static let block = 16
    private static let width = 5 * block, height = 2 * block

    /// The stored grid of `channels` values a pixel, `level` scaled by `unit`.
    private static func stored<Value: BinaryInteger>(orientation: Int, channels: Int, unit: Int,
                                                     opaque: Value?) -> (values: [Value], width: Int, height: Int) {
        let swaps = orientation >= 5
        let w = swaps ? height : width, h = swaps ? width : height
        var values: [Value] = []
        for row in 0 ..< h {
            for column in 0 ..< w {
                let at = seen(row: row, column: column, orientation: orientation, width: width, height: height)
                let v = level(x: at.x, y: at.y, block: block)
                for channel in 0 ..< channels {
                    if channel == 3, let opaque { values.append(opaque) } else { values.append(Value((v + channel * 7) * unit)) }
                }
            }
        }
        return (values, w, h)
    }

    /// How far the middle of each block of `picture` is from the seen picture,
    /// in 8-bit codes.
    private static func distance(of picture: Image) -> Double {
        var worst = 0.0
        for by in 0 ..< height / block {
            for bx in 0 ..< width / block {
                let x = bx * block + block / 2, y = by * block + block / 2
                let want = level(x: x, y: y, block: block), got = picture[x, y]
                for (channel, value) in [got.red, got.green, got.blue].enumerated() {
                    worst = max(worst, abs(value * 255 - Double(want + channel * 7)))
                }
            }
        }
        return worst
    }

    // MARK: Files

    @Test(arguments: PictureFile.writable(["public.jpeg", "public.heic", "public.tiff", "public.png"]), 1 ... 8)
    func aFileStandsTheWayItSaysItIsSeen(type: String, orientation: Int) throws {
        let grid: (values: [UInt8], width: Int, height: Int) = Self.stored(orientation: orientation, channels: 4, unit: 1, opaque: 255)
        let data = try PictureFile.data(
            PictureFile.image(grid.values, width: grid.width, height: grid.height,
                              layout: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue)),
            as: type, orientation: orientation)
        let picture = try Image(data: data)
        #expect(picture.width == Self.width && picture.height == Self.height)
        #expect(picture.cgImage.width == Self.width && picture.cgImage.height == Self.height)
        // A lossy file is good to a few codes in the middle of a flat block.
        let allowed = type == "public.jpeg" || type == "public.heic" ? 6.0 : 0.01
        #expect(Self.distance(of: picture) <= allowed, "orientation \(orientation) of \(type)")

        // The system's own reader, which turns by the same tag.
        let source = try #require(CGImageSourceCreateWithData(data as CFData, nil))
        let system = try #require(CGImageSourceCreateThumbnailAtIndex(source, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: Self.width,
        ] as CFDictionary))
        #expect(system.width == picture.width && system.height == picture.height)
        #expect(Self.distance(of: Image(cgImage: system)) <= allowed + 2)
    }

    @Test(arguments: [2, 5, 6, 8])
    func aSmallerLoadStandsUprightToo(orientation: Int) throws {
        let grid: (values: [UInt8], width: Int, height: Int) = Self.stored(orientation: orientation, channels: 4, unit: 1, opaque: 255)
        let data = try PictureFile.data(
            PictureFile.image(grid.values, width: grid.width, height: grid.height,
                              layout: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue)),
            as: "public.png", orientation: orientation)
        let half = try Image(data: data, maxSide: Self.width / 2)
        #expect(half.width == Self.width / 2 && half.height == Self.height / 2)
        for by in 0 ..< 2 {
            for bx in 0 ..< 5 {
                let want = Self.level(x: bx * Self.block, y: by * Self.block, block: Self.block)
                let got = half[bx * Self.block / 2 + 3, by * Self.block / 2 + 3].red * 255
                #expect(abs(got - Double(want)) < 0.01)
            }
        }
    }

    // MARK: Pixels of every size

    /// One byte, two, three, four, six, and eight a pixel: the turn moves whole
    /// pixels, so each comes out with the values it went in with, in its own
    /// depth and space.
    @Test(arguments: [(8, 1), (16, 1), (8, 3), (8, 4), (16, 3), (16, 4)], 2 ... 8)
    func aTurnMovesPixelsAndChangesNone(kind: (bits: Int, channels: Int), orientation: Int) throws {
        let space = CGColorSpace(name: kind.channels == 1 ? CGColorSpace.linearGray : CGColorSpace.displayP3)!
        let alpha: CGImageAlphaInfo = kind.channels == 4 ? .last : .none
        let turned: CGImage
        let wanted: [Int]
        let pixel = kind.bits / 8 * kind.channels
        func seenValues(unit: Int, opaque: Int) -> [Int] {
            (0 ..< Self.height).flatMap { y in (0 ..< Self.width).flatMap { x in (0 ..< kind.channels).map { channel in
                channel == 3 ? opaque : (Self.level(x: x, y: y, block: Self.block) + channel * 7) * unit
            } } }
        }
        if kind.bits == 8 {
            let grid: (values: [UInt8], width: Int, height: Int) = Self.stored(
                orientation: orientation, channels: kind.channels, unit: 1, opaque: 90)
            let stored = try PictureFile.image(grid.values, width: grid.width, height: grid.height, channels: kind.channels,
                                               layout: CGBitmapInfo(rawValue: alpha.rawValue), space: space)
            turned = try #require(Image.upright(stored, orientation: orientation))
            wanted = seenValues(unit: 1, opaque: 90)
        } else {
            let grid: (values: [UInt16], width: Int, height: Int) = Self.stored(
                orientation: orientation, channels: kind.channels, unit: 201, opaque: 30_001)
            let stored = try PictureFile.image(words: grid.values, width: grid.width, height: grid.height,
                                               channels: kind.channels, alpha: alpha, space: space)
            turned = try #require(Image.upright(stored, orientation: orientation))
            wanted = seenValues(unit: 201, opaque: 30_001)
        }
        #expect(turned.width == Self.width && turned.height == Self.height)
        #expect(turned.bitsPerComponent == kind.bits && turned.bitsPerPixel == pixel * 8)
        #expect(turned.colorSpace?.name == space.name && turned.alphaInfo == alpha)
        let data = try #require(turned.dataProvider?.data as Data?)
        var got: [Int] = []
        for y in 0 ..< turned.height {
            for i in 0 ..< turned.width * kind.channels {
                let at = y * turned.bytesPerRow + i * kind.bits / 8
                got.append(kind.bits == 8 ? Int(data[at]) : Int(data[at]) << 8 | Int(data[at + 1]))
            }
        }
        #expect(got == wanted)
    }

    /// Sixteen bytes a pixel, a float picture's, with room left at the end of
    /// every row as a decoder may leave.
    @Test(arguments: 2 ... 8)
    func aFloatPictureIsTurned(orientation: Int) throws {
        let grid: (values: [UInt16], width: Int, height: Int) = Self.stored(orientation: orientation, channels: 4, unit: 1, opaque: 255)
        let rowFloats = grid.width * 4 + 12
        var floats = [Float](repeating: -9, count: rowFloats * grid.height)
        for row in 0 ..< grid.height { for i in 0 ..< grid.width * 4 {
            floats[row * rowFloats + i] = Float(grid.values[row * grid.width * 4 + i]) / 255
        } }
        let layout = CGBitmapInfo.floatComponents.rawValue | CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.last.rawValue
        let stored = try PictureFile.image(floats.withUnsafeBytes { Array($0) }, width: grid.width, height: grid.height, bits: 32,
                                           layout: CGBitmapInfo(rawValue: layout), space: CGColorSpace(name: CGColorSpace.extendedSRGB)!)
        let turned = try #require(Image.upright(stored, orientation: orientation))
        #expect(turned.width == Self.width && turned.height == Self.height && turned.bitsPerPixel == 128)
        let data = try #require(turned.dataProvider?.data as Data?)
        data.withUnsafeBytes { raw in
            let got = raw.bindMemory(to: Float.self)
            for y in 0 ..< Self.height { for x in 0 ..< Self.width {
                let want = Float(Self.level(x: x, y: y, block: Self.block)) / 255
                #expect(got[(y * Self.width + x) * 4] == want)
            } }
        }
    }

    /// A scan of one bit a pixel has no whole byte to move, and stands upright
    /// all the same.
    @Test func aPictureOfOneBitAPixelIsTurned() throws {
        // Sixteen by eight, stored on its side: the first stored row dark.
        var bytes = [UInt8](repeating: 0xFF, count: 2 * 8)
        bytes[0] = 0; bytes[1] = 0
        let stored = try PictureFile.image(bytes, width: 16, height: 8, bits: 1, channels: 1,
                                           layout: CGBitmapInfo(rawValue: 0), space: CGColorSpaceCreateDeviceGray())
        let turned = Image(cgImage: try #require(Image.upright(stored, orientation: 6)))
        #expect(turned.width == 8 && turned.height == 16)
        // Orientation 6: the first stored row is seen on the right.
        for y in 0 ..< 16 { for x in 0 ..< 8 { #expect(turned[x, y].red == (x == 7 ? 0 : 1)) } }
    }

    /// What an HDR picture says of its own brightness rides through the turn.
    @Test func aTurnKeepsAnHDRPicturesHeadroom() throws {
        let code = UInt16((PictureFile.pq(700) * 65_535).rounded())
        let plain = try PictureFile.image(words: [UInt16](repeating: code, count: 4 * 2 * 3), width: 4, height: 2, channels: 3,
                                          space: CGColorSpace(name: CGColorSpace.itur_2100_PQ)!)
        let stored = try #require(CGImageCreateCopyWithContentHeadroom(3.5, plain))
        let turned = try #require(Image.upright(stored, orientation: 6))
        #expect(turned.width == 2 && turned.height == 4)
        #expect(abs(turned.contentHeadroom - 3.5) < 0.01)
    }

    /// Numbers that are not an orientation leave the picture as it is stored.
    @Test func aNumberThatIsNoOrientationTurnsNothing() throws {
        let stored = try PictureFile.image([UInt8](repeating: 9, count: 4 * 2 * 4), width: 4, height: 2)
        for number in [-1, 0, 1, 9, 400] { #expect(Image.upright(stored, orientation: number) === stored) }
    }
}
