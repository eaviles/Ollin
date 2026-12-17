import Accelerate
import CoreGraphics
import Foundation
import ImageIO

// A picture stood upright.
//
// A camera stores the rows of its sensor whichever way it was held, and writes
// beside them which way is up: a number from 1 to 8, the orientation of the Exif
// and TIFF specifications, which a viewer reads and turns the picture by. The
// decoder hands back the rows as they are stored and reports the number (for a
// HEIC, whose own container carries the turn, it reports that the same way). So
// the turn is made here, once, when a file is decoded: everything after it, the
// width and the height, the pixel subscript, the texture, and whatever is handed
// the `CGImage`, has the picture a viewer shows.
//
// The eight values are the eight ways to lay a grid down by quarter turns and a
// mirror, so every stored pixel is one displayed pixel and the turn moves whole
// pixels: no value is blended with another, and the depth, the color space, and
// the coverage are the file's.
extension Image {

    /// The orientation picture `index` of `source` states, 1...8, with 1 (the
    /// rows as they are stored) when it states none or a number that is not one.
    static func orientation(of source: CGImageSource, at index: Int = 0) -> Int {
        guard let properties = CGImageSourceCopyPropertiesAtIndex(source, index, nil) as? [CFString: Any],
              let stated = (properties[kCGImagePropertyOrientation] as? NSNumber)?.intValue,
              (1 ... 8).contains(stated) else { return 1 }
        return stated
    }

    /// `picture` turned the way `orientation` says it is to be seen, or `nil`
    /// when its pixels could not be read. Orientation 1 is the picture itself.
    static func upright(_ picture: CGImage, orientation: Int) -> CGImage? {
        guard (2 ... 8).contains(orientation) else { return picture }
        // A pixel of whole bytes is moved as it is. One that is a part of a
        // byte (a two-tone scan) has its picture drawn out to whole ones first.
        guard picture.bitsPerPixel >= 8, picture.bitsPerPixel % 8 == 0 else {
            return wholeByteCopy(of: picture).flatMap { upright($0, orientation: orientation) }
        }
        let pixel = picture.bitsPerPixel / 8
        let width = picture.width, height = picture.height, rowBytes = picture.bytesPerRow
        guard let stored = picture.dataProvider?.data, let from = CFDataGetBytePtr(stored),
              let count = byteCount(width: width, height: height),
              CFDataGetLength(stored) >= rowBytes * (height - 1) + width * pixel else { return nil }
        let turn = Turn(orientation: orientation, width: width, height: height)
        var out = Data(count: count / 4 * pixel)
        let turned = out.withUnsafeMutableBytes { target -> Bool in
            guard let to = target.baseAddress else { return false }
            // Four bytes a pixel is every photograph an 8-bit or a 10-bit file
            // holds, and Accelerate turns those as fast in a debug build.
            if pixel == 4 {
                return turn.moveWords(from: from, rowBytes: rowBytes, to: to)
            }
            turn.movePixels(of: pixel, from: from, rowBytes: rowBytes, to: to)
            return true
        }
        guard turned, let provider = CGDataProvider(data: out as CFData),
              let space = picture.colorSpace else { return nil }
        // The headroom is part of what an HDR picture says about itself, and a
        // new picture in its space would otherwise get the space's own.
        let made = CGImage(width: turn.newWidth, height: turn.newHeight,
                           bitsPerComponent: picture.bitsPerComponent, bitsPerPixel: picture.bitsPerPixel,
                           bytesPerRow: turn.newWidth * pixel, space: space, bitmapInfo: picture.bitmapInfo,
                           provider: provider, decode: picture.decode,
                           shouldInterpolate: picture.shouldInterpolate, intent: picture.renderingIntent)
        guard let made, picture.contentHeadroom > 1, made.contentHeadroom != picture.contentHeadroom else { return made }
        return CGImageCreateCopyWithContentHeadroom(picture.contentHeadroom, made) ?? made
    }

    /// `picture` at four whole bytes a pixel, in sRGB.
    private static func wholeByteCopy(of picture: CGImage) -> CGImage? {
        guard byteCount(width: picture.width, height: picture.height) != nil,
              let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: picture.width, height: picture.height, bitsPerComponent: 8,
                                      bytesPerRow: picture.width * 4, space: space,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        context.draw(picture, in: CGRect(x: 0, y: 0, width: picture.width, height: picture.height))
        return context.makeImage()
    }

    /// Where each displayed pixel is stored, for one orientation of a `width` by
    /// `height` grid.
    ///
    /// The specifications name the side the first stored row and the first
    /// stored column are seen on: orientation 6, the common one of a phone held
    /// upright, has the first row on the right and the first column at the top.
    /// So a displayed column counts stored rows from the last, and a displayed
    /// row is a stored column.
    struct Turn {
        let orientation: Int
        let width: Int, height: Int

        /// Whether rows become columns.
        var swapsSides: Bool { orientation >= 5 }
        var newWidth: Int { swapsSides ? height : width }
        var newHeight: Int { swapsSides ? width : height }

        /// The stored row and column of the pixel displayed at `row`, `column`.
        func stored(row: Int, column: Int) -> (row: Int, column: Int) {
            switch orientation {
            case 2: (row, width - 1 - column)
            case 3: (height - 1 - row, width - 1 - column)
            case 4: (height - 1 - row, column)
            case 5: (column, row)
            case 6: (height - 1 - column, row)
            case 7: (height - 1 - column, width - 1 - row)
            case 8: (column, width - 1 - row)
            default: (row, column)
            }
        }

        /// Move every pixel of `size` bytes. A step along a displayed row or
        /// down a displayed column is the same step through the stored bytes
        /// everywhere, so the three corners say the whole mapping.
        func movePixels(of size: Int, from: UnsafePointer<UInt8>, rowBytes: Int, to: UnsafeMutableRawPointer) {
            func offset(_ row: Int, _ column: Int) -> Int {
                let at = stored(row: row, column: column)
                return at.row * rowBytes + at.column * size
            }
            let origin = offset(0, 0)
            let across = newWidth > 1 ? offset(0, 1) - origin : 0
            let down = newHeight > 1 ? offset(1, 0) - origin : 0
            var target = to
            for row in 0 ..< newHeight {
                var source = from + (origin + row * down)
                for column in 0 ..< newWidth {
                    memcpy(target, source, size)
                    target += size
                    if column + 1 < newWidth { source += across }
                }
            }
        }

        /// `movePixels(of: 4)` through Accelerate: a reflection, a quarter or a
        /// half turn, or a quarter turn and then a reflection.
        func moveWords(from: UnsafePointer<UInt8>, rowBytes: Int, to: UnsafeMutableRawPointer) -> Bool {
            let flags = vImage_Flags(kvImageNoFlags)
            var clear: [UInt8] = [0, 0, 0, 0]
            var source = vImage_Buffer(data: UnsafeMutableRawPointer(mutating: from), height: vImagePixelCount(height),
                                       width: vImagePixelCount(width), rowBytes: rowBytes)
            var target = vImage_Buffer(data: to, height: vImagePixelCount(newHeight),
                                       width: vImagePixelCount(newWidth), rowBytes: newWidth * 4)
            func turned(_ quarter: Int, into buffer: inout vImage_Buffer) -> Bool {
                vImageRotate90_ARGB8888(&source, &buffer, UInt8(quarter), &clear, flags) == kvImageNoError
            }
            switch orientation {
            case 2: return vImageHorizontalReflect_ARGB8888(&source, &target, flags) == kvImageNoError
            case 3: return turned(kRotate180DegreesClockwise, into: &target)
            case 4: return vImageVerticalReflect_ARGB8888(&source, &target, flags) == kvImageNoError
            case 6: return turned(kRotate90DegreesClockwise, into: &target)
            case 8: return turned(kRotate270DegreesClockwise, into: &target)
            default:
                let between = UnsafeMutableRawPointer.allocate(byteCount: newWidth * newHeight * 4, alignment: 16)
                defer { between.deallocate() }
                var quarter = vImage_Buffer(data: between, height: target.height, width: target.width, rowBytes: target.rowBytes)
                guard turned(kRotate90DegreesClockwise, into: &quarter) else { return false }
                return orientation == 5
                    ? vImageHorizontalReflect_ARGB8888(&quarter, &target, flags) == kvImageNoError
                    : vImageVerticalReflect_ARGB8888(&quarter, &target, flags) == kvImageNoError
            }
        }
    }
}
