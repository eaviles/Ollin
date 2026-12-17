import CoreGraphics
import Foundation
import ImageIO
@testable import Ollin
import Testing

/// Picture files written with exactly the numbers, the depth, the color space,
/// and the orientation a test names, for the suites that ask what a file
/// carries into a picture.
enum PictureFile {

    /// `count` pixels end to end, each what `pixel` makes of its number.
    static func pixels<Value>(_ count: Int, _ pixel: (Int) -> [Value]) -> [Value] {
        var all: [Value] = []
        for i in 0 ..< count { all += pixel(i) }
        return all
    }

    /// A picture over `bytes` laid out as `layout` says, rows from the top.
    static func image(_ bytes: [UInt8], width: Int, height: Int, bits: Int = 8, channels: Int = 4,
                      layout: CGBitmapInfo = CGBitmapInfo(rawValue: CGImageAlphaInfo.last.rawValue),
                      space: CGColorSpace = CGColorSpace(name: CGColorSpace.sRGB)!) throws -> CGImage {
        let provider = try #require(CGDataProvider(data: Data(bytes) as CFData))
        return try #require(CGImage(width: width, height: height, bitsPerComponent: bits, bitsPerPixel: bits * channels,
                                    bytesPerRow: bytes.count / height, space: space, bitmapInfo: layout, provider: provider,
                                    decode: nil, shouldInterpolate: false, intent: .defaultIntent))
    }

    /// The same of 16-bit values.
    static func image(words: [UInt16], width: Int, height: Int, channels: Int, alpha: CGImageAlphaInfo = .none,
                      space: CGColorSpace = CGColorSpace(name: CGColorSpace.sRGB)!) throws -> CGImage {
        let bytes = words.flatMap { [UInt8($0 >> 8), UInt8($0 & 255)] }
        return try image(bytes, width: width, height: height, bits: 16, channels: channels,
                         layout: CGBitmapInfo(rawValue: alpha.rawValue | CGBitmapInfo.byteOrder16Big.rawValue), space: space)
    }

    /// The same of floats, opaque, in a space with no ceiling.
    static func image(floats: [Float], width: Int, height: Int,
                      space: CFString = CGColorSpace.extendedLinearSRGB) throws -> CGImage {
        let bytes = floats.withUnsafeBytes { Array($0) }
        let layout = CGBitmapInfo.floatComponents.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
            | CGImageAlphaInfo.noneSkipLast.rawValue
        return try image(bytes, width: width, height: height, bits: 32, channels: 4,
                         layout: CGBitmapInfo(rawValue: layout), space: try #require(CGColorSpace(name: space)))
    }

    /// `image` written as a file of `type`, with the orientation and whatever
    /// else `properties` says.
    static func data(_ image: CGImage, as type: String, orientation: Int = 1,
                     properties: [CFString: Any] = [:]) throws -> Data {
        let data = NSMutableData()
        let destination = try #require(CGImageDestinationCreateWithData(data, type as CFString, 1, nil))
        var all = properties
        all[kCGImagePropertyOrientation] = orientation
        all[kCGImageDestinationLossyCompressionQuality] = all[kCGImageDestinationLossyCompressionQuality] ?? 1
        CGImageDestinationAddImage(destination, image, all as CFDictionary)
        try #require(CGImageDestinationFinalize(destination))
        return data as Data
    }

    /// Those of `types` this machine writes, with `properties`: an encoder is
    /// the system's, and a machine in a data center may lack one.
    static func writable(_ types: [String], properties: [CFString: Any] = [:]) -> [String] {
        types.filter { type in
            let bytes: [UInt8] = pixels(64 * 64) { _ in [90, 120, 30, 255] }
            guard let picture = try? image(bytes, width: 64, height: 64, layout: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue)) else { return false }
            let data = NSMutableData()
            guard let destination = CGImageDestinationCreateWithData(data, type as CFString, 1, nil) else { return false }
            CGImageDestinationAddImage(destination, picture, properties as CFDictionary)
            return CGImageDestinationFinalize(destination)
        }
    }

    /// The PQ code (SMPTE ST 2084) of a luminance in cd/m², 0...1.
    static func pq(_ nits: Double) -> Double {
        let m1 = 2610.0 / 16384, m2 = 2523.0 / 4096 * 128
        let c1 = 3424.0 / 4096, c2 = 2413.0 / 4096 * 32, c3 = 2392.0 / 4096 * 32
        let y = pow(nits / 10_000, m1)
        return pow((c1 + c2 * y) / (1 + c3 * y), m2)
    }
}
