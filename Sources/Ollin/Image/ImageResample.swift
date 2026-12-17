import Accelerate
import Foundation

// A picture made smaller or larger, on the CPU.
//
// A small copy of a picture is what its pixels add up to: each pixel of the
// copy holds the light of the pixels under it, each by the share of it that
// lies under. So a reduction is an area mean, taken of light, which is each
// color decoded from the sRGB curve, and of light times coverage, so that a
// clear pixel's color (which is whatever the file left there) weighs nothing
// and a half-clear one weighs half. Fine black and white bars at half size are
// then half the light, 188 written down, the tone the same picture has drawn
// small on the canvas, since a texture's smaller levels are the same mean
// (`ImageLevels.swift`). Averaging the numbers a file stores instead gives 128,
// a picture that darkens as it shrinks.
//
// A larger copy has pixels with nothing under them to add up, and is
// interpolated: each pixel lies between the centers of four of the picture's
// and takes them by how near each is, which is what the picture drawn larger on
// the canvas shows.
//
// Neither weight is ever negative, on purpose. A sharper kernel dips below
// zero beside an edge, and in light a small dip is a large step: a dark gray
// beside white is pulled toward black, a line along every bright edge, and a
// color can come out brighter than it is covered. Weights that only average
// cannot do either, so a copy is as soft as the picture drawn at that size and
// has nothing in it the picture did not.
//
// A map of numbers (`Image.holdsNumbers`) is not light: its bytes are resampled
// as the numbers they are, with no curve and no weighting. A picture held as
// light at sixteen bits a channel (`ImageLight.swift`) is what the sums are
// taken of already, so its values go in and come out with no curve either, and
// a highlight brighter than white or a color outside sRGB stays one.
//
// The result is made a band of its rows at a time, the bands side by side, one
// to a core, and nothing the size of the picture is ever held as floats: a
// band reads the rows of the picture under it a few at a time, adds them up,
// and is written out. Which side is resampled first is chosen for the smaller
// rows in between (a tall strip made into a wide one is added up down its
// length before it is stretched, never stretched first).
//
// The work is Accelerate's: a loop over every pixel of a photograph is too slow
// written out in a build that is not optimized, which is the build a sketch is
// usually run with. Across a row the pass is vImage's shear, which takes the
// weights as a function of the distance from a pixel of the result to a pixel
// of the picture, in pixels of whichever of the two is larger, and leaves the
// normalizing to that function. It keeps a table of weights for a fixed number
// of places between two pixels and takes the nearest, so a width that divides
// evenly is the exact mean, and any other is that mean of a picture moved
// across by under a hundredth of a pixel. A width reduced sixty-four times or
// more is summed outright, a stretch of the row for each pixel, which is exact
// and needs no table the size of the stretch. Down the picture nothing needs a
// table at any height: a row of the result is whole rows of the picture added
// up in double precision, each by its share.
extension Image {

    /// The weights of one window: for a reduction, the share of a pixel of the
    /// result that each pixel of the picture lies under; for an enlargement,
    /// how near each of the two pixels a sample lies between is. `kept` is the
    /// result's side over the picture's, handed over as the filter's own data.
    private static let weights: @convention(c) (UnsafePointer<Float>?, UnsafeMutablePointer<Float>?,
                                                UInt, UnsafeMutableRawPointer?) -> Void = { positions, weights, count, kept in
        guard let positions, let weights, let kept else { return }
        let scale = kept.assumingMemoryBound(to: Float.self).pointee
        var sum: Float = 0
        for i in 0 ..< Int(count) {
            let x = positions[i]
            // A pixel of the picture is `scale` wide in pixels of a smaller
            // result, centered `x` from the result's pixel, which spans a half
            // either way: the length the two share.
            let weight = scale < 1 ? max(0, min(0.5, x + scale / 2) - max(-0.5, x - scale / 2))
                                   : max(0, 1 - abs(x))
            weights[i] = weight
            sum += weight
        }
        guard sum != 0 else { return }
        for i in 0 ..< Int(count) { weights[i] /= sum }
    }

    /// How far the weights reach, in the units the positions come in: a pixel
    /// of a smaller result and a narrower pixel of the picture share nothing
    /// once their centers are this far apart, and neither do the two pixels a
    /// larger result's sample lies between.
    private static let reach: Float = 1

    /// The reduction of a width from which a row is summed outright.
    private static let summedReduction = 64

    /// The pixels a band's scratch holds at the most.
    private static let bandPixels = 1 << 17

    /// The light each byte stands for, and each byte as a plain number.
    private static let lightOfByte: [Float] = (0 ..< 256).map { Float(Color.srgbToLinear(Double($0) / 255)) }
    private static let numberOfByte: [Float] = (0 ..< 256).map { Float($0) / 255 }

    /// RGBA8 `bytes` of a `width` by `height` picture as `newWidth` by
    /// `newHeight`, or `nil` when a size is not one or a pass refused.
    ///
    /// A picture's bytes are straight (each color as the sRGB curve encodes it,
    /// beside its coverage), and so is what comes back: the light under each
    /// pixel of the result, weighted by coverage, with a pixel of no coverage
    /// left with no color. With `numbers`, the bytes are a map's and each
    /// channel is resampled as the number it is. The same size is the same
    /// bytes, and a side that does not change is left as it is.
    static func resampled(_ bytes: [UInt8], width: Int, height: Int,
                          to newWidth: Int, _ newHeight: Int, numbers: Bool) -> [UInt8]? {
        resampled(bytes, width: width, height: height, to: newWidth, newHeight, holding: numbers ? .numbers : .picture)
    }

    /// Four half floats a pixel of a `width` by `height` picture as `newWidth`
    /// by `newHeight`, each channel averaged as the value it is: light times
    /// coverage and the coverage, or with `numbers` the channels of a map,
    /// whose fourth is a number like the others. `nil` as for bytes.
    static func resampled(_ values: [Float16], width: Int, height: Int,
                          to newWidth: Int, _ newHeight: Int, numbers: Bool) -> [Float16]? {
        resampled(values, width: width, height: height, to: newWidth, newHeight, holding: numbers ? .values : .light)
    }

    /// What the four channels of a pixel are.
    private enum Holding {
        /// Bytes: a color under the sRGB curve, straight, and its coverage.
        case picture
        /// Bytes: numbers.
        case numbers
        /// Half floats: light times coverage, and the coverage.
        case light
        /// Half floats: numbers.
        case values

        var isFloat: Bool { self == .light || self == .values }
    }

    /// Four channels a pixel of `Value`, a byte or a half float as `holding`
    /// has it, at the new size.
    private static func resampled<Value: ExpressibleByIntegerLiteral & Sendable>(
        _ bytes: [Value], width: Int, height: Int, to newWidth: Int, _ newHeight: Int, holding: Holding) -> [Value]? {
        guard width > 0, height > 0, newWidth > 0, newHeight > 0,
              let count = byteCount(width: width, height: height), bytes.count == count,
              let newCount = byteCount(width: newWidth, height: newHeight) else { return nil }
        if newWidth == width, newHeight == height { return bytes }

        // A row longer than a band's scratch is not read a row at a time: the
        // picture is turned on its side, so its long rows are its columns,
        // which are read a few rows at a time at any length and added up in
        // double precision. The shear's own arithmetic is single precision,
        // and past a few hundred thousand pixels a row it loses the place
        // (a strip of sixteen million and one pixels reduced by one came out
        // without its last). The picture's other side is short when one is
        // this long, so the turned picture needs no turning.
        if width > bandPixels, height <= bandPixels {
            guard let turned = quarterTurned(bytes, width: width, height: height, back: false),
                  let made = resampled(turned, width: height, height: width, to: newHeight, newWidth, holding: holding)
            else { return nil }
            return quarterTurned(made, width: newHeight, height: newWidth, back: true)
        }

        let plan = Plan(width: width, height: height, newWidth: newWidth, newHeight: newHeight, holding: holding)
        var filter: Filter?
        if newWidth != width, !plan.sumsAcross {
            guard let made = Filter(scale: Float(newWidth) / Float(width)) else { return nil }
            filter = made
        }
        defer { filter?.free() }

        let bandRows = max(1, min(newHeight, bandPixels / max(plan.addedWidth, newWidth)))
        let bandCount = (newHeight + bandRows - 1) / bandRows
        // What each band made of its rows, written by its own index only.
        let done = UnsafeMutablePointer<Bool>.allocate(capacity: bandCount)
        done.initialize(repeating: false, count: bandCount)
        defer { done.deallocate() }

        var out = [Value](repeating: 0, count: newCount)
        let shared = filter
        bytes.withUnsafeBytes { source in
            out.withUnsafeMutableBytes { target in
                guard let from = source.baseAddress, let to = target.baseAddress else { return }
                let work: (Int) -> Void = { band in
                    let first = band * bandRows
                    done[band] = resampleBand(rows: first ..< min(newHeight, first + bandRows), of: plan,
                                              from: from, to: to, filter: shared)
                }
                // A band whose rows are longer than its scratch was sized for
                // (a result hundreds of thousands of pixels wide) holds that
                // much for each row, so such bands go one at a time.
                if max(plan.addedWidth, newWidth) > bandPixels {
                    for band in 0 ..< bandCount { work(band) }
                } else {
                    DispatchQueue.concurrentPerform(iterations: bandCount, execute: work)
                }
            }
        }
        return (0 ..< bandCount).allSatisfy { done[$0] } ? out : nil
    }

    /// Four channels a pixel of a `width` by `height` picture turned a quarter
    /// turn, `height` by `width`, or turned back the other way with `back`.
    private static func quarterTurned<Value: ExpressibleByIntegerLiteral & Sendable>(
        _ bytes: [Value], width: Int, height: Int, back: Bool) -> [Value]? {
        guard let count = byteCount(width: width, height: height), bytes.count == count else { return nil }
        let pixel = MemoryLayout<Value>.stride * 4
        var out = [Value](repeating: 0, count: count)
        var clear: [UInt8] = [0, 0, 0, 0], clearWide: [UInt16] = [0, 0, 0, 0]
        let turned = bytes.withUnsafeBytes { source -> Bool in
            out.withUnsafeMutableBytes { target -> Bool in
                var from = vImage_Buffer(data: UnsafeMutableRawPointer(mutating: source.baseAddress), height: vImagePixelCount(height),
                                         width: vImagePixelCount(width), rowBytes: width * pixel)
                var to = vImage_Buffer(data: target.baseAddress, height: vImagePixelCount(width),
                                       width: vImagePixelCount(height), rowBytes: height * pixel)
                let turn = UInt8(back ? kRotate270DegreesCounterClockwise : kRotate90DegreesCounterClockwise)
                // A quarter turn moves pixels and reads none of them, so four
                // half floats move as four 16-bit integers.
                return (pixel == 4 ? vImageRotate90_ARGB8888(&from, &to, turn, &clear, vImage_Flags(kvImageNoFlags))
                                   : vImageRotate90_ARGB16U(&from, &to, turn, &clearWide, vImage_Flags(kvImageNoFlags))) == kvImageNoError
            }
        }
        return turned ? out : nil
    }

    /// Whether a `width` by `height` picture made `newWidth` by `newHeight` is
    /// resampled across before its rows are added up: the order whose rows in
    /// between are the shorter. Across first leaves rows of the new width, one
    /// for each row of the picture; down first leaves rows of the picture's
    /// width, one for each row of the result.
    static func resamplesAcrossFirst(width: Int, height: Int, newWidth: Int, newHeight: Int) -> Bool {
        Double(newWidth) * Double(height) <= Double(width) * Double(newHeight)
    }

    /// What a resampling is asked for, and the order it is done in.
    private struct Plan {
        let width: Int, height: Int, newWidth: Int, newHeight: Int
        let holding: Holding
        /// The bytes of one pixel, in and out.
        var pixel: Int { holding.isFloat ? 8 : 4 }
        /// Whether a row is resampled across before the rows are added up
        /// (`resamplesAcrossFirst`).
        let acrossFirst: Bool
        /// Whether a row's pixels are summed outright, a stretch for each
        /// pixel of the result.
        let sumsAcross: Bool
        /// The width of the rows that are added up.
        var addedWidth: Int { acrossFirst ? newWidth : width }

        init(width: Int, height: Int, newWidth: Int, newHeight: Int, holding: Holding) {
            self.width = width; self.height = height
            self.newWidth = newWidth; self.newHeight = newHeight
            self.holding = holding
            acrossFirst = Image.resamplesAcrossFirst(width: width, height: height, newWidth: newWidth, newHeight: newHeight)
            sumsAcross = width / newWidth >= Image.summedReduction
        }
    }

    /// Four planes of one kind of scratch, let go together.
    private struct Planes<Value> {
        let planes: [UnsafeMutablePointer<Value>]
        init(count: Int) { planes = (0 ..< 4).map { _ in .allocate(capacity: max(1, count)) } }
        subscript(channel: Int) -> UnsafeMutablePointer<Value> { planes[channel] }
        func free() { planes.forEach { $0.deallocate() } }
    }

    /// Make rows `rows` of the result and write them to `to`. False when a
    /// pass refused.
    private static func resampleBand(rows: Range<Int>, of plan: Plan, from: UnsafeRawPointer,
                                     to: UnsafeMutableRawPointer, filter: Filter?) -> Bool {
        let added = plan.addedWidth
        // The rows of this band, added up in double precision: a row of a
        // reduction is the sum of as many rows as the picture has under it,
        // and a million small shares added in single precision do not come to
        // one (white came out a little clear).
        let sums = Planes<Double>(count: added * rows.count)
        defer { sums.free() }
        for channel in 0 ..< 4 { vDSP_vclrD(sums[channel], 1, vDSP_Length(added * rows.count)) }

        // The rows of the picture this band reads, and how many at a time.
        let span = Double(plan.height) / Double(plan.newHeight)
        let reduces = plan.newHeight <= plan.height
        let top: Int, bottom: Int
        if reduces {
            top = min(plan.height - 1, Int((Double(rows.lowerBound) * span).rounded(.down)))
            bottom = min(plan.height, Int((Double(rows.upperBound) * span).rounded(.up)))
        } else {
            top = max(0, Int(((Double(rows.lowerBound) + 0.5) * span - 0.5).rounded(.down)))
            bottom = min(plan.height, Int(((Double(rows.upperBound - 1) + 0.5) * span - 0.5).rounded(.down)) + 2)
        }
        let stripRows = max(1, min(bottom - top, bandPixels / max(plan.width, added)))
        let channelPlanes = Planes<UInt16>(count: plan.width * stripRows)
        let lights = Planes<Float>(count: plan.width * stripRows)
        let across = plan.acrossFirst && plan.newWidth != plan.width ? Planes<Float>(count: plan.newWidth * stripRows) : nil
        let wide = UnsafeMutablePointer<Double>.allocate(capacity: max(plan.width, plan.newWidth))
        defer { channelPlanes.free(); lights.free(); across?.free(); wide.deallocate() }

        var strip = top
        while strip < bottom {
            let count = min(stripRows, bottom - strip)
            guard light(rows: strip ..< strip + count, of: plan, from: from, channels: channelPlanes, into: lights) else { return false }
            var ready = lights
            if let across {
                guard resampleAcross(lights, rows: count, of: plan, into: across, filter: filter, wide: wide) else { return false }
                ready = across
            }
            // Each row of the strip goes to the rows of the band it lies
            // under, by its share of each.
            for row in strip ..< strip + count {
                let firstTaker: Int, lastTaker: Int
                if reduces {
                    firstTaker = max(rows.lowerBound, Int((Double(row) / span).rounded(.down)))
                    lastTaker = min(rows.upperBound - 1, Int((Double(row + 1) / span).rounded(.down)))
                } else {
                    // The rows of a taller result whose sample lies within one
                    // row of this one, with a row to spare either side.
                    firstTaker = max(rows.lowerBound, Int(((Double(row) - 0.5) / span - 0.5).rounded(.down)) - 1)
                    lastTaker = min(rows.upperBound - 1, Int(((Double(row) + 1.5) / span - 0.5).rounded(.up)) + 1)
                }
                guard firstTaker <= lastTaker else { continue }
                for taker in firstTaker ... lastTaker {
                    var share = Image.share(ofRow: row, in: taker, span: span, height: plan.height, reduces: reduces)
                    guard share > 0 else { continue }
                    let offset = (taker - rows.lowerBound) * added
                    for channel in 0 ..< 4 {
                        vDSP_vspdp(ready[channel] + (row - strip) * added, 1, wide, 1, vDSP_Length(added))
                        vDSP_vsmaD(wide, 1, &share, sums[channel] + offset, 1, sums[channel] + offset, 1, vDSP_Length(added))
                    }
                }
            }
            strip += count
        }

        // The sums as floats, across the rows if that was left for last, and out.
        let added32 = Planes<Float>(count: added * rows.count)
        defer { added32.free() }
        for channel in 0 ..< 4 {
            vDSP_vdpsp(sums[channel], 1, added32[channel], 1, vDSP_Length(added * rows.count))
        }
        var finished = added32
        var last: Planes<Float>?
        defer { last?.free() }
        if !plan.acrossFirst, plan.newWidth != plan.width {
            let made = Planes<Float>(count: plan.newWidth * rows.count)
            last = made
            guard resampleAcross(added32, rows: rows.count, of: plan, into: made, filter: filter, wide: wide) else { return false }
            finished = made
        }
        return plan.holding.isFloat ? store(finished, rows: rows, width: plan.newWidth, holdsCoverage: plan.holding == .light, to: to)
            : encode(finished, rows: rows, width: plan.newWidth, numbers: plan.holding == .numbers, to: to)
    }

    /// The share of row `taker` of the result that row `row` of the picture
    /// gives: for a shorter result the part of the taker's span the row fills,
    /// for a taller one how near the row is to the taker's sample, the first
    /// and last rows standing in for what lies past them.
    private static func share(ofRow row: Int, in taker: Int, span: Double, height: Int, reduces: Bool) -> Double {
        if reduces {
            let top = Double(taker) * span, bottom = Double(taker + 1) * span
            return max(0, min(bottom, Double(row + 1)) - max(top, Double(row))) / span
        }
        let at = (Double(taker) + 0.5) * span - 0.5
        let first = Int(at.rounded(.down)), far = at - Double(first)
        var share = 0.0
        if max(0, min(height - 1, first)) == row { share += 1 - far }
        if max(0, min(height - 1, first + 1)) == row { share += far }
        return share
    }

    /// Rows `rows` of the picture as four float planes its own width: a
    /// picture's colors as light times coverage, a map's bytes as the numbers
    /// they are, half floats as they are. `channels` is scratch for the four
    /// channels apart, in whichever of the two they come.
    private static func light(rows: Range<Int>, of plan: Plan, from: UnsafeRawPointer,
                              channels: Planes<UInt16>, into lights: Planes<Float>) -> Bool {
        // A band's calls stay on the band's own thread.
        let flags = vImage_Flags(kvImageDoNotTile)
        let width = plan.width, count = rows.count, channel = plan.pixel / 4
        var source = vImage_Buffer(data: UnsafeMutableRawPointer(mutating: from + rows.lowerBound * width * plan.pixel),
                                   height: vImagePixelCount(count), width: vImagePixelCount(width), rowBytes: width * plan.pixel)
        var split = (0 ..< 4).map {
            vImage_Buffer(data: channels[$0], height: vImagePixelCount(count), width: vImagePixelCount(width), rowBytes: width * channel)
        }
        if plan.holding.isFloat {
            // Taking four channels apart moves them and reads none, so half
            // floats go as 16-bit integers, and each plane is then widened.
            guard vImageConvert_ARGB16UtoPlanar16U(&source, &split[0], &split[1], &split[2], &split[3], flags) == kvImageNoError else {
                return false
            }
            for channel in 0 ..< 4 {
                var floats = buffer(lights[channel], width: width, height: count)
                guard vImageConvert_Planar16FtoPlanarF(&split[channel], &floats, flags) == kvImageNoError else { return false }
            }
            return true
        }
        let numbers = plan.holding == .numbers
        guard vImageConvert_ARGB8888toPlanar8(&source, &split[0], &split[1], &split[2], &split[3], flags) == kvImageNoError else {
            return false
        }
        var floats = (0 ..< 4).map { buffer(lights[$0], width: width, height: count) }
        for channel in 0 ..< 4 {
            let table = !numbers && channel < 3 ? lightOfByte : numberOfByte
            let converted = table.withUnsafeBufferPointer {
                vImageLookupTable_Planar8toPlanarF(&split[channel], &floats[channel], $0.baseAddress!, flags)
            }
            guard converted == kvImageNoError else { return false }
        }
        if !numbers {
            for channel in 0 ..< 3 {
                var color = floats[channel], coverage = floats[3]
                guard vImagePremultiplyData_PlanarF(&color, &coverage, &color, flags) == kvImageNoError else { return false }
            }
        }
        return true
    }

    /// `rows` rows of four planes from the picture's width to the new one.
    private static func resampleAcross(_ from: Planes<Float>, rows: Int, of plan: Plan, into: Planes<Float>,
                                       filter: Filter?, wide: UnsafeMutablePointer<Double>) -> Bool {
        let width = plan.width, newWidth = plan.newWidth
        if plan.sumsAcross {
            // Each pixel of the result is a stretch of the row summed in
            // double precision: its whole pixels, and the parts of the two at
            // its ends.
            let span = Double(width) / Double(newWidth)
            for channel in 0 ..< 4 {
                for row in 0 ..< rows {
                    vDSP_vspdp(from[channel] + row * width, 1, wide, 1, vDSP_Length(width))
                    for pixel in 0 ..< newWidth {
                        let left = Double(pixel) * span, right = Double(pixel + 1) * span
                        let first = min(width - 1, Int(left.rounded(.down)))
                        let last = min(width - 1, max(first, Int(right.rounded(.up)) - 1))
                        var sum = 0.0
                        if last > first + 1 { vDSP_sveD(wide + first + 1, 1, &sum, vDSP_Length(last - first - 1)) }
                        sum += wide[first] * (min(right, Double(first + 1)) - left)
                        if last > first { sum += wide[last] * (right - Double(last)) }
                        into[channel][row * newWidth + pixel] = Float(sum / span)
                    }
                }
            }
            return true
        }
        guard let filter else { return false }
        let flags = vImage_Flags(kvImageDoNotTile) | vImage_Flags(kvImageEdgeExtend)
        for channel in 0 ..< 4 {
            var source = buffer(from[channel], width: width, height: rows)
            var target = buffer(into[channel], width: newWidth, height: rows)
            guard vImageHorizontalShear_PlanarF(&source, &target, 0, 0, 0, 0, filter.pointer, 0, flags) == kvImageNoError else {
                return false
            }
        }
        return true
    }

    /// Four float planes of rows `rows` of the result back to RGBA8 in `to`:
    /// coverage held to 0...1, and for a picture each color held to its
    /// coverage, divided by it, and encoded.
    private static func encode(_ planes: Planes<Float>, rows: Range<Int>, width: Int, numbers: Bool,
                               to: UnsafeMutableRawPointer) -> Bool {
        let flags = vImage_Flags(kvImageDoNotTile)
        let pixels = width * rows.count
        var low: Float = 0, high: Float = 1
        vDSP_vclip(planes[3], 1, &low, &high, planes[3], 1, vDSP_Length(pixels))
        let bytes = Planes<UInt8>(count: pixels)
        defer { bytes.free() }
        var floats = (0 ..< 4).map { buffer(planes[$0], width: width, height: rows.count) }
        var split = (0 ..< 4).map {
            vImage_Buffer(data: bytes[$0], height: vImagePixelCount(rows.count), width: vImagePixelCount(width), rowBytes: width)
        }
        for channel in 0 ..< 3 {
            if numbers {
                vDSP_vclip(planes[channel], 1, &low, &high, planes[channel], 1, vDSP_Length(pixels))
                guard vImageConvert_PlanarFtoPlanar8(&floats[channel], &split[channel], 1, 0, flags) == kvImageNoError else { return false }
                continue
            }
            // No more light than coverage and none below nothing (the weights
            // only average, so this is for a float's last bit); then the color
            // the light was weighted from, under the sRGB curve again.
            var color = floats[channel], coverage = floats[3]
            guard vImageClipToAlpha_PlanarF(&color, &coverage, &color, flags) == kvImageNoError else { return false }
            vDSP_vthr(planes[channel], 1, &low, planes[channel], 1, vDSP_Length(pixels))
            guard vImageUnpremultiplyData_PlanarF(&color, &coverage, &color, flags) == kvImageNoError else { return false }
            // The curve as vImage takes it: below the boundary a line, above
            // it (a * x + b) to the power, plus c, with the curve's 1.055
            // inside the power.
            var power: [Float] = [Float(pow(1.055, 2.4)), 0, -0.055]
            var line: [Float] = [12.92, 0]
            guard vImagePiecewiseGamma_PlanarFtoPlanar8(&color, &split[channel], &power, 1 / 2.4, &line,
                                                        0.0031308, flags) == kvImageNoError else { return false }
        }
        guard vImageConvert_PlanarFtoPlanar8(&floats[3], &split[3], 1, 0, flags) == kvImageNoError else { return false }
        let target = to + rows.lowerBound * width * 4
        var whole = vImage_Buffer(data: target, height: vImagePixelCount(rows.count),
                                  width: vImagePixelCount(width), rowBytes: width * 4)
        guard vImageConvert_Planar8toARGB8888(&split[0], &split[1], &split[2], &split[3], &whole, flags) == kvImageNoError else {
            return false
        }
        // A pixel with no coverage has no color. Only a band with such a
        // pixel is walked for it, which an opaque picture has none of.
        var least: Float = 1
        vDSP_minv(planes[3], 1, &least, vDSP_Length(pixels))
        if !numbers, least < 0.5 / 255 {
            let written = target.assumingMemoryBound(to: UInt8.self)
            var i = 0
            while i < pixels * 4 {
                if written[i + 3] == 0 { written[i] = 0; written[i + 1] = 0; written[i + 2] = 0 }
                i += 4
            }
        }
        return true
    }

    /// Four float planes of rows `rows` of the result as half floats in `to`, a
    /// last channel that is a coverage held to 0...1 (the weights only average,
    /// so that is for a float's last bit).
    private static func store(_ planes: Planes<Float>, rows: Range<Int>, width: Int, holdsCoverage: Bool,
                              to: UnsafeMutableRawPointer) -> Bool {
        let flags = vImage_Flags(kvImageDoNotTile)
        let pixels = width * rows.count
        if holdsCoverage {
            var low: Float = 0, high: Float = 1
            vDSP_vclip(planes[3], 1, &low, &high, planes[3], 1, vDSP_Length(pixels))
        }
        let halves = Planes<UInt16>(count: pixels)
        defer { halves.free() }
        var split = (0 ..< 4).map {
            vImage_Buffer(data: halves[$0], height: vImagePixelCount(rows.count), width: vImagePixelCount(width), rowBytes: width * 2)
        }
        for channel in 0 ..< 4 {
            var floats = buffer(planes[channel], width: width, height: rows.count)
            guard vImageConvert_PlanarFtoPlanar16F(&floats, &split[channel], flags) == kvImageNoError else { return false }
        }
        var whole = vImage_Buffer(data: to + rows.lowerBound * width * 8, height: vImagePixelCount(rows.count),
                                  width: vImagePixelCount(width), rowBytes: width * 8)
        return vImageConvert_Planar16UtoARGB16U(&split[0], &split[1], &split[2], &split[3], &whole, flags) == kvImageNoError
    }

    private static func buffer(_ memory: UnsafeMutablePointer<Float>, width: Int, height: Int) -> vImage_Buffer {
        vImage_Buffer(data: memory, height: vImagePixelCount(height), width: vImagePixelCount(width),
                      rowBytes: width * MemoryLayout<Float>.stride)
    }

    /// The weights made into a resampling filter for one scale, in memory of
    /// its own: vImage writes the filter into a buffer the caller sets aside
    /// and reads the scale through a pointer for as long as the filter lives,
    /// and the caller lets both go. Read by every band at once, written by none.
    private struct Filter {
        let pointer: UnsafeMutableRawPointer
        private let scale: UnsafeMutablePointer<Float>

        init?(scale: Float) {
            guard scale > 0, scale.isFinite else { return nil }
            let size = vImageGetResamplingFilterSize(scale, Image.weights, Image.reach, vImage_Flags(kvImageNoFlags))
            guard size > 0 else { return nil }
            let kept = UnsafeMutablePointer<Float>.allocate(capacity: 1)
            kept.initialize(to: scale)
            let memory = UnsafeMutableRawPointer.allocate(byteCount: size, alignment: 16)
            guard vImageNewResamplingFilterForFunctionUsingBuffer(memory, scale, Image.weights, Image.reach, kept,
                                                                  vImage_Flags(kvImageNoFlags)) == kvImageNoError else {
                memory.deallocate()
                kept.deallocate()
                return nil
            }
            pointer = memory
            self.scale = kept
        }

        func free() {
            pointer.deallocate()
            scale.deallocate()
        }
    }
}
