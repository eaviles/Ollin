import Accelerate
import CoreGraphics
import Foundation
import Metal

// A picture read as a map of numbers.
//
// A normal map is directions, a roughness map amounts, a height map heights: the
// file is a table of numbers that borrows a picture's format. What such a map
// means is the numbers it stores, so none of what is right for a picture is
// right for it. Its color profile says how to show the numbers as color and is
// not applied. Its gray is the value written, whichever curve the file names.
// Its fourth channel is a channel, and never multiplied into the others. Its
// sixteen bits are kept, since a height map in eight is a flight of stairs.
//
// The numbers come from one place, `Image.mapNumbers()`, for the texture a
// surface is shaded through and for the calls that read a map on the CPU, so
// the two never disagree about a file.
//
// A map read for its brightness (how far into the past a slit scan looks, how
// much a seam costs, how far away a scene lies) is the exception on coverage:
// there a clear pixel is nothing and a half-clear one half, so `level(at:)`
// multiplies by it, and a texture read that way holds the product. It has to be
// in the texture and not in the shader: between a clear white texel and an
// opaque black one, both of them zero, a read that filters the channels apart
// and multiplies after finds a quarter.
struct MapNumbers {

    /// Four channels a pixel, straight, rows from the top: as deep as the file.
    enum Values {
        case bytes([UInt8])
        case words([UInt16])
        case halves([Float16])
    }

    let width: Int
    let height: Int
    let values: Values
    /// Whether each pixel is its number in all four channels, the way a
    /// tracker publishes a map (`Image.holdsNumbers`): the number has its
    /// coverage in it already.
    let carriesCoverage: Bool

    /// Channel `channel` of pixel `pixel`, counted along the rows, as a number
    /// in 0...1 (a float file's are whatever it holds). Zero off the end.
    func channel(_ channel: Int, at pixel: Int) -> Double {
        let i = pixel * 4 + channel
        switch values {
        case .bytes(let all): return i < all.count ? Double(all[i]) / 255 : 0
        case .words(let all): return i < all.count ? Double(all[i]) / 65_535 : 0
        case .halves(let all): return i < all.count ? Double(all[i]) : 0
        }
    }

    /// The brightness of pixel `pixel` times its coverage: the number of a map
    /// that is read as a level.
    func level(at pixel: Int) -> Double {
        let i = pixel * 4
        func weighed(_ r: Double, _ g: Double, _ b: Double, _ a: Double) -> Double {
            (0.2126 * r + 0.7152 * g + 0.0722 * b) * (carriesCoverage ? 1 : a)
        }
        switch values {
        case .bytes(let all):
            guard i + 3 < all.count else { return 0 }
            return weighed(Double(all[i]), Double(all[i + 1]), Double(all[i + 2]), Double(all[i + 3]) / 255) / 255
        case .words(let all):
            guard i + 3 < all.count else { return 0 }
            return weighed(Double(all[i]), Double(all[i + 1]), Double(all[i + 2]), Double(all[i + 3]) / 65_535) / 65_535
        case .halves(let all):
            guard i + 3 < all.count else { return 0 }
            return weighed(Double(all[i]), Double(all[i + 1]), Double(all[i + 2]), Double(all[i + 3]))
        }
    }

    /// The map with each number multiplied by its coverage, for a texture read
    /// as a level, or `nil` when that changes nothing: an opaque map, or one
    /// whose numbers have their coverage in them.
    func covered() -> MapNumbers? {
        guard !carriesCoverage else { return nil }
        let product: Values
        switch values {
        case .bytes(let all):
            // The product of two bytes is sixteen bits, and is kept: rounded to
            // eight it can land on the other side of a step from the level the
            // CPU reads.
            guard !all.withUnsafeBytes(Image.isOpaque) else { return nil }
            var wide = [UInt16](repeating: 0, count: all.count)
            for i in stride(from: 0, to: all.count, by: 4) {
                let coverage = UInt32(all[i + 3])
                for c in i ..< i + 3 { wide[c] = UInt16((UInt32(all[c]) * coverage * 65_535 + 32_512) / 65_025) }
                wide[i + 3] = UInt16(coverage * 257)
            }
            product = .words(wide)
        case .words(var all):
            var isOpaque = true
            for i in stride(from: 0, to: all.count, by: 4) where all[i + 3] != 65_535 {
                isOpaque = false
                let coverage = UInt32(all[i + 3])
                for c in i ..< i + 3 { all[c] = UInt16((UInt32(all[c]) * coverage + 32_767) / 65_535) }
            }
            guard !isOpaque else { return nil }
            product = .words(all)
        case .halves(var all):
            var isOpaque = true
            for i in stride(from: 0, to: all.count, by: 4) where all[i + 3] != 1 {
                isOpaque = false
                for c in i ..< i + 3 { all[c] = max(-.greatestFiniteMagnitude, min(.greatestFiniteMagnitude, all[c] * all[i + 3])) }
            }
            guard !isOpaque else { return nil }
            product = .halves(all)
        }
        return MapNumbers(width: width, height: height, values: product, carriesCoverage: true)
    }

    /// The numbers as a texture a shader reads them from raw, at `fitted` when
    /// that is another size, with room for its smaller levels when `leveled`.
    func texture(fitted: (width: Int, height: Int), leveled: Bool, on device: MTLDevice) -> MTLTexture? {
        if fitted.width != width || fitted.height != height { return resized(to: fitted)?.texture(fitted: fitted, leveled: leveled, on: device) }
        switch values {
        case .bytes(let all): return upload(all, as: .rgba8Unorm, leveled: leveled, on: device)
        case .words(let all): return upload(all, as: .rgba16Unorm, leveled: leveled, on: device)
        case .halves(let all): return upload(all, as: .rgba16Float, leveled: leveled, on: device)
        }
    }

    private func upload<Value>(_ all: [Value], as format: MTLPixelFormat, leveled: Bool, on device: MTLDevice) -> MTLTexture? {
        guard width <= Image.maxSide, height <= Image.maxSide, all.count == width * height * 4 else { return nil }
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format, width: width, height: height, mipmapped: leveled)
        descriptor.usage = leveled ? Image.leveledUsage : .shaderRead
        descriptor.storageMode = ollinUploadStorageMode
        guard let texture = device.makeTexture(descriptor: descriptor) else { return nil }
        all.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            texture.replace(region: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0,
                            withBytes: base, bytesPerRow: width * 4 * MemoryLayout<Value>.stride)
        }
        return texture
    }

    /// The map at another size, each number averaged as a number. Sixteen-bit
    /// numbers come back as half floats, eleven bits of them.
    private func resized(to size: (width: Int, height: Int)) -> MapNumbers? {
        let made: Values?
        switch values {
        case .bytes(let all):
            made = Image.resampled(all, width: width, height: height, to: size.width, size.height, numbers: true).map(Values.bytes)
        case .words(let all):
            made = Image.resampled(all.map { Float16(Float($0) / 65_535) }, width: width, height: height,
                                   to: size.width, size.height, numbers: true).map(Values.halves)
        case .halves(let all):
            made = Image.resampled(all, width: width, height: height, to: size.width, size.height, numbers: true).map(Values.halves)
        }
        return made.map { MapNumbers(width: size.width, height: size.height, values: $0, carriesCoverage: carriesCoverage) }
    }

    /// Put `color` at pixel `pixel`, as the numbers its components are.
    func replacing(_ pixels: [(index: Int, color: Color)]) -> MapNumbers {
        func unit(_ value: Double) -> Double { max(0, min(1, value)) }
        func channels(_ color: Color) -> [Double] { [color.red, color.green, color.blue, color.alpha] }
        let replaced: Values
        switch values {
        case .bytes(var all):
            for pixel in pixels { for (c, v) in channels(pixel.color).enumerated() { all[pixel.index * 4 + c] = Image.byte(ofUnit: v) } }
            replaced = .bytes(all)
        case .words(var all):
            for pixel in pixels { for (c, v) in channels(pixel.color).enumerated() { all[pixel.index * 4 + c] = UInt16((unit(v) * 65_535).rounded()) } }
            replaced = .words(all)
        case .halves(var all):
            for pixel in pixels { for (c, v) in channels(pixel.color).enumerated() { all[pixel.index * 4 + c] = Float16(v) } }
            replaced = .halves(all)
        }
        return MapNumbers(width: width, height: height, values: replaced, carriesCoverage: carriesCoverage)
    }
}

extension MapNumbers {

    /// The numbers `source` stores, as deep as it stores them, or `nil` for a
    /// picture whose channels are not colors or a gray (inks, an index whose
    /// palette is neither).
    ///
    /// The picture is told it is in the space the numbers are asked for in, so
    /// the conversion that takes its layout apart (byte order, channel order, a
    /// gray spread to three channels, coverage divided back out) has no color
    /// to convert. A float file's number that is not one is zero, as it is in a
    /// picture.
    static func stored(in source: CGImage) -> MapNumbers? {
        let isFloat = source.bitmapInfo.contains(.floatComponents)
        guard let space = CGColorSpace(name: isFloat ? CGColorSpace.extendedSRGB : CGColorSpace.sRGB),
              let retold = retold(source, asIn: space) else { return nil }
        let values: Values?
        if isFloat {
            values = straight(retold, in: space, bits: 16, isFloat: true, as: Float16.self).map {
                .halves($0.map { $0.isNaN ? 0 : max(-.greatestFiniteMagnitude, min(.greatestFiniteMagnitude, $0)) })
            }
        } else if source.bitsPerComponent > 8 {
            values = straight(retold, in: space, bits: 16, isFloat: false, as: UInt16.self).map(Values.words)
        } else {
            values = straight(retold, in: space, bits: 8, isFloat: false, as: UInt8.self).map(Values.bytes)
        }
        return values.map { MapNumbers(width: source.width, height: source.height, values: $0, carriesCoverage: false) }
    }

    /// The pixels `source` stores, said to be in `space`: its channels, its
    /// gray, or the entries of its palette taken as they are, with no regard for
    /// the space they came in. `nil` for a picture whose channels are neither.
    ///
    /// The bytes go into a picture of their own. `CGImage.copy(colorSpace:)`
    /// looks like the way to say this and is a trap: the copy shares the
    /// decoder's storage, and after one is made the system's next straight read
    /// of the ORIGINAL comes back unconverted too, so reading a file as a map
    /// changed the color it was drawn in afterward.
    static func retold(_ source: CGImage, asIn space: CGColorSpace) -> CGImage? {
        let told: CGColorSpace?
        switch source.colorSpace?.model {
        case .rgb: told = space
        case .monochrome: told = CGColorSpaceCreateDeviceGray()
        case .indexed:
            guard let own = source.colorSpace, own.baseColorSpace?.model == .rgb, let table = own.colorTable else { return nil }
            told = CGColorSpace(indexedBaseSpace: space, last: table.count / 3 - 1, colorTable: table)
        default: told = nil
        }
        guard let told, let data = source.dataProvider?.data, let provider = CGDataProvider(data: data) else { return nil }
        return CGImage(width: source.width, height: source.height, bitsPerComponent: source.bitsPerComponent,
                       bitsPerPixel: source.bitsPerPixel, bytesPerRow: source.bytesPerRow, space: told,
                       bitmapInfo: source.bitmapInfo, provider: provider, decode: source.decode,
                       shouldInterpolate: false, intent: source.renderingIntent)
    }

    /// The colors of `source` as sRGB numbers at sixteen bits a channel.
    static func sixteenBits(of source: CGImage) -> MapNumbers? {
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let words = straight(source, in: space, bits: 16, isFloat: false, as: UInt16.self) else { return nil }
        return MapNumbers(width: source.width, height: source.height, values: .words(words), carriesCoverage: false)
    }

    /// The numbers as a picture that stores them: read raw, they are the
    /// numbers again.
    func cgImage() -> CGImage? {
        func wrapped<Value>(_ all: [Value], in name: CFString, as layout: UInt32) -> CGImage? {
            guard let space = CGColorSpace(name: name),
                  let provider = CGDataProvider(data: all.withUnsafeBytes { Data($0) } as CFData) else { return nil }
            return CGImage(width: width, height: height, bitsPerComponent: 16, bitsPerPixel: 64, bytesPerRow: width * 8,
                           space: space, bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.last.rawValue
                               | CGBitmapInfo.byteOrder16Little.rawValue | layout),
                           provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
        }
        switch values {
        case .bytes(let all): return Image.makeCGImage(all, width: width, height: height)
        case .words(let all): return wrapped(all, in: CGColorSpace.sRGB, as: 0)
        case .halves(let all): return wrapped(all, in: CGColorSpace.extendedSRGB, as: CGBitmapInfo.floatComponents.rawValue)
        }
    }

    /// The same for a PNG, which holds no floats: those go in at sixteen bits,
    /// held to 0...1.
    func filePicture() -> CGImage? {
        guard case .halves(let all) = values else { return cgImage() }
        let words = all.map { UInt16((max(0, min(1, Float($0))) * 65_535).rounded()) }
        return MapNumbers(width: width, height: height, values: .words(words), carriesCoverage: carriesCoverage).cgImage()
    }

    /// `source` as four straight channels a pixel of `bits` bits in `space`,
    /// rows from the top and closed up, or `nil` when the conversion refuses it.
    static func straight<Value: ExpressibleByIntegerLiteral>(
        _ source: CGImage, in space: CGColorSpace, bits: Int, isFloat: Bool, as: Value.Type) -> [Value]? {
        guard let count = Image.byteCount(width: source.width, height: source.height) else { return nil }
        var info = CGImageAlphaInfo.last.rawValue
        if bits == 16 { info |= CGBitmapInfo.byteOrder16Little.rawValue }
        if isFloat { info |= CGBitmapInfo.floatComponents.rawValue }
        var format = vImage_CGImageFormat(
            bitsPerComponent: UInt32(bits), bitsPerPixel: UInt32(bits * 4), colorSpace: Unmanaged.passUnretained(space),
            bitmapInfo: CGBitmapInfo(rawValue: info), version: 0, decode: nil, renderingIntent: .defaultIntent)
        var buffer = vImage_Buffer()
        guard vImageBuffer_InitWithCGImage(&buffer, &format, nil, source, vImage_Flags(kvImageNoFlags)) == kvImageNoError,
              let data = buffer.data else { return nil }
        defer { free(data) }
        guard Int(buffer.width) == source.width, Int(buffer.height) == source.height else { return nil }
        let rowBytes = source.width * bits / 2
        var out = [Value](repeating: 0, count: count)
        out.withUnsafeMutableBytes { target in
            guard let base = target.baseAddress else { return }
            for row in 0 ..< source.height { memcpy(base + row * rowBytes, data + row * buffer.rowBytes, rowBytes) }
        }
        return out
    }
}
