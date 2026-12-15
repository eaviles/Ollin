import Accelerate
import CoreGraphics
import Foundation

// How a picture's bytes are held, and what a color texture is given.
//
// On the CPU a picture is straight color: four bytes a pixel, red, green, and
// blue as the sRGB curve encodes them, then coverage, none multiplied into
// another. That is what a file stores, what the pixel subscript reads and
// writes, and it loses nothing at low coverage.
//
// A color texture holds something else, because the renderer blends light: each
// channel is the light the color stands for, times the coverage, encoded with
// the sRGB curve again so that eight bits are spent where the eye can tell
// levels apart. The sampler decodes it on read and hands the fragment light
// times coverage, which is what the blend wants and what a filter may average.
// Multiplying the encoded value by the coverage instead, which is what an
// 8-bit premultiplied bitmap holds, gives the sampler a smaller number to
// decode and the picture too little light wherever it is partly clear: white at
// half coverage comes back as 0.21 of white where it is 0.5.
//
// Three layouts follow, each four bytes a pixel with coverage fourth:
// straight (the value), premultiplied (the value times the coverage, what a
// bitmap context draws), and weighted (the light times the coverage, encoded,
// what a color texture stores). Every pass below leaves the fourth byte where
// it is and treats the first three alike, so each also serves a blue-first
// layout.
//
// The premultiplied layout is kept for one reader: a picture used as a map of
// numbers. A map's number at a pixel is the value written there times its
// coverage, which is what a data texture holds and what the whole-image
// transforms read, so a clear pixel of a map is zero. A map a tracker
// publishes is that layout through and through, the value in all four
// channels, and is never weighed: its color texture holds the same bytes as
// its data texture (`Image.holdsNumbers`).
extension Image {

    /// The byte a color texture stores for the encoded channel value `value` at
    /// coverage `coverage`, both 0...255: the light the value stands for, times
    /// the coverage, encoded again. Indexed `coverage << 8 | value`. Full
    /// coverage is the value itself and no coverage is zero, both exactly.
    static let weightedByte: [UInt8] = {
        var table = [UInt8](repeating: 0, count: 65_536)
        for value in 0 ..< 256 {
            let light = Color.srgbToLinear(Double(value) / 255)
            for coverage in 1 ..< 255 {
                let stored = Color.linearToSrgb(light * Double(coverage) / 255) * 255
                table[coverage << 8 | value] = UInt8(max(0, min(255, stored.rounded())))
            }
            table[255 << 8 | value] = UInt8(value)
        }
        return table
    }()

    /// The byte a color texture stores for a premultiplied channel byte
    /// `value` at coverage `coverage`: the coverage divided back out, as
    /// `straighten` does it, then `weightedByte`. Indexed `coverage << 8 |
    /// value`, so a bitmap's bytes become a texture's in one pass.
    static let weightedByteOfPremultiplied: [UInt8] = {
        var table = [UInt8](repeating: 0, count: 65_536)
        for coverage in 1 ..< 255 {
            for value in 0 ..< 256 {
                let straight = min(255, (value * 255 + coverage / 2) / coverage)
                table[coverage << 8 | value] = weightedByte[coverage << 8 | straight]
            }
        }
        for value in 0 ..< 256 { table[255 << 8 | value] = UInt8(value) }
        return table
    }()

    /// Whether every pixel of RGBA8 `bytes` has full coverage.
    ///
    /// The pixels are read as words and folded together a block at a time,
    /// with the block's fourth byte looked at once, so the loop inside has no
    /// way out and the compiler runs it wide: this is asked of every picture
    /// made from bytes, on each frame it is made, and a test a pixel takes half
    /// a millisecond at canvas size where this takes a twentieth of one.
    static func isOpaque(_ bytes: UnsafeRawBufferPointer) -> Bool {
        guard let base = bytes.baseAddress, bytes.count >= 4 else { return true }
        // Words need their alignment; bytes that start anywhere else (none
        // here do) are walked a pixel at a time.
        guard Int(bitPattern: base) % MemoryLayout<UInt32>.alignment == 0 else {
            var i = 3
            while i < bytes.count {
                if bytes[i] != 255 { return false }
                i += 4
            }
            return true
        }
        let whole = UnsafeRawBufferPointer(rebasing: bytes[0 ..< bytes.count - bytes.count % 4])
        return whole.withMemoryRebound(to: UInt32.self) { words in
            var start = 0
            while start < words.count {
                let end = min(start + 4096, words.count)
                var folded: UInt32 = 0xFFFF_FFFF
                for i in start ..< end { folded &= words[i] }
                // The fourth byte in memory is the word's top byte on a little-endian machine.
                if UInt32(littleEndian: folded) & 0xFF00_0000 != 0xFF00_0000 { return false }
                start = end
            }
            return true
        }
    }

    /// Straight pixels to weighted ones, in place: each translucent pixel's
    /// channels read through `weightedByte`, an opaque pixel left as it is,
    /// and a pixel with no coverage zero.
    static func weigh(_ pixels: UnsafeMutableBufferPointer<UInt8>) {
        weightedByte.withUnsafeBufferPointer { table in
            var i = 0
            let count = pixels.count - pixels.count % 4
            while i < count {
                let coverage = Int(pixels[i + 3])
                if coverage == 0 {
                    pixels[i] = 0; pixels[i + 1] = 0; pixels[i + 2] = 0
                } else if coverage != 255 {
                    let row = coverage << 8
                    pixels[i] = table[row | Int(pixels[i])]
                    pixels[i + 1] = table[row | Int(pixels[i + 1])]
                    pixels[i + 2] = table[row | Int(pixels[i + 2])]
                }
                i += 4
            }
        }
    }

    /// Premultiplied pixels to weighted ones, in place: what `straighten` and
    /// then `weigh` give, in one pass through `weightedByteOfPremultiplied`.
    /// The route for a picture that only exists premultiplied (bytes a bitmap
    /// context made, a copy fitted to a texture, a source the straight read
    /// refuses); as exact as eight premultiplied bits allow.
    static func weighPremultiplied(_ pixels: UnsafeMutableBufferPointer<UInt8>) {
        weightedByteOfPremultiplied.withUnsafeBufferPointer { table in
            var i = 0
            let count = pixels.count - pixels.count % 4
            while i < count {
                let coverage = Int(pixels[i + 3])
                if coverage == 0 {
                    pixels[i] = 0; pixels[i + 1] = 0; pixels[i + 2] = 0
                } else if coverage != 255 {
                    let row = coverage << 8
                    pixels[i] = table[row | Int(pixels[i])]
                    pixels[i + 1] = table[row | Int(pixels[i + 1])]
                    pixels[i + 2] = table[row | Int(pixels[i + 2])]
                }
                i += 4
            }
        }
    }

    /// Premultiplied pixels to straight ones, in place. An opaque pixel is
    /// already straight; a translucent one has its coverage divided back out,
    /// which eight premultiplied bits make coarse at low coverage; a pixel
    /// with no coverage has no color.
    static func straighten(_ pixels: UnsafeMutableBufferPointer<UInt8>) {
        var i = 0
        let count = pixels.count - pixels.count % 4
        while i < count {
            let coverage = Int(pixels[i + 3])
            if coverage == 0 {
                pixels[i] = 0; pixels[i + 1] = 0; pixels[i + 2] = 0
            } else if coverage != 255 {
                pixels[i] = UInt8(min(255, (Int(pixels[i]) * 255 + coverage / 2) / coverage))
                pixels[i + 1] = UInt8(min(255, (Int(pixels[i + 1]) * 255 + coverage / 2) / coverage))
                pixels[i + 2] = UInt8(min(255, (Int(pixels[i + 2]) * 255 + coverage / 2) / coverage))
            }
            i += 4
        }
    }

    /// Straight pixels to premultiplied ones, in place: each channel's encoded
    /// value times the coverage, the layout an 8-bit bitmap context holds.
    static func premultiply(_ pixels: UnsafeMutableBufferPointer<UInt8>) {
        var i = 0
        let count = pixels.count - pixels.count % 4
        while i < count {
            let coverage = Int(pixels[i + 3])
            if coverage != 255 {
                pixels[i] = UInt8((Int(pixels[i]) * coverage + 127) / 255)
                pixels[i + 1] = UInt8((Int(pixels[i + 1]) * coverage + 127) / 255)
                pixels[i + 2] = UInt8((Int(pixels[i + 2]) * coverage + 127) / 255)
            }
            i += 4
        }
    }

    /// Straight RGBA8 `bytes` as a color texture's.
    static func weightedBytes(ofStraight bytes: [UInt8]) -> [UInt8] {
        var out = bytes
        out.withUnsafeMutableBufferPointer { weigh($0) }
        return out
    }

    /// Premultiplied RGBA8 `bytes` as a color texture's.
    static func weightedBytes(ofPremultiplied bytes: [UInt8]) -> [UInt8] {
        var out = bytes
        out.withUnsafeMutableBufferPointer { weighPremultiplied($0) }
        return out
    }

    /// Premultiplied RGBA8 `bytes` as straight ones.
    static func straightBytes(ofPremultiplied bytes: [UInt8]) -> [UInt8] {
        var out = bytes
        out.withUnsafeMutableBufferPointer { straighten($0) }
        return out
    }

    /// Straight RGBA8 `bytes` as premultiplied ones: what the transforms that
    /// read a picture the way a bitmap context holds it are handed.
    static func premultipliedBytes(ofStraight bytes: [UInt8]) -> [UInt8] {
        var out = bytes
        out.withUnsafeMutableBufferPointer { premultiply($0) }
        return out
    }

    /// Whether `source` has a coverage channel at all. One that has none is
    /// opaque, and nothing here touches its bytes.
    static func carriesCoverage(_ source: CGImage) -> Bool {
        switch source.alphaInfo {
        case .none, .noneSkipFirst, .noneSkipLast: false
        default: true
        }
    }

    /// Whether no pixel of `source` is translucent. A source with no coverage
    /// channel is opaque without a look; one that has the channel is drawn
    /// into a bitmap that is scanned and let go.
    static func coverageIsFull(of source: CGImage) -> Bool {
        guard carriesCoverage(source) else { return true }
        let width = source.width, height = source.height
        guard byteCount(width: width, height: height) != nil,
              let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                      bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
              let bytes = context.data else { return false }
        context.draw(source, in: CGRect(x: 0, y: 0, width: width, height: height))
        return isOpaque(UnsafeRawBufferPointer(start: bytes, count: width * height * 4))
    }

    /// The pixels of `source` as straight RGBA8 in `space` (sRGB when `nil`),
    /// rows from the top, or `nil` when the conversion refuses the source (a
    /// picture in a space it cannot convert from, which a draw into a bitmap
    /// context still reads).
    ///
    /// The conversion goes from the picture's own layout to straight bytes
    /// without passing through a premultiplied bitmap, so a file that stores
    /// straight color arrives with the values it was written with at every
    /// coverage, where a draw into an 8-bit premultiplied context has one
    /// level in 255 left at the lowest. A source that is premultiplied itself
    /// has its coverage divided back out, as exactly as it allows, and one in
    /// another color space is converted to `space`, so its values are the
    /// file's only when the file is in `space` already.
    static func straightBytes(of source: CGImage, in space: CGColorSpace? = nil) -> [UInt8]? {
        guard let space = space ?? CGColorSpace(name: CGColorSpace.sRGB),
              let count = byteCount(width: source.width, height: source.height) else { return nil }
        var format = vImage_CGImageFormat(
            bitsPerComponent: 8, bitsPerPixel: 32, colorSpace: Unmanaged.passUnretained(space),
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.last.rawValue),
            version: 0, decode: nil, renderingIntent: .defaultIntent)
        var buffer = vImage_Buffer()
        guard vImageBuffer_InitWithCGImage(&buffer, &format, nil, source,
                                           vImage_Flags(kvImageNoFlags)) == kvImageNoError,
              let data = buffer.data else { return nil }
        defer { free(data) }
        guard Int(buffer.width) == source.width, Int(buffer.height) == source.height else { return nil }
        let rowBytes = source.width * 4
        var out = [UInt8](repeating: 0, count: count)
        out.withUnsafeMutableBytes { target in
            guard let base = target.baseAddress else { return }
            for row in 0 ..< source.height {
                memcpy(base + row * rowBytes, data + row * buffer.rowBytes, rowBytes)
            }
        }
        return out
    }
}
