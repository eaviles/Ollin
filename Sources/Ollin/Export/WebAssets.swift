import Foundation
import CoreGraphics
import ImageIO

/// A picture the page carries for `drawImage`: the bytes of the file the
/// sketch loaded when a browser decodes it to the pixels the Mac did, or a PNG
/// of those pixels for a picture painted in memory, edited, or read from a file
/// a browser would not. A page reads the numbers in a file and nothing else, so
/// that is a format browsers do not open, a photograph that says it is to be
/// turned, and one whose colors are not sRGB's: such a photograph, when its file
/// is a lossy one, crosses as a JPEG of its upright sRGB pixels.
struct WebPicture: Equatable {
    var data: Data
    /// The MIME type the page hands the browser's decoder.
    var mime: String
    var width: Int
    var height: Int
    /// How the page makes the picture's texture, the way the Mac made it.
    var upload: Upload

    enum Upload: Int, Equatable {
        /// A translucent picture: read as stored, then weighed in one pass.
        case weighed = 0
        /// A picture with no translucent pixel: its bytes are the texture's.
        case asStored = 1
        /// A map of numbers: multiplied by its coverage on upload, which
        /// gives the page the bitmap's bytes the Mac's texture holds.
        case multiplied = 2
    }

    /// Whether no pixel is translucent.
    var isOpaque: Bool { upload == .asStored }
}

/// A glyph atlas page the page carries for `textMode(.atlas)`: the rows down
/// to the last packed shelf as an 8-bit gray PNG, `size` texels wide. The page
/// puts them at the top of a `size` by `size` texture, since the glyph quads
/// address the whole page.
struct WebAtlas: Equatable {
    var png: Data
    var size: Int
    var rows: Int
}

/// Encodes the pictures and atlases a page carries.
enum WebAssetEncoder {

    /// The picture for `image`, or `nil` for one that has no pixels on the CPU
    /// (a live texture, a compute texture; a layer's image crosses another way).
    static func picture(of image: Image) -> WebPicture? {
        // A file crosses as it is, and whether it is opaque is asked without
        // keeping its pixels: a photograph forwarded as its own bytes holds no
        // buffer for having been exported.
        let upload: WebPicture.Upload = image.isOpaquePicture ? .asStored
            : image.holdsNumbers ? .multiplied : .weighed
        if image.drawsSourceFile, let url = image.sourceURL,
           let data = try? Data(contentsOf: url), let mime = browserFormat(of: data) {
            return WebPicture(data: data, mime: mime, width: image.width, height: image.height, upload: upload)
        }
        // The picture's own bytes, straight, so the PNG stores each color as
        // the picture holds it at every coverage.
        guard let bytes = image.straightPixels(),
              let cg = Image.makeCGImage(bytes, width: image.width, height: image.height) else { return nil }
        if image.drawsLossyFile, upload == .asStored, let jpeg = encoded(cg, as: "public.jpeg", quality: 0.95) {
            return WebPicture(data: jpeg, mime: "image/jpeg", width: image.width, height: image.height, upload: upload)
        }
        guard let png = png(of: cg) else { return nil }
        return WebPicture(data: png, mime: "image/png", width: image.width, height: image.height, upload: upload)
    }

    /// The atlas asset for `page`, `size` texels wide and `rows` tall.
    static func atlas(page: [UInt8], size: Int, rows: Int) -> WebAtlas? {
        guard rows > 0, page.count >= size * rows,
              let provider = CGDataProvider(data: Data(page[0 ..< size * rows]) as CFData),
              let cg = CGImage(width: size, height: rows, bitsPerComponent: 8, bitsPerPixel: 8,
                               bytesPerRow: size, space: CGColorSpaceCreateDeviceGray(),
                               bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.none.rawValue),
                               provider: provider, decode: nil, shouldInterpolate: false,
                               intent: .defaultIntent),
              let png = png(of: cg) else { return nil }
        return WebAtlas(png: png, size: size, rows: rows)
    }

    /// The MIME type of an image file a browser decodes, read from its first
    /// bytes, or `nil` for any other format.
    static func browserFormat(of data: Data) -> String? {
        guard data.count >= 12 else { return nil }
        let head = [UInt8](data.prefix(12))
        if head[0] == 0x89, head[1] == 0x50, head[2] == 0x4E, head[3] == 0x47 { return "image/png" }
        if head[0] == 0xFF, head[1] == 0xD8, head[2] == 0xFF { return "image/jpeg" }
        if head[0] == 0x47, head[1] == 0x49, head[2] == 0x46, head[3] == 0x38 { return "image/gif" }
        if head[0] == 0x52, head[1] == 0x49, head[2] == 0x46, head[3] == 0x46,
           head[8] == 0x57, head[9] == 0x45, head[10] == 0x42, head[11] == 0x50 { return "image/webp" }
        return nil
    }

    /// `image` as a PNG.
    static func png(of image: CGImage) -> Data? { encoded(image, as: "public.png") }

    /// `image` as a file of `type`, a lossy one at `quality`.
    private static func encoded(_ image: CGImage, as type: String, quality: Double = 1) -> Data? {
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, type as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return data as Data
    }
}
