import CoreGraphics
import Foundation
import Metal
@testable import Ollin
import Testing

/// What a picture does at the edges of what it can be: a crop that runs off
/// the picture, a size no texture holds, a size no memory holds. None of them
/// stops the sketch, and each returns what its page says it does.
@Suite
struct ImageBoundsTests {

    /// A picture whose every pixel names its own place: red is the column,
    /// green the row.
    private func placed(_ width: Int, _ height: Int) -> Image {
        let image = Image(width: width, height: height)
        for y in 0 ..< height {
            for x in 0 ..< width {
                image[x, y] = Color(red: Double(x) / 255, green: Double(y) / 255, blue: 1)
            }
        }
        return image
    }

    private func column(_ color: Color) -> Int { Int((color.red * 255).rounded()) }
    private func row(_ color: Color) -> Int { Int((color.green * 255).rounded()) }

    // MARK: Cropping

    /// A crop that starts left of the picture keeps the part that is on it:
    /// three of its five columns are off the edge, so two come back, and they
    /// are the picture's first two.
    @Test func cropStartingOffTheNearEdgeKeepsThePartOnThePicture() {
        let source = placed(10, 8)
        let piece = source.cropped(x: -3, y: 0, width: 5, height: 4)
        #expect(piece.width == 2)
        #expect(piece.height == 4)
        #expect(column(piece[0, 0]) == 0)
        #expect(column(piece[1, 3]) == 1)
        #expect(row(piece[1, 3]) == 3)

        let above = source.cropped(x: 2, y: -6, width: 3, height: 8)
        #expect(above.width == 3)
        #expect(above.height == 2)
        #expect(column(above[0, 0]) == 2)
        #expect(row(above[0, 1]) == 1)
    }

    /// A crop that runs off the far edge comes back smaller, from where it was
    /// asked to start.
    @Test func cropRunningOffTheFarEdgeComesBackSmaller() {
        let piece = placed(10, 8).cropped(x: 8, y: 6, width: 5, height: 5)
        #expect(piece.width == 2)
        #expect(piece.height == 2)
        #expect(column(piece[0, 0]) == 8)
        #expect(row(piece[1, 1]) == 7)
    }

    /// A crop that misses the picture altogether, or has no size, is one clear
    /// pixel: the smallest picture there is, holding nothing.
    @Test func cropThatMissesThePictureIsOneClearPixel() {
        let source = placed(10, 8)
        let misses = [
            source.cropped(x: -30, y: 0, width: 5, height: 4),
            source.cropped(x: 55, y: 0, width: 5, height: 4),
            source.cropped(x: 0, y: 8, width: 5, height: 4),
            source.cropped(x: 2, y: 2, width: 0, height: 4),
            source.cropped(x: 2, y: 2, width: 4, height: -3),
        ]
        for piece in misses {
            #expect(piece.width == 1)
            #expect(piece.height == 1)
            #expect(piece[0, 0].alpha == 0)
        }
    }

    /// Numbers past anything a picture holds are an ordinary miss or an
    /// ordinary clamp, never an overflow.
    @Test func cropWithNumbersPastAnyPictureDoesNotOverflow() {
        let source = placed(10, 8)
        let far = source.cropped(x: Int.max - 1, y: 0, width: Int.max, height: 4)
        #expect(far.width == 1)
        #expect(far[0, 0].alpha == 0)
        let whole = source.cropped(x: Int.min, y: Int.min, width: Int.max, height: Int.max)
        #expect(whole.width == 1)
        let rest = source.cropped(x: 4, y: 3, width: Int.max, height: Int.max)
        #expect(rest.width == 6)
        #expect(rest.height == 5)
        #expect(column(rest[0, 0]) == 4)
    }

    /// `cropped(toAspect:)` hands back a copy whatever it is asked: a shape that
    /// is no shape (zero, negative, not a number) returns the whole picture as a
    /// new one, so a write to the result never reaches the original.
    @Test func cropToAspectAlwaysReturnsACopy() {
        let source = placed(10, 8)
        for aspect in [0, -2, Double.nan, Double.infinity] {
            let copy = source.cropped(toAspect: aspect)
            #expect(copy !== source)
            #expect(copy.width == 10)
            #expect(copy.height == 8)
            copy[0, 0] = .black
            #expect(source[0, 0].blue == 1)
        }
        let square = source.cropped(toAspect: 1)
        #expect(square.width == 8)
        #expect(square.height == 8)
        #expect(column(square[0, 0]) == 1)
    }

    // MARK: Sizes

    /// Bytes that cannot be the size named are refused, and the arithmetic that
    /// finds that out cannot overflow. Bytes that are the size named are a
    /// picture at any size: they already exist, so nothing here sets memory
    /// aside for a number.
    @Test func bytesForAnImpossibleSizeAreRefused() throws {
        #expect(throws: FileError.self) { try Image(width: Int.max, height: 2, premultipliedRGBA: []) }
        #expect(throws: FileError.self) {
            try Image(width: Int.max / 2, height: Int.max / 2, premultipliedRGBA: [0, 0, 0, 0])
        }
        #expect(throws: FileError.self) { try Image(width: 0, height: 4, premultipliedRGBA: []) }
        _ = try Image(width: 2, height: 1, premultipliedRGBA: [UInt8](repeating: 255, count: 8))
        let wide = try Image(width: 40_000, height: 1, premultipliedRGBA: [UInt8](repeating: 0, count: 160_000))
        #expect(wide.width == 40_000)
    }

    /// Bytes that are not the picture named are refused the way a file that is
    /// not a picture is: by a thrown `FileError` with no path, whose sentence
    /// names the count the size needs and the count that arrived.
    @Test func bytesOfTheWrongCountSayBothCounts() {
        do {
            _ = try Image(width: 20, height: 20, premultipliedRGBA: [UInt8](repeating: 0, count: 1000))
            Issue.record("a thousand bytes were taken as a 20 by 20 picture")
        } catch let error as FileError {
            #expect(error.kind == .unreadable)
            #expect(error.path == nil)
            #expect(error.problem.contains("1600") && error.problem.contains("1000"))
        } catch {
            Issue.record("threw \(error), not a FileError")
        }
    }

    /// The count of a picture's bytes is checked arithmetic: a product past an
    /// `Int`, at either multiply, is no count.
    @Test func aByteCountPastAnIntIsNoCount() {
        #expect(Image.byteCount(width: 3, height: 5) == 60)
        #expect(Image.byteCount(width: 0, height: 5) == nil)
        #expect(Image.byteCount(width: 5, height: -1) == nil)
        #expect(Image.byteCount(width: Int.max, height: 2) == nil)
        #expect(Image.byteCount(width: Int.max / 4 + 1, height: 1) == nil)
        #expect(Image.byteCount(width: Int.max / 4, height: 1) == Int.max / 4 * 4)
    }

    /// The size a picture reaches the GPU at is its own while it fits, and the
    /// largest of its shape that fits when it does not, never a side of zero.
    @Test func theUploadSizeFitsATexture() {
        let limit = Image.maxSide
        func fitted(_ width: Int, _ height: Int) -> [Int] {
            let size = Image.uploadSize(width: width, height: height)
            return [size.width, size.height]
        }
        #expect(fitted(100, 50) == [100, 50])
        #expect(fitted(limit, limit) == [limit, limit])
        #expect(fitted(limit + 1, 4) == [limit, 4])
        #expect(fitted(limit * 2, 2) == [limit, 1])
        #expect(fitted(1, 100_000) == [1, limit])
        #expect(fitted(Int.max, Int.max) == [limit, limit])
        #expect(fitted(Int.max, 1) == [limit, 1])
    }

    /// A region of a picture is a sketch's arithmetic: one far past the
    /// picture is held to it, and one that is not a number covers nothing.
    @Test func aRegionPastAnyPictureIsHeldToIt() {
        let source = placed(10, 8)
        func span(_ region: Rectangle) -> [Int]? {
            source.pixelSpan(of: region).map { [$0.x0, $0.y0, $0.x1, $0.y1] }
        }
        #expect(span(Rectangle(x: 0, y: 0, width: 1e30, height: 1)) == [0, 0, 10, 1])
        #expect(span(Rectangle(x: -1e30, y: -5, width: 2e30, height: 100)) == [0, 0, 10, 8])
        #expect(span(Rectangle(x: 4, y: 3, width: .infinity, height: .infinity)) == [4, 3, 10, 8])
        #expect(source.pixelSpan(of: Rectangle(x: .nan, y: 0, width: 4, height: 4)) == nil)
        #expect(source.pixelSpan(of: Rectangle(x: 0, y: 0, width: .nan, height: 4)) == nil)
        #expect(source.pixelSpan(of: Rectangle(x: -.infinity, y: 0, width: .infinity, height: 4)) == nil)
        #expect(source.averageColor(in: Rectangle(x: 0, y: 0, width: 1e30, height: 1)).blue > 0.99)
    }

    // MARK: A picture wider than a texture

    /// A decoded picture one pixel wider than the largest texture still draws:
    /// the GPU holds a copy that fits, and the picture keeps its own size, so a
    /// box and a part of it mean what they meant.
    @Test(.enabled(if: Snapshot.hasMetal)) @MainActor
    func aPictureWiderThanATextureStillDraws() throws {
        let sketch = WideStripSketch()
        let rendered = Image(cgImage: try OllinApp.image(of: sketch))
        #expect(sketch.strip.width == Image.maxSide + 1)
        // The left half of the strip is red and the right half blue.
        #expect(rendered[16, 16].red > 0.9)
        #expect(rendered[16, 16].blue < 0.1)
        #expect(rendered[48, 16].blue > 0.9)
        #expect(rendered[48, 16].red < 0.1)
        // The part drawn below is the strip's last quarter: all blue.
        #expect(rendered[16, 48].blue > 0.9)
        #expect(rendered[16, 48].red < 0.1)
    }

    /// The same picture after its left quarter is painted green, which uploads
    /// from the edited buffer: that route fits the texture too, and it is the
    /// edit that is drawn, not the picture as it was decoded.
    @Test(.enabled(if: Snapshot.hasMetal)) @MainActor
    func anEditedPictureWiderThanATextureDrawsItsEdit() throws {
        let sketch = WideStripSketch()
        sketch.route = .edited
        let rendered = Image(cgImage: try OllinApp.image(of: sketch))
        #expect(rendered[8, 16].green > 0.9)
        #expect(rendered[8, 16].red < 0.1)
        #expect(rendered[24, 16].red > 0.9)
        #expect(rendered[24, 16].green < 0.1)
        #expect(rendered[48, 16].blue > 0.9)
    }

    /// And the same pixels handed over as bytes, which a picture may be at any
    /// size.
    @Test(.enabled(if: Snapshot.hasMetal)) @MainActor
    func bytesWiderThanATextureStillDraw() throws {
        let sketch = WideStripSketch()
        sketch.route = .bytes
        let rendered = Image(cgImage: try OllinApp.image(of: sketch))
        #expect(sketch.strip.width == Image.maxSide + 1)
        #expect(rendered[16, 16].red > 0.9)
        #expect(rendered[48, 16].blue > 0.9)
        #expect(rendered[16, 48].blue > 0.9)
    }

    /// Both textures of such a picture, the color one and the data one, are
    /// the fitted size exactly, before and after an edit.
    @Test(.enabled(if: Snapshot.hasMetal))
    func bothTexturesOfAWidePictureAreTheFittedSize() throws {
        let device = try #require(MTLCreateSystemDefaultDevice())
        for edited in [false, true] {
            let strip = WideStrip.decoded()
            if edited { strip[0, 0] = .green }
            let color = try #require(strip.texture(for: device))
            let data = try #require(strip.linearTexture(for: device))
            #expect(color.width == Image.maxSide)
            #expect(color.height == 4)
            #expect(data.width == Image.maxSide)
            #expect(data.height == 4)
        }
    }

    // MARK: Other files that become textures

    /// An environment map wider than the largest texture is read at the size
    /// that fits one, so its upload has a texture to go into.
    @Test func anEnvironmentMapWiderThanATextureIsFitted() throws {
        let map = try #require(WideStrip.decoded().cgImage.copy())
        let bytes = try #require(MetalRenderer.processEquirect(map))
        #expect(bytes.width == Image.maxSide)
        #expect(bytes.height == 4)
        #expect(bytes.data.count == Image.maxSide * 4 * 8)
    }

    /// The soft proof of a picture larger than a texture reads every pixel of
    /// it, and its mask is the picture's own size.
    @Test func theGamutMaskOfAWidePictureIsItsOwnSize() {
        let strip = WideStrip.decoded()
        let proof = SoftProof(.genericCMYK)
        let mask = strip.gamutMask(proof)
        #expect(mask.width == strip.width || mask.width == Image.maxSide)
        let fraction = strip.outOfGamutFraction(proof)
        #expect(fraction >= 0)
        #expect(fraction <= 1)
    }
}

/// The strip the tests here share: one pixel wider than the largest texture,
/// red on its left half and blue on its right.
private enum WideStrip {
    static let width = Image.maxSide + 1, height = 4

    static func bytes() -> [UInt8] {
        var bytes = [UInt8](repeating: 255, count: width * height * 4)
        for y in 0 ..< height {
            for x in 0 ..< width {
                let i = (y * width + x) * 4
                let left = x < width / 2
                bytes[i] = left ? 255 : 0
                bytes[i + 1] = 0
                bytes[i + 2] = left ? 0 : 255
            }
        }
        return bytes
    }

    static func decoded() -> Image {
        let provider = CGDataProvider(data: Data(bytes()) as CFData)!
        let cgImage = CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
                              bytesPerRow: width * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                              bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
                              provider: provider, decode: nil, shouldInterpolate: false,
                              intent: .defaultIntent)!
        return Image(cgImage: cgImage)
    }
}

/// Draws a strip one pixel wider than the largest texture, red on its left
/// half and blue on its right, into the top of the canvas, and its last
/// quarter into the bottom.
private final class WideStripSketch: Sketch {
    /// How the strip's pixels reach the picture, and so which upload it takes.
    enum Route { case decoded, edited, bytes }
    var route = Route.decoded
    override var canvasSize: CanvasSize { .square(64) }

    private(set) lazy var strip: Image = {
        switch route {
        case .decoded:
            return WideStrip.decoded()
        case .bytes:
            return try! Image(width: WideStrip.width, height: WideStrip.height, premultipliedRGBA: WideStrip.bytes())
        case .edited:
            let strip = WideStrip.decoded()
            for y in 0 ..< strip.height {
                for x in 0 ..< strip.width / 4 { strip[x, y] = .green }
            }
            return strip
        }
    }()

    override func draw() {
        background(.black)
        drawImage(strip, 0, 0, 64, 32)
        let quarter = Double(strip.width) / 4
        drawImage(strip, 0, 32, 64, 32, Double(strip.width) - quarter, 0, quarter, 4)
    }
}
