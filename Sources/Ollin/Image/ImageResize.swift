import CoreGraphics
import Foundation

extension Image {
    /// This picture's pixels at `width` by `height`, straight RGBA8, as
    /// `resized(width:height:)` makes them (`ImageResample.swift`), or `nil`
    /// for a picture with no pixels here or when a pass refused.
    func resampledBytes(width newWidth: Int, height newHeight: Int) -> [UInt8]? {
        guard let pixels = straightPixelsOnce() else { return nil }
        return Image.resampled(pixels, width: width, height: height, to: newWidth, newHeight, numbers: false)
    }

    /// The light of a picture held as light, at `width` by `height`, or `nil`
    /// for any other picture or when a pass refused.
    func resampledLight(width newWidth: Int, height newHeight: Int) -> [Float16]? {
        lightOnce().flatMap { Image.resampled($0, width: width, height: height, to: newWidth, newHeight, numbers: false) }
    }
}

public extension Image {
    /// A copy of this image at `width` by `height` pixels. The way to make a
    /// small working copy of a large picture before handing it to something
    /// that reads every pixel: a stipple, a dither, a mosaic, a string-art
    /// winding. Setup-time work, so keep the result rather than resizing in
    /// `draw()`.
    ///
    /// A smaller copy holds, in each pixel, the light of the pixels under it:
    /// their mean by area, taken of light and weighted by coverage, so fine
    /// detail keeps its tone and a clear pixel's color counts for nothing. It
    /// is what the picture drawn that small on the canvas shows, and a copy of
    /// one pixel is the picture's mean color. A larger copy reads between the
    /// picture's pixel centers, as the picture drawn that large does. Neither
    /// sharpens, so a copy has no edge or tone the picture did not. The same
    /// size is the same pixels, in a picture of its own. A map of numbers
    /// stays one, its values averaged as values, and a picture that keeps more
    /// than eight bits a channel (a 16-bit file, colors outside sRGB, highlights)
    /// keeps it in the copy.
    ///
    /// Reads the CPU pixels, so it applies to a picture decoded from a file or
    /// authored pixel by pixel. A picture the GPU holds (a layer's `image`, a
    /// compute texture, a live feed) has no pixels here, the way its subscript
    /// reads `.clear`: it comes back as a blank of the requested size, and a
    /// note on stderr says so once. Read such a picture through its
    /// `snapshot()` first, which is a picture with pixels. The size asked for
    /// is held as a blank picture's is: its own while it has no more pixels
    /// than the largest texture, the same shape and smaller past that.
    func resized(width newWidth: Int, height newHeight: Int) -> Image {
        let (w, h) = Image.heldSize(of: "a resized picture", width: newWidth, height: newHeight)
        guard hasCPUPixels else {
            Image.noteHeldOnTheGPU("resized(width:height:)")
            return Image(width: w, height: h)
        }
        if holdsNumbers {
            // A map's bytes are its numbers in the layout a bitmap holds, and
            // the copy goes back through the door a map came in by.
            if let numbers = premultipliedPixels(),
               let bytes = Image.resampled(numbers, width: width, height: height, to: w, h, numbers: true),
               let map = try? Image(width: w, height: h, numbersRGBA: bytes) {
                return map
            }
        } else if holdsLight {
            if let light = resampledLight(width: w, height: h) {
                return Image(width: w, height: h, light: light, for: madeFor)
            }
        } else if let bytes = resampledBytes(width: w, height: h),
                  let copy = Image(width: w, height: h, ownStraightRGBA: bytes) {
            return copy.keepingKind(of: self)
        }
        return Image(width: w, height: h)
    }

    /// A copy of the `width` by `height` pixels starting at `x`, `y`, measured
    /// from the top-left corner. The companion to `resized(width:height:)`: that
    /// one changes how big a picture is, this one changes what is in it. Taking
    /// a shape out of a picture is what a square photograph needs before it can
    /// stand in for a wide one, and what cutting a picture into tiles is made
    /// of.
    ///
    /// What comes back is the part of that rectangle that is on the picture, so
    /// a crop that runs off an edge is smaller rather than empty, and starts
    /// where the picture does when it was asked to start before it. A rectangle
    /// that misses the picture altogether, or has no size, comes back as one
    /// clear pixel. Reads the CPU pixels, so a picture the GPU holds comes back
    /// blank at the size asked for, with a note on stderr once: read it through
    /// its `snapshot()` first.
    func cropped(x: Int, y: Int, width cropWidth: Int, height cropHeight: Int) -> Image {
        guard hasCPUPixels else {
            Image.noteHeldOnTheGPU("cropped(x:y:width:height:)")
            return Image(width: cropWidth, height: cropHeight)
        }
        let left = max(0, x), top = max(0, y)
        let right = Image.farEdge(from: x, length: cropWidth, limit: width)
        let bottom = Image.farEdge(from: y, length: cropHeight, limit: height)
        guard right > left, bottom > top else { return Image(width: 1, height: 1) }
        let part = CGRect(x: left, y: top, width: right - left, height: bottom - top)
        if let written = writtenDecodeCropped(to: part) { return written }
        if let light = editedLight {
            // Light made here is handed over as it is, row by row: read again
            // as a picture it would be held to what its output shows.
            var values: [Float16] = []
            values.reserveCapacity((right - left) * (bottom - top) * 4)
            for row in top ..< bottom { values += light[(row * width + left) * 4 ..< (row * width + right) * 4] }
            return Image(width: right - left, height: bottom - top, light: values, for: madeFor)
        }
        guard let piece = currentCGImage().cropping(to: part) else { return Image(width: 1, height: 1) }
        return Image(cgImage: piece, for: madeFor).keepingKind(of: self)
    }

    /// Where a span that starts at `start` and runs `length` ends, held to
    /// `limit`. The two are a caller's numbers and their sum can pass an `Int`,
    /// which only happens far past any picture.
    private static func farEdge(from start: Int, length: Int, limit: Int) -> Int {
        guard length > 0 else { return 0 }
        let (end, past) = start.addingReportingOverflow(length)
        return past ? limit : min(limit, end)
    }

    /// The largest centered rectangle of this picture with the given shape, as a
    /// copy. `aspect` is width over height, so `16.0 / 9` takes a wide slice out
    /// of a square and `1` takes a square out of anything. Nothing is scaled:
    /// the picture keeps its own pixels, and only what falls outside the shape
    /// is dropped. A shape that is no shape (zero, negative, not a number)
    /// drops nothing: the whole picture comes back, as a copy like any other.
    func cropped(toAspect aspect: Double) -> Image {
        guard aspect > 0, aspect.isFinite else {
            return cropped(x: 0, y: 0, width: width, height: height)
        }
        let full = Double(width) / Double(height)
        let w = full > aspect ? max(1, Int((Double(height) * aspect).rounded())) : width
        let h = full > aspect ? height : max(1, Int((Double(width) / aspect).rounded()))
        return cropped(x: (width - w) / 2, y: (height - h) / 2, width: w, height: h)
    }
}
