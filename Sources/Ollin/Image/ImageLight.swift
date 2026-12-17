import Accelerate
import CoreGraphics
import Foundation
import Metal

// A picture kept as light.
//
// Most pictures are four bytes a pixel: three colors as the sRGB curve encodes
// them and a coverage, which is all an 8-bit sRGB file holds. Some files hold
// more. A 16-bit file has steps between the 8-bit ones, which show in a dark
// ramp and wherever a tone is stretched. A photograph in Display P3 has reds and
// greens sRGB has no number for. An HDR picture has highlights brighter than
// white. Read into four bytes, each of those is gone before the canvas, which
// composites in floating point, ever sees it.
//
// Such a picture is held as light instead: each channel the light the color
// stands for, in sRGB's primaries, times the coverage, as a 16-bit float, eight
// bytes a pixel. A color outside sRGB has a component below zero or above one
// there, and a highlight runs past one, the way `Color(displayP3:green:blue:)`
// and the canvas hold them. It is the layout the blend wants, so the texture is
// these values as they are, and it is the layout Core Graphics draws in, so a
// file arrives in one draw, its color space converted and nothing rounded to
// eight bits on the way. The pixel subscript reads and writes the same values.
//
// What a picture keeps is asked for in the words a sketch says it in, a
// `ColorOutput`:
//
// - depth is kept always. The steps between the 8-bit ones lie between two
//   numbers a reader already expects, so they can surprise nobody.
// - colors outside sRGB are kept for `.wide` and `.extended`. They come back
//   from the subscript as components outside 0...1, which a sketch that never
//   asked for them would index an array with.
// - values brighter than white are kept for `.extended`. For the other two an
//   HDR picture is brought under white the way an ordinary screen shows it,
//   which is the system's own tone curve, and a file that carries an ordinary
//   picture beside its highlights (a gain map, as a phone writes) gives that
//   picture.
extension Image {

    /// Whether `source`, read for `output`, holds something four 8-bit sRGB
    /// channels would lose: more than eight bits a channel, or, for an output
    /// that shows them, colors outside sRGB.
    static func holdsMore(_ source: CGImage, for output: ColorOutput) -> Bool {
        if source.bitsPerComponent > 8 { return true }
        return output != .standard && reachesPastSRGB(source.colorSpace)
    }

    /// Whether `space` names colors outside sRGB, asked of its corners: every
    /// color of a space of primaries lies between them, so when none of them
    /// leaves sRGB none of its colors does. The margin is for the many profiles
    /// that are sRGB to a few parts in a thousand.
    static func reachesPastSRGB(_ space: CGColorSpace?) -> Bool {
        guard let space, let sRGB = CGColorSpace(name: CGColorSpace.extendedSRGB) else { return false }
        let own = space.model == .indexed ? space.baseColorSpace ?? space : space
        // A space of every color there is.
        if own.model == .lab || own.model == .XYZ { return true }
        guard own.model == .rgb || own.model == .cmyk else { return false }
        if CGColorSpaceUsesExtendedRange(own) { return true }
        let channels = own.numberOfComponents
        for corner in 0 ..< 1 << channels {
            let components = (0 ..< channels).map { CGFloat(corner >> $0 & 1) } + [1]
            guard let converted = CGColor(colorSpace: own, components: components)?
                .converted(to: sRGB, intent: .defaultIntent, options: nil)?.components else { return own.isWideGamutRGB }
            if converted.prefix(3).contains(where: { $0 < -0.01 || $0 > 1.01 }) { return true }
        }
        return false
    }

    /// Whether the numbers a picture in `space` stores are the sRGB numbers of
    /// its colors, so that reading them with no regard for the space gives the
    /// same picture: sRGB itself under any name, the device spaces, and the
    /// gray a file with no profile is given.
    static func storesSRGB(_ space: CGColorSpace?) -> Bool {
        guard let space else { return true }
        let own = space.model == .indexed ? space.baseColorSpace ?? space : space
        let plain = [CGColorSpace.sRGB, CGColorSpace.extendedSRGB, CGColorSpace.genericGrayGamma2_2,
                     CGColorSpace.extendedGray]
        if let name = own.name, plain.contains(name) { return true }
        if own == CGColorSpaceCreateDeviceRGB() || own == CGColorSpaceCreateDeviceGray() { return true }
        guard let sRGB = CGColorSpace(name: CGColorSpace.extendedSRGB) else { return false }
        let asked: [[CGFloat]]
        switch own.model {
        case .monochrome: asked = [[0.1], [0.5], [0.9]]
        case .rgb: asked = [[0.1, 0.1, 0.1], [0.5, 0.5, 0.5], [0.9, 0.2, 0.2], [0.2, 0.9, 0.2], [0.2, 0.2, 0.9]]
        default: return false
        }
        for components in asked {
            guard let converted = CGColor(colorSpace: own, components: components + [1])?
                .converted(to: sRGB, intent: .defaultIntent, options: nil)?.components, converted.count >= 3 else { return false }
            for channel in 0 ..< 3 where abs(converted[channel] - components[min(channel, components.count - 1)]) > 0.004 {
                return false
            }
        }
        return true
    }

    /// `source` drawn as light for `output`: a bitmap its own size of half
    /// floats, rows from the top, each channel light times coverage in sRGB's
    /// primaries. `nil` when the bitmap could not be made.
    ///
    /// Every draw here is into an extended space, one with no ceiling, and what
    /// is past the output's reach is held back after. A space that stops at
    /// white would do that on the way in, and loses a 16-bit file's dark steps
    /// doing it.
    static func lightBitmap(of source: CGImage, for output: ColorOutput) -> CGContext? {
        let isFloat = source.bitmapInfo.contains(.floatComponents)
        let isHDR = source.colorSpace.map { CGColorSpaceUsesITUR_2100TF($0) } ?? false
        let source = isFloat && isHDR ? statingCoverage(source) ?? source : source
        // An HDR picture is toned down to a screen that stops at white, by the
        // system's own curve, unless the output keeps what is above it.
        let headroom: Float? = isHDR && output != .extended ? 1 : nil
        let drawn: CGContext?
        switch output {
        case .standard:
            drawn = lightBitmap(drawing: source, in: CGColorSpace.extendedLinearSRGB, headroom: headroom)
            if let drawn, isFloat || isHDR || reachesPastSRGB(source.colorSpace) { holdUnderWhite(drawn) }
        case .wide where isFloat && !isHDR:
            // Floats that say nothing of how bright they run have no curve to
            // bring them down by, so they are cut at white, in the primaries
            // the output shows.
            drawn = lightBitmap(drawing: source, in: CGColorSpace.extendedLinearDisplayP3, headroom: nil).flatMap { bitmap in
                holdUnderWhite(bitmap)
                return bitmap.makeImage().flatMap { lightBitmap(drawing: $0, in: CGColorSpace.extendedLinearSRGB, headroom: nil) }
            }
        case .wide, .extended:
            drawn = lightBitmap(drawing: source, in: CGColorSpace.extendedLinearSRGB, headroom: headroom)
            if isFloat, let drawn { holdToFinite(drawn) }
        }
        return drawn
    }

    /// A float picture with no coverage channel, with one that says it is
    /// opaque. Core Graphics draws an HDR picture of 32-bit floats whose fourth
    /// channel is padding as nothing at all when it is to tone it down.
    private static func statingCoverage(_ source: CGImage) -> CGImage? {
        guard !carriesCoverage(source), let space = source.colorSpace,
              let count = byteCount(width: source.width, height: source.height),
              let context = CGContext(data: nil, width: source.width, height: source.height, bitsPerComponent: 32,
                                      bytesPerRow: count / source.height * 4, space: space,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
                                          | CGBitmapInfo.floatComponents.rawValue
                                          | CGBitmapInfo.byteOrder32Little.rawValue) else { return nil }
        context.draw(source, in: CGRect(x: 0, y: 0, width: source.width, height: source.height))
        return context.makeImage()
    }

    /// `source` at sixteen bits a channel in Display P3: what a picture of
    /// floats is written to a file as. The system writes one in linear light at
    /// eight bits, which is a handful of steps where the eye has most.
    static func sixteenBitP3(of source: CGImage) -> CGImage? {
        guard let space = CGColorSpace(name: CGColorSpace.displayP3),
              let count = lightByteCount(width: source.width, height: source.height),
              let context = CGContext(data: nil, width: source.width, height: source.height, bitsPerComponent: 16,
                                      bytesPerRow: count / source.height, space: space,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
                                          | CGBitmapInfo.byteOrder16Little.rawValue) else { return nil }
        context.draw(source, in: CGRect(x: 0, y: 0, width: source.width, height: source.height))
        return context.makeImage()
    }

    private static func lightBitmap(drawing source: CGImage, in space: CFString, headroom: Float?) -> CGContext? {
        guard let space = CGColorSpace(name: space),
              let count = lightByteCount(width: source.width, height: source.height),
              let context = CGContext(data: nil, width: source.width, height: source.height, bitsPerComponent: 16,
                                      bytesPerRow: count / source.height, space: space, bitmapInfo: lightLayout) else { return nil }
        if let headroom { _ = context.setEDRTargetHeadroom(headroom) }
        context.draw(source, in: CGRect(x: 0, y: 0, width: source.width, height: source.height))
        return context
    }

    /// Hold every color of `bitmap` to 0...1 at its coverage: no component
    /// below zero, and none above the coverage, which is as bright as white is
    /// there. A component that is not a number is zero.
    private static func holdUnderWhite(_ bitmap: CGContext) {
        guard let data = bitmap.data else { return }
        holdToFinite(bitmap)
        let flags = vImage_Flags(kvImageNoFlags), width = bitmap.width
        let rows = max(1, min(bitmap.height, (1 << 18) / width))
        let floats = UnsafeMutablePointer<Float>.allocate(capacity: width * rows * 4)
        defer { floats.deallocate() }
        var low: Float = 0
        for first in stride(from: 0, to: bitmap.height, by: rows) {
            let count = min(rows, bitmap.height - first)
            // The four channels side by side are one plane four times as wide
            // to a pass that treats them alike.
            var halves = vImage_Buffer(data: data + first * bitmap.bytesPerRow, height: vImagePixelCount(count),
                                       width: vImagePixelCount(width * 4), rowBytes: bitmap.bytesPerRow)
            var wide = vImage_Buffer(data: floats, height: vImagePixelCount(count),
                                     width: vImagePixelCount(width * 4), rowBytes: width * 16)
            var pixels = wide
            pixels.width = vImagePixelCount(width)
            vImageConvert_Planar16FtoPlanarF(&halves, &wide, flags)
            vImageClipToAlpha_RGBAFFFF(&pixels, &pixels, flags)
            vDSP_vthr(floats, 1, &low, floats, 1, vDSP_Length(width * count * 4))
            vImageConvert_PlanarFtoPlanar16F(&wide, &halves, flags)
        }
    }

    /// Four half floats a pixel, the coverage last and multiplied in.
    private static let lightLayout = CGImageAlphaInfo.premultipliedLast.rawValue
        | CGBitmapInfo.floatComponents.rawValue | CGBitmapInfo.byteOrder16Little.rawValue

    /// The bytes of a `width` by `height` picture held as light.
    static func lightByteCount(width: Int, height: Int) -> Int? {
        guard let count = byteCount(width: width, height: height) else { return nil }
        let (bytes, past) = count.multipliedReportingOverflow(by: 2)
        return past ? nil : bytes
    }

    /// The brightest value a half float holds.
    static let mostLight = 65_504.0

    /// Put a number where a float file holds none (a render leaves a component
    /// that is not a number now and then, and one would spread over every
    /// smaller level): zero for that, and the brightest value there is for one
    /// past it.
    private static func holdToFinite(_ bitmap: CGContext) {
        guard let data = bitmap.data else { return }
        let count = bitmap.width * 4
        for row in 0 ..< bitmap.height {
            let values = (data + row * bitmap.bytesPerRow).assumingMemoryBound(to: UInt16.self)
            for i in 0 ..< count where values[i] & 0x7C00 == 0x7C00 {
                values[i] = values[i] & 0x03FF != 0 ? 0 : (values[i] & 0x8000) | 0x7BFF
            }
        }
    }

    /// The values of a bitmap `lightBitmap(of:for:)` made, its rows closed up.
    static func lightValues(of bitmap: CGContext) -> [Float16]? {
        guard let data = bitmap.data, let bytes = lightByteCount(width: bitmap.width, height: bitmap.height) else { return nil }
        let rowBytes = bitmap.width * 8
        var values = [Float16](repeating: 0, count: bytes / 2)
        values.withUnsafeMutableBytes { target in
            guard let base = target.baseAddress else { return }
            for row in 0 ..< bitmap.height {
                memcpy(base + row * rowBytes, data + row * bitmap.bytesPerRow, rowBytes)
            }
        }
        return values
    }

    /// Light `values` of a `width` by `height` picture as a `CGImage`, which
    /// says what they are: half floats in extended linear sRGB.
    static func makeCGImage(light values: [Float16], width: Int, height: Int) -> CGImage? {
        guard let bytes = lightByteCount(width: width, height: height), values.count * 2 == bytes,
              let space = CGColorSpace(name: CGColorSpace.extendedLinearSRGB),
              let provider = CGDataProvider(data: values.withUnsafeBytes { Data($0) } as CFData) else { return nil }
        return CGImage(width: width, height: height, bitsPerComponent: 16, bitsPerPixel: 64, bytesPerRow: width * 8,
                       space: space, bitmapInfo: CGBitmapInfo(rawValue: lightLayout), provider: provider,
                       decode: nil, shouldInterpolate: false, intent: .defaultIntent)
    }

    /// Upload light, `rowBytes` a row from `data`, as a texture of the same
    /// values, with room for its smaller levels when `leveled`.
    static func lightTexture(from data: UnsafeRawPointer, rowBytes: Int, width: Int, height: Int,
                             leveled: Bool, on device: MTLDevice) -> MTLTexture? {
        guard width <= maxSide, height <= maxSide else { return nil }
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .rgba16Float, width: width, height: height, mipmapped: leveled)
        descriptor.usage = leveled ? leveledUsage : .shaderRead
        descriptor.storageMode = ollinUploadStorageMode
        guard let texture = device.makeTexture(descriptor: descriptor) else { return nil }
        texture.replace(region: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0,
                        withBytes: data, bytesPerRow: rowBytes)
        return texture
    }

    /// The color of one pixel held as light, `light` its four values. Read for
    /// `.standard`, it stays within 0...1 to the last bit.
    static func color(ofLight light: SIMD4<Float16>, for output: ColorOutput) -> Color {
        let coverage = Double(light.w)
        guard coverage > 0 else { return .clear }
        func encoded(_ value: Float16) -> Double {
            let component = Color.linearToSrgb(Double(value) / coverage)
            return output == .standard ? max(0, min(1, component)) : component
        }
        return Color(red: encoded(light.x), green: encoded(light.y), blue: encoded(light.z), alpha: min(1, coverage))
    }

    /// `color` as one pixel held as light. A picture read for `.standard` keeps
    /// what an 8-bit one would, at its own depth; the others keep the color as
    /// it was written, held to what a half float can say.
    static func light(of color: Color, for output: ColorOutput) -> SIMD4<Float16> {
        let coverage = color.alpha > 0 ? min(1, color.alpha) : 0
        guard Float16(coverage) > 0 else { return .zero }
        func weighed(_ component: Double) -> Float16 {
            let named = output == .standard ? max(0, min(1, component)) : component
            let light = Color.srgbToLinear(named) * coverage
            return light.isNaN ? 0 : Float16(max(-mostLight, min(mostLight, light)))
        }
        return SIMD4(weighed(color.red), weighed(color.green), weighed(color.blue), Float16(coverage))
    }
}
