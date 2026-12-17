import Foundation
import CoreGraphics
import ImageIO
import Metal
import os

#if canImport(UniformTypeIdentifiers)
import UniformTypeIdentifiers
#endif

/// A loaded raster image — the typed value behind `drawImage`.
///
/// An `Image` decodes its pixels on the CPU (via ImageIO) at load time and holds
/// a `CGImage`; the GPU texture is built lazily the first time the renderer draws
/// it and then cached on the instance, so loading needs no Metal device and the
/// upload happens once. Hold the `Image` (in a property, typically loaded in
/// `setup()`) for as long as you draw it — when it's released, its texture goes
/// with it.
///
/// A reference type on purpose: it owns a GPU resource and is identified by who
/// holds it, not by value.
///
/// ```swift
/// final class Photo: Sketch {
///     var photo: Image?
///     override func setup() { photo = try? loadImage("/path/to/photo.jpg") }
///     override func draw() {
///         background(.black)
///         if let photo { drawImage(photo, 0, 0, width, height) }
///     }
/// }
/// ```
///
/// An `Image` is **main-thread-affine**: its texture and pixel caches realize
/// lazily on first use, so don't touch the same instance from two threads at once
/// (e.g. don't hand one to a `Task.detached` and read its pixels or draw it while
/// the main draw loop also uses it). Building an image off the main thread and then
/// handing it to the sketch to use on the main thread (as video and the Vision
/// trackers do) is fine; concurrent use of a single instance is not.
public final class Image {

    /// Pixel width of the decoded image.
    public let width: Int
    /// Pixel height of the decoded image.
    public let height: Int

    /// The pixel dimensions as a `Vector2`, ready for the geometry helpers
    /// (`Rectangle(fitting: image.size, in: bounds)` letterboxes an image).
    public var size: Vector2 { Vector2(Double(width), Double(height)) }

    /// The largest side, in pixels, of a texture the GPU holds: 16,384. A
    /// picture can be longer than this on a side (a wide file, a blank strip of
    /// 40,000 by 2): it keeps its own size and is drawn through a smaller copy
    /// that fits. A blank or a resized picture with more pixels than a texture
    /// of this side squared is made smaller, in the shape asked for, with its
    /// longer side this long.
    public static let maxSide = 16_384

    /// The decoded source. The texture is built from this on first draw; also the
    /// interop seam for frameworks that take a `CGImage` (Core Image, Vision, …).
    /// This is the original decode — pixel edits made through the `[x, y]`
    /// subscript aren't reflected here.
    public let cgImage: CGImage

    /// The GPU texture, built once on first draw and cached. Paired with the
    /// device it was made on so a different device (rare) rebuilds rather than
    /// handing back a foreign texture.
    private var cachedTexture: MTLTexture?
    private var cachedDeviceID: ObjectIdentifier?
    // The linear (data) twin of the cache above, for images sampled as *values*
    // rather than colors: a normal map's numbers must reach the shader raw, with
    // no sRGB decode on read. Kept separate so one image can serve both reads.
    private var cachedLinearTexture: MTLTexture?
    private var cachedLinearDeviceID: ObjectIdentifier?
    /// The build of each cached texture's smaller levels while it may still be
    /// running: one committed on a reader's own queue and not waited for (see
    /// `settle`). `nil` once it is known done, and for a texture of one level.
    private var colorLevels: PendingLevels?
    private var dataLevels: PendingLevels?
    /// Whether a reader asked for the smaller levels of the texture a pixel
    /// write last let go: a picture written every frame and drawn small every
    /// frame then gets them with its upload, without first being made with one
    /// level. It is what was asked for that is remembered, never what was
    /// made, so a picture drawn small once and then only at its own size goes
    /// back to one level after its next write.
    private var readsSmall = (color: false, data: false)
    /// Whether a reader has asked for the smaller levels of the texture now
    /// cached, of each kind.
    private var askedSmall = (color: false, data: false)

    /// A live, externally-owned texture this image wraps directly (see
    /// `init(texture:)`). When set, the image *is* this texture: `texture(for:)`
    /// hands it back as-is and the CPU pixel paths are inert. Used to draw a GPU
    /// frame that changes every frame (a Syphon feed; later an effects layer)
    /// through `drawImage` without a CPU round-trip.
    private var externalTexture: MTLTexture?

    /// A GPU-resident `ComputeTexture` this image wraps. Unlike `externalTexture`
    /// (a concrete `MTLTexture`), this resolves the live texture *lazily at draw
    /// time* — the compute texture may not be realized when the `Image` is built, and
    /// its contents change every frame — so `drawImage(sim.image)` always composites
    /// the latest kernel write. CPU pixel paths are inert, as for `externalTexture`.
    private var computeTextureSource: ComputeTextureBindable?

    /// A `RenderTarget` (effects layer) this image wraps. Resolved lazily at draw
    /// time (the target's texture is filled by the renderer earlier in the same
    /// frame, before any draw that samples it), so `drawImage(layer.image)` always
    /// composites what was drawn into the layer this frame. CPU pixel paths are inert.
    private var renderTargetSource: RenderTarget?
    /// The layer this image draws, when it is a layer's `image` rather than a
    /// picture: what the web recorder writes down in place of pixels.
    var layerTarget: RenderTarget? { renderTargetSource }

    /// Whether this image is a layer's (or a filtered layer's) picture, which the
    /// renderer fills during the frame rather than holding ahead of it.
    var isLayer: Bool { renderTargetSource != nil }

    /// The texture this image shows that a kernel may have written: a compute
    /// texture, or a live texture the sketch wrapped that a shader can write,
    /// which a kernel of its own can be handed. It is what a dispatch that
    /// reads the image shares with the dispatch that wrote it; a layer, a
    /// decoded picture, or a live texture that is only read (a video feed)
    /// has none, and two steps that read one of those are in no order.
    var computeStorage: AnyObject? {
        if let computeTextureSource { return computeTextureSource }
        guard let externalTexture, externalTexture.usage.contains(.shaderWrite) else { return nil }
        return externalTexture
    }

    /// Whether this image and `other` show one picture: the same image, or two
    /// values that wrap one layer, one compute texture, or one live texture. A
    /// layer's `image` is a new value each time it is read, so a reader that
    /// asks whether its picture changed asks this rather than identity, and so
    /// does a run of draws that share a draw call, since such values draw from
    /// one texture. Two decoded pictures of equal pixels are still two pictures.
    func isSamePicture(as other: Image) -> Bool {
        if self === other { return true }
        if let mine = renderTargetSource, let theirs = other.renderTargetSource { return mine === theirs }
        if let mine = computeTextureSource, let theirs = other.computeTextureSource { return mine === theirs }
        if let mine = externalTexture, let theirs = other.externalTexture { return mine === theirs }
        return false
    }

    /// Whether this image has a CPU pixel buffer to read and write. A GPU-backed
    /// image (a live texture, a compute texture, an effects layer) has none: the
    /// pixel `subscript` reads `.clear` and writes are dropped. Pixel-reading
    /// transforms check this and bail rather than returning a blank result.
    var hasCPUPixels: Bool {
        externalTexture == nil && computeTextureSource == nil && renderTargetSource == nil
    }

    /// Draw a texture-backed image with its rows flipped (V coordinate inverted).
    /// Syphon textures follow the GL/Syphon bottom-left origin convention, the
    /// opposite of Ollin's top-left image space, so a consumed feed sets this to
    /// land upright. Honored by `Drawer.drawImage`; ignored for CPU-decoded images.
    private(set) var flipsVertically = false

    /// CPU pixel buffer for `subscript` get/set, materialized lazily on first
    /// pixel access: RGBA8, straight (each color beside its coverage, neither
    /// multiplied into the other), row-major, top-left origin. See
    /// `ImageStorage.swift` for the layouts and why a texture's differs. Only
    /// `materializePixels()` hands it out as straight bytes; everything else
    /// that touches it asks `bufferIsPremultiplied` first.
    private var pixelBytes: [UInt8]?
    /// Whether `pixelBytes` still holds the bytes `init(width:height:premultipliedRGBA:)`
    /// was handed, each value multiplied by its coverage, with nothing having
    /// read a pixel yet. A picture made that way every frame and only drawn
    /// goes from those bytes to its texture in one pass; the first read of a
    /// pixel straightens the buffer, once, and clears this.
    private var bufferIsPremultiplied = false
    /// Whether this picture is a map of numbers, which a tracker publishes
    /// (a depth map, a heat map, a matte): each pixel is its value in all four
    /// channels, as a bitmap would hold white at that coverage. Its color
    /// texture takes those bytes as they are, like its data texture, so every
    /// reader finds the number: drawn, one half is the middle gray at half
    /// coverage, and a depth scene, a mask, or a layer effect it is drawn into
    /// reads one half. Weighing it as a picture of white would hand each of
    /// them the light of that coverage instead, 0.74 where the map says 0.5.
    /// A copy made by `resized` or `cropped` stays a map.
    private(set) var holdsNumbers = false
    /// Whether every pixel of `pixelBytes` is opaque, when that is known: an
    /// opaque buffer is a texture's bytes as it stands. `nil` until something
    /// looks; a translucent write settles it, and an opaque one never unsettles
    /// it, so the buffer may be called translucent after its last such pixel
    /// was painted over, which costs a pass and changes no byte.
    private var bufferIsOpaque: Bool?
    /// Set once a pixel is written (or for a blank image authored here): the GPU
    /// texture then builds from `pixelBytes` rather than the original `cgImage`,
    /// so edits show on the next `drawImage`.
    private var pixelsModified = false
    /// The frame that has drawn the pixels as they are (`Drawer.frameTag`), whose
    /// drawer it is, and which of its runs could hold the draws. A write during
    /// that frame leaves its draws a copy of what they were given
    /// (`leaveToDraws()`). The frame is zero when nothing has drawn them, which
    /// is what every write after the first in a row finds.
    private var drawn = DrawnIn()
    /// The same for a frame still open around that one: a sketch that renders
    /// another inside its own `draw()`, and gives both this picture.
    private var drawnOutside: [DrawnIn] = []
    private struct DrawnIn {
        var frame = 0
        weak var drawer: Drawer?
        var runs = 0 ... 0
        var rebuilds = 0
        /// Whether the frame is still being drawn, so that its draws are waiting.
        var isOpen: Bool { drawer.map { $0.isFrameOpen && $0.frameTag == frame } ?? false }
    }
    /// Counts the pixel writes, so a reader that carries the picture somewhere
    /// (the web recorder) can tell an edited image from the one it already
    /// holds without comparing the bytes.
    private(set) var pixelGeneration = 0

    /// The file this image was decoded from, when a browser decodes it to the
    /// same pixels: what the web recorder carries in place of a re-encode. A
    /// file that had to be turned upright, or whose colors are not sRGB's, is
    /// not named here, since a page reads a file's numbers and nothing else.
    private(set) var sourceURL: URL?

    /// Whether the picture is all of a JPEG or a HEIC file: a photograph, whose
    /// pixels the file holds only nearly, so a copy of it may too.
    private var comesFromLossyFile = false

    /// Whether the picture came as a `CGImage`, and so from a file or whatever
    /// made that, rather than from pixels handed over or written here.
    private var isDecode = false

    /// What the picture was read for, or made for: what a sketch with this
    /// `colorOutput` can show is what it keeps (see `ImageLight.swift`).
    private(set) var madeFor = ColorOutput.standard
    /// Whether the picture is held as light at sixteen bits a channel, since it
    /// holds more than an 8-bit sRGB picture can. Its pixels are then
    /// `lightPixels`, its texture is those values, and `pixelBytes` is only an
    /// 8-bit reading of them kept for the transforms that work on bytes.
    private(set) var holdsLight = false
    /// The pixels of a picture held as light, made from the decode on the first
    /// pixel read or write: light times coverage, four half floats a pixel.
    private var lightPixels: [Float16]?

    /// Wrap an already-decoded `CGImage`. One with more than eight bits a
    /// channel keeps them; its colors are read as sRGB.
    public convenience init(cgImage: CGImage) {
        self.init(cgImage: cgImage, for: .standard)
    }

    /// Wrap an already-decoded `CGImage`, keeping what a sketch whose
    /// `colorOutput` is `output` can show: colors outside sRGB for `.wide`,
    /// and highlights brighter than white too for `.extended`.
    public init(cgImage: CGImage, for output: ColorOutput) {
        self.cgImage = cgImage
        self.width = cgImage.width
        self.height = cgImage.height
        self.madeFor = output
        self.holdsLight = Image.holdsMore(cgImage, for: output)
        self.isDecode = true
    }

    /// The picture `other` is now, for the draws that were given it as it is: the
    /// same pixels, shared until one of the two is written, and the textures
    /// already made of them. Everything a picture holds is carried over, so a
    /// stored property added to `Image` is added here.
    private init(asDrawn other: Image) {
        cgImage = other.cgImage
        width = other.width
        height = other.height
        cachedTexture = other.cachedTexture
        cachedDeviceID = other.cachedDeviceID
        cachedLinearTexture = other.cachedLinearTexture
        cachedLinearDeviceID = other.cachedLinearDeviceID
        cachedLinearReading = other.cachedLinearReading
        cachedNumbers = other.cachedNumbers
        colorLevels = other.colorLevels
        dataLevels = other.dataLevels
        readsSmall = other.readsSmall
        askedSmall = other.askedSmall
        flipsVertically = other.flipsVertically
        pixelBytes = other.pixelBytes
        bufferIsPremultiplied = other.bufferIsPremultiplied
        bufferIsOpaque = other.bufferIsOpaque
        holdsNumbers = other.holdsNumbers
        pixelsModified = other.pixelsModified
        writtenPixels = other.writtenPixels
        pixelGeneration = other.pixelGeneration
        sourceURL = other.sourceURL
        comesFromLossyFile = other.comesFromLossyFile
        isDecode = other.isDecode
        madeFor = other.madeFor
        holdsLight = other.holdsLight
        lightPixels = other.lightPixels
    }

    /// A picture of these pixels that no later write reaches.
    func keptAsDrawn() -> Image { Image(asDrawn: self) }

    /// Say that the frame `drawer` has open draws the pixels as they are now. A
    /// live texture, a compute texture, and a layer have none to keep: each shows
    /// what it holds when the frame is rendered.
    func noteDrawn(in drawer: Drawer) {
        // The draw is in the run now open or in the next one.
        let run = drawer.batches.count
        if drawn.frame == drawer.frameTag {
            if run > drawn.runs.upperBound { drawn.runs = drawn.runs.lowerBound ... run }
            return
        }
        guard hasCPUPixels else { return }
        if drawn.isOpen { drawnOutside = drawnOutside.filter(\.isOpen) + [drawn] }
        drawn = DrawnIn(frame: drawer.frameTag, drawer: drawer, runs: max(0, run - 1) ... run,
                        rebuilds: drawer.batchRebuilds)
    }

    /// Before a pixel is written: a draw this frame has already made of the
    /// picture keeps the pixels it was given. A picture written off the main
    /// thread is written while the frame is being recorded, or after it, with no
    /// telling which, so it is left as it is.
    private func leaveToDraws() {
        let waiting = drawnOutside + [drawn]
        drawn = DrawnIn()
        drawnOutside = []
        guard Thread.isMainThread else { return }
        for draws in waiting where draws.isOpen {
            draws.drawer?.keepPixels(of: self, in: draws.runs, rebuilds: draws.rebuilds)
        }
    }

    /// Wrap a live Metal `texture` so it can be drawn with `drawImage` — for a GPU
    /// frame that's produced fresh each frame (a Syphon feed; later an effects
    /// layer) and composited like any other image, following the transform stack and
    /// `tint`. The texture is used as-is by the renderer (no upload, no copy), so
    /// it must live on the same Metal device the sketch renders on (true on a
    /// single-GPU Mac). The CPU paths — pixel `subscript`, `cgImage`,
    /// `currentCGImage()` — aren't meaningful for a live texture and are inert
    /// (reads return `.clear`; `cgImage` is a 1×1 placeholder).
    ///
    /// Set `flippedVertically` for a texture that follows the GL/Syphon bottom-left
    /// origin convention (a consumed Syphon feed), so it draws upright in Ollin's
    /// top-left space. Leave it `false` for a texture already in Ollin's
    /// orientation (e.g. one Ollin rendered itself).
    public init(texture: MTLTexture, flippedVertically: Bool = false) {
        self.externalTexture = texture
        self.flipsVertically = flippedVertically
        self.width = texture.width
        self.height = texture.height
        self.cgImage = Image.placeholderCGImage
    }

    /// Wrap a `ComputeTexture` so a kernel's output draws through `drawImage` like
    /// any other image. The texture is resolved lazily each frame (see
    /// `computeTextureSource`), so the same `Image` always reflects the latest GPU
    /// contents. Built by `ComputeTexture.image`; CPU pixel paths are inert.
    init(computeTexture source: ComputeTextureBindable) {
        self.computeTextureSource = source
        self.width = source.width
        self.height = source.height
        self.cgImage = Image.placeholderCGImage
    }

    /// Wrap a `RenderTarget` so an effects layer draws through `drawImage` like any
    /// other image, resolved lazily each frame (see `renderTargetSource`). Built by
    /// `RenderTarget.image`; CPU pixel paths are inert.
    init(renderTarget: RenderTarget) {
        self.renderTargetSource = renderTarget
        self.width = renderTarget.width
        self.height = renderTarget.height
        self.cgImage = Image.placeholderCGImage
    }

    /// A 1×1 transparent `CGImage`, the `cgImage` stand-in for a texture-backed
    /// image (which has no CPU-side decode).
    private static let placeholderCGImage: CGImage =
        CGImage(width: 1, height: 1, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: 4,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                provider: CGDataProvider(data: Data([0, 0, 0, 0]) as CFData)!,
                decode: nil, shouldInterpolate: false, intent: .defaultIntent)!

    /// Create a blank `width`×`height` image filled with `color` (transparent by
    /// default), ready to author pixel by pixel via `image[x, y] = …`. The way to
    /// build an image from scratch: make it here, write its pixels, then
    /// `drawImage` it. The picture is the size asked for while it has no more
    /// pixels than the largest texture, `maxSide` by `maxSide`, whatever its
    /// sides: one wider than a texture is drawn through a copy that fits, as a
    /// wide file is. Past that many pixels it keeps its shape and is smaller,
    /// its longer side `maxSide`, said once on stderr. A side of zero or less
    /// is one pixel.
    public init(width: Int, height: Int, color: Color = .clear) {
        let (w, h) = Image.heldSize(of: "a picture", width: width, height: height)
        self.width = w
        self.height = h
        let (r, g, b, a) = Image.straightBytes(color)
        var buffer = [UInt8](repeating: 0, count: w * h * 4)
        var i = 0
        while i < buffer.count {
            buffer[i] = r; buffer[i + 1] = g; buffer[i + 2] = b; buffer[i + 3] = a
            i += 4
        }
        self.cgImage = Image.makeCGImage(buffer, width: w, height: h)
            ?? CGImage(width: 1, height: 1, bitsPerComponent: 8, bitsPerPixel: 32,
                       bytesPerRow: 4, space: CGColorSpaceCreateDeviceRGB(),
                       bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                       provider: CGDataProvider(data: Data([0, 0, 0, 0]) as CFData)!,
                       decode: nil, shouldInterpolate: false, intent: .defaultIntent)!
        self.pixelBytes = buffer
        self.bufferIsOpaque = a == 255
        self.pixelsModified = true
    }

    /// Create a blank `width`×`height` image that keeps what a sketch whose
    /// `colorOutput` is `output` can show: a color outside sRGB written to it
    /// for `.wide` or `.extended` is held and drawn as it was written, where
    /// `init(width:height:color:)` holds each pixel at eight bits in sRGB. It
    /// takes twice the memory. For `.standard` the two are the same.
    public convenience init(width: Int, height: Int, color: Color = .clear, for output: ColorOutput) {
        guard output != .standard else {
            self.init(width: width, height: height, color: color)
            return
        }
        let (w, h) = Image.heldSize(of: "a picture", width: width, height: height)
        let light = Image.light(of: color, for: output)
        var values = [Float16](repeating: 0, count: w * h * 4)
        if light != .zero {
            for i in stride(from: 0, to: values.count, by: 4) {
                values[i] = light.x; values[i + 1] = light.y; values[i + 2] = light.z; values[i + 3] = light.w
            }
        }
        self.init(width: w, height: h, light: values, for: output)
    }

    /// A picture of light the framework made itself: a copy at another size, a
    /// part of a picture, a blank one. Like `init(width:height:ownStraightRGBA:)`
    /// it has its pixels whether or not the system will wrap them.
    init(width: Int, height: Int, light values: [Float16], for output: ColorOutput) {
        self.cgImage = Image.makeCGImage(light: values, width: width, height: height) ?? Image.placeholderCGImage
        self.width = width
        self.height = height
        self.madeFor = output
        self.holdsLight = true
        self.lightPixels = values
        self.pixelsModified = true
    }

    /// Wrap raw pixels: `bytes` is `width × height × 4` RGBA8, straight, rows
    /// from the top-left. Each pixel is its color as the sRGB curve encodes
    /// it and then its coverage, neither multiplied into the other: what a
    /// PNG stores, and the layout the pixel `subscript` reads and writes. The
    /// image takes the buffer as its own pixels with no decode and no
    /// conversion, so this is the fast lane for pixels produced in bulk by
    /// other code, and it loses nothing at low coverage.
    ///
    /// Throws a `FileError` of kind `unreadable`, with no path, when the bytes
    /// are not a picture of that size: a side of zero or less, or a count that
    /// is not `width × height × 4`. The sentence names both numbers. The bytes
    /// are already there, so a side may be past `maxSide`: such a picture keeps
    /// its size and is drawn through a copy that fits a texture, as a large
    /// file is.
    public init(width: Int, height: Int, straightRGBA bytes: [UInt8]) throws {
        self.cgImage = try Image.wrapped(bytes, width: width, height: height, premultiplied: false)
        self.width = width
        self.height = height
        self.pixelBytes = bytes
        self.pixelsModified = true
    }

    /// Wrap raw pixels that are premultiplied the way a bitmap context holds
    /// them: `bytes` is `width × height × 4` RGBA8, each color value already
    /// multiplied by its coverage, rows from the top-left. The image takes the
    /// buffer as it is, so a picture made this way every frame and only drawn
    /// pays nothing here. Its coverage is divided back out the first time a
    /// pixel is read, since the picture keeps straight color, and eight
    /// premultiplied bits name that color coarsely at low coverage (to a step
    /// or two of `1/255` at half coverage, to several at a tenth). A color byte
    /// above its coverage byte is no bitmap's: it is read as full color at
    /// that coverage. Bytes that are straight already go to
    /// `init(width:height:straightRGBA:)`, which loses nothing.
    ///
    /// Throws as `init(width:height:straightRGBA:)` does.
    public init(width: Int, height: Int, premultipliedRGBA bytes: [UInt8]) throws {
        self.cgImage = try Image.wrapped(bytes, width: width, height: height, premultiplied: true)
        self.width = width
        self.height = height
        self.pixelBytes = bytes
        self.bufferIsPremultiplied = true
        self.pixelsModified = true
    }

    /// Wrap a map of numbers: `bytes` is `width × height × 4` RGBA8 with each
    /// pixel's value in all four channels, the layout a bitmap holds white at
    /// that coverage in. See `holdsNumbers` for what sets such a picture apart.
    /// The door of the trackers' maps (`SegmentationImages.matteImage`).
    init(width: Int, height: Int, numbersRGBA bytes: [UInt8]) throws {
        self.cgImage = try Image.wrapped(bytes, width: width, height: height, premultiplied: true)
        self.width = width
        self.height = height
        self.pixelBytes = bytes
        self.bufferIsPremultiplied = true
        self.holdsNumbers = true
        self.pixelsModified = true
    }

    /// A picture of straight RGBA8 `bytes` the framework made itself, which
    /// are a picture whether or not the system will wrap them: a strip past
    /// the width Core Graphics takes still has its pixels, and reads and
    /// draws from them, with a stand-in where its `cgImage` would be. `nil`
    /// only when the count is not the size's.
    convenience init?(width: Int, height: Int, ownStraightRGBA bytes: [UInt8]) {
        guard Image.byteCount(width: width, height: height) == bytes.count else { return nil }
        self.init(width: width, height: height, pixels: bytes,
                  wrapper: Image.makeCGImage(bytes, width: width, height: height) ?? Image.placeholderCGImage)
    }

    private init(width: Int, height: Int, pixels: [UInt8], wrapper: CGImage) {
        self.cgImage = wrapper
        self.width = width
        self.height = height
        self.pixelBytes = pixels
        self.pixelsModified = true
    }

    /// `bytes` as the `CGImage` of a `width` by `height` picture, or the
    /// `FileError` that says why they are not one. Nothing is done with the
    /// bytes before the two counts agree.
    private static func wrapped(_ bytes: [UInt8], width: Int, height: Int, premultiplied: Bool) throws -> CGImage {
        guard let count = Image.byteCount(width: width, height: height) else {
            throw FileError.unreadable(nil, "\(width) by \(height) pixels is not a size a picture has")
        }
        guard bytes.count == count else {
            throw FileError.unreadable(nil, "a picture of \(width) by \(height) pixels is \(count) bytes of RGBA, and \(bytes.count) were handed over")
        }
        guard let cgImage = Image.makeCGImage(bytes, width: width, height: height,
                                              premultiplied: premultiplied) else {
            throw FileError.unreadable(nil, "the bytes of a \(width) by \(height) picture could not be wrapped as one")
        }
        return cgImage
    }

    /// This picture as the same kind of thing `other` is: a copy made from a
    /// map of numbers stays one, and a copy is for the output its picture was.
    func keepingKind(of other: Image) -> Image {
        holdsNumbers = other.holdsNumbers
        madeFor = other.madeFor
        return self
    }

    /// Decode an image file at `url` (PNG, JPEG, HEIC, TIFF, GIF: anything
    /// ImageIO reads), stood the way the file says it is to be seen. A 16-bit
    /// file keeps its depth, and the colors are read as sRGB. Throws a
    /// `FileError`: `missing` when no file is there, `unreadable` when its
    /// bytes are not a picture.
    public convenience init(contentsOf url: URL) throws {
        try self.init(contentsOf: url, limit: nil, for: .standard)
    }

    /// Decode an image file at `url` as a picture whose longer side is at most
    /// `maxSide` pixels, in the file's own proportions. The smaller picture is
    /// the one `resized(width:height:)` makes of the whole file, each of its
    /// pixels the light of the file's pixels under it, and it is what is kept:
    /// a 48-megapixel photograph loaded at `maxSide: 2048` holds 3 megapixels.
    /// The whole file is decoded to make it and let go after. A file already
    /// that small loads as it is, and nothing is ever enlarged. Throws as
    /// `init(contentsOf:)` does.
    public convenience init(contentsOf url: URL, maxSide: Int) throws {
        try self.init(contentsOf: url, limit: maxSide, for: .standard)
    }

    /// Decode an image file at `url`, keeping what a sketch whose `colorOutput`
    /// is `output` can show. For `.wide` a file in a space such as Display P3
    /// keeps its colors outside sRGB, and for `.extended` an HDR file keeps
    /// its highlights too, brighter than white (a photograph whose highlights
    /// ride beside it in a gain map included). A picture that keeps either is
    /// held at sixteen bits a channel, twice the memory. `maxSide` is as in
    /// `init(contentsOf:maxSide:)`, and `loadImage` passes the sketch's own
    /// `colorOutput` here.
    public convenience init(contentsOf url: URL, maxSide: Int? = nil, for output: ColorOutput) throws {
        try self.init(contentsOf: url, limit: maxSide, for: output)
    }

    private convenience init(contentsOf url: URL, limit: Int?, for output: ColorOutput) throws {
        try FileError.requireFile(url)
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let decoded = Image.decoded(source, for: output) else {
            throw FileError.unreadable(url, "is not a picture ImageIO can decode")
        }
        try self.init(decoded, limit: limit, for: output, at: url)
    }

    /// Decode image file `data` (the bytes of a PNG, JPEG, and so on), as
    /// `init(contentsOf:)` does a file. Throws an `unreadable` `FileError` when
    /// the bytes are not a picture.
    public convenience init(data: Data) throws {
        try self.init(data: data, limit: nil, for: .standard)
    }

    /// Decode image file `data` as a picture whose longer side is at most
    /// `maxSide` pixels, as `init(contentsOf:maxSide:)` does for a file.
    public convenience init(data: Data, maxSide: Int) throws {
        try self.init(data: data, limit: maxSide, for: .standard)
    }

    /// Decode image file `data`, keeping what a sketch whose `colorOutput` is
    /// `output` can show, as `init(contentsOf:maxSide:for:)` does for a file.
    public convenience init(data: Data, maxSide: Int? = nil, for output: ColorOutput) throws {
        try self.init(data: data, limit: maxSide, for: output)
    }

    private convenience init(data: Data, limit: Int?, for output: ColorOutput) throws {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let decoded = Image.decoded(source, for: output) else {
            throw FileError.unreadable(nil, "these bytes are not a picture ImageIO can decode")
        }
        try self.init(decoded, limit: limit, for: output, at: nil)
    }

    /// The texture a 3D file names, decoded from the bytes of its image file:
    /// the rows as they are stored, since the uvs were laid over those whatever
    /// orientation the file also states. With `ignoringProfile` the numbers are
    /// sRGB's whatever color space the file names, which is how glTF defines
    /// its textures.
    convenience init(textureData data: Data, ignoringProfile: Bool = false) throws {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let stored = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
            throw FileError.unreadable(nil, "these bytes are not a picture ImageIO can decode")
        }
        var picture: CGImage?
        if ignoringProfile, !Image.storesSRGB(stored.colorSpace) {
            picture = CGColorSpace(name: CGColorSpace.sRGB).flatMap { MapNumbers.retold(stored, asIn: $0) }
        }
        self.init(cgImage: picture ?? stored)
    }

    /// A file's picture, whether it had to be turned to stand upright, and
    /// whether the file is one that keeps a photograph by leaving some of it out.
    private struct Decoded {
        let picture: CGImage
        let wasTurned: Bool
        let isLossy: Bool
    }

    /// The first picture of `source`, upright. Read for `.extended`, a file
    /// that holds an ordinary picture and the highlights above it gives the two
    /// put together; a file with nothing above white is the same either way.
    private static func decoded(_ source: CGImageSource, for output: ColorOutput) -> Decoded? {
        let options = output == .extended ? [kCGImageSourceDecodeRequest: kCGImageSourceDecodeToHDR] as CFDictionary : nil
        guard let stored = CGImageSourceCreateImageAtIndex(source, 0, options)
                ?? CGImageSourceCreateImageAtIndex(source, 0, nil) else { return nil }
        let orientation = orientation(of: source)
        let type = CGImageSourceGetType(source).flatMap { UTType($0 as String) }
        let isLossy = type.map { $0.conforms(to: .jpeg) || $0.conforms(to: .heif) || $0.conforms(to: .heic) } ?? false
        return upright(stored, orientation: orientation).map {
            Decoded(picture: $0, wasTurned: orientation != 1, isLossy: isLossy)
        }
    }

    /// The picture of a file at `url`, or of bytes when there is none, made
    /// smaller when `limit` asks for it.
    private convenience init(_ decoded: Decoded, limit: Int?, for output: ColorOutput, at url: URL?) throws {
        let whole = decoded.picture
        guard let size = Image.sizeUnder(limit, width: whole.width, height: whole.height) else {
            self.init(cgImage: whole, for: output)
            if !decoded.wasTurned, Image.storesSRGB(whole.colorSpace) { sourceURL = url }
            comesFromLossyFile = decoded.isLossy
            return
        }
        // A smaller picture is not the file, so nothing that carries the
        // file's own bytes in the picture's place may reach for it: it
        // keeps no path.
        let full = Image(cgImage: whole, for: output)
        if full.holdsLight, let light = full.resampledLight(width: size.width, height: size.height) {
            self.init(width: size.width, height: size.height, light: light, for: output)
        } else if !full.holdsLight, let bytes = full.resampledBytes(width: size.width, height: size.height) {
            try self.init(width: size.width, height: size.height, straightRGBA: bytes)
            madeFor = output
        } else {
            throw FileError.unreadable(url, url == nil ? "these bytes are a picture, and it could not be read to be made smaller"
                                                       : "is a picture, and it could not be read to be made smaller")
        }
    }

    /// Decode a bundled image resource. `in:` has no default on purpose: a
    /// default argument would resolve to Ollin's own bundle, never the caller's,
    /// so pass `.module` from the sketch that bundles the asset. Throws a
    /// `FileError`, `missing` when the bundle holds no such resource.
    public convenience init(resource name: String, withExtension ext: String?, in bundle: Bundle) throws {
        try self.init(contentsOf: FileError.resource(name, withExtension: ext, in: bundle), limit: nil, for: .standard)
    }

    /// Decode a bundled image resource as a picture whose longer side is at
    /// most `maxSide` pixels, as `init(contentsOf:maxSide:)` does for a file.
    public convenience init(resource name: String, withExtension ext: String?, in bundle: Bundle,
                            maxSide: Int) throws {
        try self.init(contentsOf: FileError.resource(name, withExtension: ext, in: bundle), limit: maxSide, for: .standard)
    }

    /// Decode a bundled image resource, keeping what a sketch whose
    /// `colorOutput` is `output` can show, as `init(contentsOf:maxSide:for:)`
    /// does for a file.
    public convenience init(resource name: String, withExtension ext: String?, in bundle: Bundle,
                            maxSide: Int? = nil, for output: ColorOutput) throws {
        try self.init(contentsOf: FileError.resource(name, withExtension: ext, in: bundle), limit: maxSide, for: output)
    }

    /// The size a `width` by `height` picture is loaded at under `limit`: its
    /// longer side `limit` (one at the least) and the other in proportion, or
    /// `nil` when there is no limit or the picture is within it already, since
    /// nothing is ever enlarged. The picture's own size decides, read off the
    /// decoded picture and never off the file's properties, which a file may
    /// leave out.
    static func sizeUnder(_ limit: Int?, width: Int, height: Int) -> (width: Int, height: Int)? {
        guard let limit else { return nil }
        let longest = max(width, height), side = max(1, limit)
        guard longest > side else { return nil }
        let scale = Double(side) / Double(longest)
        return (max(1, min(side, Int((Double(width) * scale).rounded()))),
                max(1, min(side, Int((Double(height) * scale).rounded()))))
    }

    /// The current pixels as a `CGImage`, reflecting edits made through the
    /// `[x, y]` subscript (and the contents of a blank image authored in memory).
    /// Unlike `cgImage` — which is always the original decode — this is what
    /// interop that must see the *live* pixels (Vision, Core Image) should use.
    public func currentCGImage() -> CGImage {
        (pixelsModified ? bufferBackedCGImage() : nil) ?? cgImage
    }

    /// The Metal texture for this image on `device`, built and cached on first
    /// use. Called by the renderer on the main thread during encoding.
    ///
    /// `minified` says the reader may land the picture on fewer pixels than it
    /// has texels, and so reads its smaller levels. A decoded picture always
    /// has them. A picture whose pixels were written (through the subscript, or
    /// made from bytes) is uploaded with one level, since a sketch may write it
    /// every frame and most draws show it at its own size or larger; it gets
    /// its levels the first time a reader asks this way, in a new texture, and
    /// keeps them until the next write.
    ///
    /// `queue` is the queue the reader's own work runs on. The levels are then
    /// built on that queue and not waited for: a queue runs what is committed
    /// to it in order, so the reader's work, committed later, finds them made.
    /// With no queue the build is waited for here, and the texture comes back
    /// whole.
    func texture(for device: MTLDevice, minified: Bool = false,
                 ordering queue: MTLCommandQueue? = nil) -> MTLTexture? {
        // A texture-backed image hands its live texture straight through (it's
        // already on the GPU; the renderer composites it as-is each frame).
        if let externalTexture { return externalTexture }
        // A compute-texture-backed image resolves the kernel's output texture now,
        // at draw time (realizing it on first use), so it picks up this frame's write.
        if let computeTextureSource { return computeTextureSource.metalTexture(for: device) }
        // An effects layer hands back the texture the renderer filled for it earlier
        // this frame (linear rgba16Float, premultiplied; the image path composites
        // it correctly, no flip).
        if let renderTargetSource { return renderTargetSource.texture }

        let id = ObjectIdentifier(device)
        if minified { askedSmall.color = true }
        if let cached = cachedTexture, cachedDeviceID == id, Image.settle(&colorLevels, for: queue) {
            guard minified, Image.lacksLevels(cached) else { return cached }
            // A written picture read small for the first time: the same first
            // level in a new texture that has the rest. The old one is left as
            // it is, for the frame that may still be reading it, and stays the
            // picture's texture if the new one could not be filled.
            guard let leveled = Image.leveledTwin(of: cached, on: device),
                  let build = Image.fillSmallerLevels(of: leveled, copyingFirstLevelOf: cached, on: device,
                                                      ordering: queue) else { return cached }
            colorLevels = build.pending
            cachedTexture = leveled
            return leveled
        }
        cachedTexture = nil
        colorLevels = nil

        noteFittedCopy()

        let fitted = Image.uploadSize(width: width, height: height)
        // A picture held as light is a texture's values as it stands.
        if holdsLight {
            for leveled in !pixelsModified || minified || readsSmall.color ? [true, false] : [false] {
                if let texture = lightTexture(width: fitted.width, height: fitted.height, leveled: leveled, on: device),
                   let build = Image.fillSmallerLevels(of: texture, on: device, ordering: queue) {
                    colorLevels = build.pending
                    cachedTexture = texture
                    cachedDeviceID = id
                    return texture
                }
                readsSmall.color = false
            }
            return nil
        }

        // A picture past the largest texture is drawn through a smaller copy,
        // which is the copy `resized` makes: each texel the light of the
        // pixels under it. Should that fail, the routes below fit it as they
        // can.
        if fitted.width != width || fitted.height != height,
           let copy = fittedTextureBytes(width: fitted.width, height: fitted.height),
           let texture = Image.sRGBTexture(weightedRGBA: copy, width: fitted.width, height: fitted.height,
                                           leveled: !pixelsModified || minified || readsSmall.color, on: device),
           let build = Image.fillSmallerLevels(of: texture, on: device, ordering: queue) {
            colorLevels = build.pending
            cachedTexture = texture
            cachedDeviceID = id
            return texture
        }

        // Edited or authored pixels upload from the buffer, with no decode and
        // no context redraw. An opaque buffer is the texture's bytes as it
        // stands, which is what keeps per-frame published images off the
        // expensive path; one with a translucent pixel goes through a table
        // first, about a nanosecond a pixel, from whichever layout it is in.
        if pixelsModified, let pixelBytes, width <= Image.maxSide, height <= Image.maxSide {
            let weighted = hasOpaqueBuffer() ? pixelBytes
                : holdsNumbers ? premultipliedPixels() ?? pixelBytes
                : bufferIsPremultiplied ? Image.weightedBytes(ofPremultiplied: pixelBytes)
                : Image.weightedBytes(ofStraight: pixelBytes)
            // With its levels when a reader wants them; and with one level
            // when they could not be made, which draws the picture where
            // refusing it would draw nothing, now and after every later write.
            for leveled in minified || readsSmall.color ? [true, false] : [false] {
                if let direct = Image.sRGBTexture(weightedRGBA: weighted, width: width, height: height,
                                                  leveled: leveled, on: device),
                   let build = Image.fillSmallerLevels(of: direct, on: device, ordering: queue) {
                    colorLevels = build.pending
                    cachedTexture = direct
                    cachedDeviceID = id
                    return direct
                }
                readsSmall.color = false
            }
        }

        // After a pixel write (or for a blank image authored in memory), upload the
        // edited buffer; otherwise upload the original decode unchanged.
        let source = (pixelsModified ? bufferBackedCGImage() : nil) ?? cgImage
        // Built by hand, never through the synchronous MetalKit loader. That
        // loader decodes on a dispatch worker and parks the caller on its own
        // semaphore until the worker runs; when every worker is already parked
        // (a test run with several blocking calls in flight), the main thread
        // waits forever, which is what the CI watchdog sampled on 2026-09-06.
        // Decoding here on the calling thread needs no worker at all. The hand
        // path also settles two things the loader got wrong for some sources: a
        // context-made image came back in a linear format holding sRGB bytes
        // (everything washed out lighter), and a straight-alpha PNG stayed
        // straight while the pipeline blends premultiplied (a translucent pixel
        // drew too bright). The sRGB format decodes each sample to linear on
        // read, matching the renderer's linear-light blending, and each smaller
        // level averages in that light (`ImageLevels.swift`). A translucent
        // pixel is stored as its light times its coverage, encoded (see
        // `ImageStorage.swift`), so that decode returns what the blend wants.
        // A texture whose smaller levels could not be made is no texture: the
        // draw is skipped, and the next one tries again.
        guard let texture = Image.sRGBTexture(from: source, weighs: !holdsNumbers, on: device),
              let build = Image.fillSmallerLevels(of: texture, on: device, ordering: queue) else {
            return nil
        }
        colorLevels = build.pending
        cachedTexture = texture
        cachedDeviceID = id
        return texture
    }

    /// The Metal texture for this image sampled as *data* rather than color:
    /// the numbers the file stores, which reach the shader raw, with no sRGB
    /// decode on read, no color profile applied, and no channel multiplied by
    /// another (see `ImageNumbers.swift`). This is what a normal map (or any
    /// value-encoding map) must sample through, since decoding its bytes as
    /// color would bend every stored direction. Eight bits a channel, or
    /// sixteen for a file that has them. Built and cached on first use,
    /// separately from the color texture, so one image can serve both reads.
    /// GPU-backed images pass their live texture through unchanged (a
    /// compute-written float texture is already linear data). `minified` and
    /// `queue` are as `texture(for:minified:ordering:)` has them.
    ///
    /// `asLevel` is for a map read for how bright it is and not channel by
    /// channel: each number is then multiplied by its coverage, so a clear
    /// pixel is zero. For an opaque map, which is nearly every one, the two are
    /// one texture.
    func linearTexture(for device: MTLDevice, minified: Bool = false, asLevel: Bool = false,
                       ordering queue: MTLCommandQueue? = nil) -> MTLTexture? {
        if let externalTexture { return externalTexture }
        if let computeTextureSource { return computeTextureSource.metalTexture(for: device) }
        if let renderTargetSource { return renderTargetSource.texture }

        let id = ObjectIdentifier(device)
        if minified { askedSmall.data = true }
        // One picture read both ways, with a pixel that is not opaque, is two
        // textures, and the cache holds one: the other is made when it is asked
        // for, which costs a build and is never wrong.
        var numbers: MapNumbers?
        if cachedLinearTexture != nil, cachedLinearReading != .either, cachedLinearReading != (asLevel ? .level : .channels) {
            numbers = cachedNumbers ?? readNumbers(keeping: false)
            if numbers?.covered() == nil { cachedLinearReading = .either } else { cachedLinearTexture = nil }
        }
        if let cached = cachedLinearTexture, cachedLinearDeviceID == id, Image.settle(&dataLevels, for: queue) {
            guard minified, Image.lacksLevels(cached) else { return cached }
            guard let leveled = Image.leveledTwin(of: cached, on: device),
                  let build = Image.fillSmallerLevels(of: leveled, copyingFirstLevelOf: cached, on: device,
                                                      ordering: queue) else { return cached }
            dataLevels = build.pending
            cachedLinearTexture = leveled
            return leveled
        }
        cachedLinearTexture = nil
        dataLevels = nil

        noteFittedCopy()

        // A decoded map gets its smaller levels at once and a written one when
        // it is read small, as a picture does. A value map needs them as much
        // as a color one: without them a normal map keeps flickering at a
        // distance the base color has stopped flickering at, which reads as
        // sparkle. The levels average the stored values (no sRGB decode), and
        // the fragment renormalizes the bent normal, so a shortened average
        // direction stays a direction.
        guard var numbers = numbers ?? cachedNumbers ?? readNumbers(keeping: false) else { return nil }
        cachedLinearReading = .channels
        if asLevel {
            if let covered = numbers.covered() {
                numbers = covered
                cachedLinearReading = .level
            } else {
                cachedLinearReading = .either
            }
        }
        let fitted = Image.uploadSize(width: width, height: height)
        for leveled in !pixelsModified || minified || readsSmall.data ? [true, false] : [false] {
            if let texture = numbers.texture(fitted: fitted, leveled: leveled, on: device),
               let build = Image.fillSmallerLevels(of: texture, on: device, ordering: queue) {
                dataLevels = build.pending
                cachedLinearTexture = texture
                cachedLinearDeviceID = id
                return texture
            }
            readsSmall.data = false
        }
        return nil
    }

    // MARK: Numbers

    /// The numbers of a map whose file does not store its pixels' own bytes,
    /// once something on the CPU asked for them. Let go at a write.
    private var cachedNumbers: MapNumbers?
    /// What the cached data texture's numbers are: the channels as they are
    /// stored, those times their coverage, or both at once for an opaque map.
    private enum DataReading { case channels, level, either }
    private var cachedLinearReading = DataReading.channels
    /// The pixels written since the decode, a bit each, of a decoded picture:
    /// where its file stores numbers the pixels kept here are not, its map is
    /// the file's numbers everywhere else. Empty until the first write.
    private var writtenPixels: [UInt64] = []
    /// Whether the picture was decoded from something whose numbers are not
    /// the bytes this picture keeps for it: deeper than eight bits, or in a
    /// color space that is not sRGB.
    private lazy var storesOwnNumbers = isDecode
        && (cgImage.bitsPerComponent > 8 || !Image.storesSRGB(cgImage.colorSpace))

    /// The picture as a map of numbers: what its file stores, or the colors
    /// written to it as the numbers their components are. `nil` for a
    /// GPU-backed image, which has no CPU pixels.
    func mapNumbers() -> MapNumbers? {
        if let cachedNumbers { return cachedNumbers }
        let numbers = readNumbers(keeping: true)
        // Numbers that are the picture's own buffer are kept by it already.
        if holdsLight || storesOwnNumbers { cachedNumbers = numbers }
        return numbers
    }

    /// The current pixels for a PNG or a JPEG, neither of which holds floats:
    /// light past white is brought under it.
    package func filePicture() -> CGImage {
        let current = currentCGImage()
        guard current.bitmapInfo.contains(.floatComponents) else { return current }
        return Image.sixteenBitP3(of: lightCGImage() ?? current) ?? current
    }

    /// The picture as a map for a PNG whose reader takes its numbers raw, or
    /// `nil` when its decode is that already: an untouched picture of whole
    /// numbers, which is nearly every map.
    func mapFilePicture() -> CGImage? {
        guard pixelsModified || holdsNumbers || cgImage.bitmapInfo.contains(.floatComponents) else { return nil }
        return mapNumbers()?.filePicture()
    }

    /// Read the numbers, `keeping` the picture's pixel buffer when they come
    /// from one: a map that is only uploaded leaves nothing behind.
    private func readNumbers(keeping: Bool) -> MapNumbers? {
        guard hasCPUPixels else { return nil }
        if holdsNumbers {
            return premultipliedPixels().map { MapNumbers(width: width, height: height, values: .bytes($0), carriesCoverage: true) }
        }
        if decodeHoldsMore, let stored = MapNumbers.stored(in: cgImage) {
            let written = writtenIndices()
            return written.isEmpty ? stored : stored.replacing(written.map { ($0, self[$0 % width, $0 / width]) })
        }
        if holdsLight, let light = lightCGImage(), let numbers = MapNumbers.sixteenBits(of: light) { return numbers }
        return (keeping ? straightPixels() : straightPixelsOnce())
            .map { MapNumbers(width: width, height: height, values: .bytes($0), carriesCoverage: false) }
    }

    /// Whether the decode holds something the picture's own pixels do not: its
    /// file's numbers, or the hidden channels of a picture that was bytes and is
    /// light now.
    private var decodeHoldsMore: Bool { isDecode && (storesOwnNumbers || holdsLight) }

    /// The pixels written since the decode, counted along the rows.
    private func writtenIndices() -> [Int] {
        var indices: [Int] = []
        for (word, bits) in writtenPixels.enumerated() {
            var left = bits
            while left != 0 {
                indices.append(word * 64 + left.trailingZeroBitCount)
                left &= left - 1
            }
        }
        return indices
    }

    /// The part of a written picture whose decode holds more than its pixels
    /// do: the decode's part, with the pixels that were written there written
    /// again, so the part is what a crop before the writes would have been.
    /// `nil` for any other picture.
    func writtenDecodeCropped(to part: CGRect) -> Image? {
        guard pixelsModified, decodeHoldsMore, let piece = cgImage.cropping(to: part) else { return nil }
        let image = Image(cgImage: piece, for: madeFor).keepingKind(of: self)
        // Light to begin with, when this is: a faint write has no byte.
        if holdsLight, !image.holdsLight { image.holdAsLight() }
        let left = Int(part.minX), top = Int(part.minY)
        for index in writtenIndices() {
            let x = index % width - left, y = index / width - top
            if x >= 0, y >= 0, x < image.width, y < image.height { image[x, y] = self[x + left, y + top] }
        }
        return image
    }

    /// Remember that a pixel was written, for the numbers.
    private func noteNumberWritten(at pixel: Int) {
        cachedNumbers = nil
        guard isDecode else { return }
        if writtenPixels.isEmpty { writtenPixels = [UInt64](repeating: 0, count: (width * height + 63) / 64) }
        writtenPixels[pixel >> 6] |= 1 << UInt64(pixel & 63)
    }

    /// Upload weighted RGBA8 `bytes` (a color texture's own layout: an opaque
    /// buffer as it stands, a translucent one through `weightedBytes`) as an
    /// `.rgba8Unorm_srgb` texture: the bytes pass through verbatim, and each
    /// sample decodes sRGB → linear on read. Buffer-backed pixels take one
    /// level unless a reader lands them small, for the reason stated above; a
    /// decoded picture asks for its smaller levels. The caller fills them.
    private static func sRGBTexture(weightedRGBA bytes: [UInt8], width: Int, height: Int,
                                    leveled: Bool, on device: MTLDevice) -> MTLTexture? {
        // Past the largest texture there is no verbatim upload: the caller goes
        // on to the route that fits the picture to one.
        guard width <= maxSide, height <= maxSide,
              bytes.count == byteCount(width: width, height: height) else { return nil }
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .rgba8Unorm_srgb, width: width, height: height, mipmapped: leveled)
        descriptor.usage = leveled ? leveledUsage : .shaderRead
        descriptor.storageMode = ollinUploadStorageMode
        guard let texture = device.makeTexture(descriptor: descriptor) else { return nil }
        bytes.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            texture.replace(region: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0,
                            withBytes: base, bytesPerRow: width * 4)
        }
        return texture
    }

    /// Upload `source` as an sRGB texture by hand: draw it into a
    /// premultiplied BGRA sRGB bitmap, which for a picture with no translucent
    /// pixel is the byte layout the texture stores, and copy the rows in. A
    /// picture that has one is weighed first, from its straight colors where
    /// they can be read (an RGBA texture) and from the bitmap where they
    /// cannot. The one way a decoded color image reaches the GPU; see
    /// `texture(for:)` for why the MetalKit loader is not used. The texture
    /// comes back with room for its smaller levels, which the caller fills.
    private static func sRGBTexture(from source: CGImage, weighs: Bool, on device: MTLDevice) -> MTLTexture? {
        // The picture's own size, or the size that fits a texture when a side
        // is past the largest one: the draw below then scales it down.
        let (width, height) = uploadSize(width: source.width, height: source.height)
        let bytesPerRow = width * 4
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: width, height: height,
                                      bitsPerComponent: 8, bytesPerRow: bytesPerRow, space: space,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue
                                          | CGBitmapInfo.byteOrder32Little.rawValue),
              let bytes = context.data else { return nil }
        if width != source.width || height != source.height { context.interpolationQuality = .high }
        // The straight draw lands the image's top row in row 0, matching the
        // loader's (and the image quad's) orientation.
        context.draw(source, in: CGRect(x: 0, y: 0, width: width, height: height))

        // A picture with no translucent pixel is done: what the context holds
        // is the texture's bytes. One that has any is read again as straight
        // color, which the decode above has already cached, and weighted from
        // that; the context's own bytes have the coverage multiplied into the
        // encoded value at eight bits, and are weighted from only when there
        // is nothing better (a copy fitted to a texture, a source the straight
        // read refuses). A map of numbers is not weighed at all (`holdsNumbers`).
        if weighs, carriesCoverage(source),
           !isOpaque(UnsafeRawBufferPointer(start: bytes, count: bytesPerRow * height)) {
            if width == source.width, height == source.height, var straight = straightBytes(of: source) {
                straight.withUnsafeMutableBufferPointer { weigh($0) }
                return sRGBTexture(weightedRGBA: straight, width: width, height: height,
                                   leveled: true, on: device)
            }
            weighPremultiplied(UnsafeMutableBufferPointer(start: bytes.assumingMemoryBound(to: UInt8.self),
                                                          count: bytesPerRow * height))
        }

        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .bgra8Unorm_srgb, width: width, height: height, mipmapped: true)
        descriptor.usage = leveledUsage
        descriptor.storageMode = ollinUploadStorageMode
        guard let texture = device.makeTexture(descriptor: descriptor) else { return nil }
        texture.replace(region: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0,
                        withBytes: bytes, bytesPerRow: bytesPerRow)
        return texture
    }

    // MARK: Smaller levels

    /// Whether the color texture's smaller levels are still being made by a
    /// build that was committed and not waited for.
    var hasUnsettledLevels: Bool {
        guard let build = colorLevels else { return false }
        return build.buffer.status != .completed && build.buffer.status != .error
    }

    /// What a texture made with its smaller levels is for: read by a draw, and
    /// drawn into by the passes that fill those levels.
    static let leveledUsage: MTLTextureUsage = [.shaderRead, .renderTarget]

    /// A build of smaller levels that was committed and not waited for, and
    /// the queue it was committed on.
    struct PendingLevels {
        let buffer: MTLCommandBuffer
        let queue: ObjectIdentifier
    }

    /// Whether `texture` has one level where a smaller one could exist.
    private static func lacksLevels(_ texture: MTLTexture) -> Bool {
        texture.mipmapLevelCount == 1 && max(texture.width, texture.height) > 1
    }

    /// A texture like `texture` with room for its smaller levels, holding
    /// nothing yet.
    private static func leveledTwin(of texture: MTLTexture, on device: MTLDevice) -> MTLTexture? {
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: texture.pixelFormat, width: texture.width, height: texture.height, mipmapped: true)
        descriptor.usage = leveledUsage
        descriptor.storageMode = ollinUploadStorageMode
        return device.makeTexture(descriptor: descriptor)
    }

    /// A build of smaller levels that went through: whole already, or committed
    /// on a reader's queue and still to run.
    struct LevelBuild {
        let pending: PendingLevels?
    }

    /// Fill the levels of `texture` below its first: each the mean of the area
    /// it covers on the one above (`ImageLevels.swift`). With `base`, the first
    /// level is copied from that texture before the rest are made.
    ///
    /// With a `queue` the work is committed there and what comes back says so:
    /// that queue's later work finds the levels made, and any other reader
    /// waits (`settle`). With none the work is waited for here. A texture of
    /// one level with no `base` has nothing to do and is a build that went
    /// through. `nil` when the work could not be committed, or was waited for
    /// and refused by the GPU: the texture then holds levels nobody filled, and
    /// the caller does not hand it out.
    private static func fillSmallerLevels(of texture: MTLTexture, copyingFirstLevelOf base: MTLTexture? = nil,
                                          on device: MTLDevice, ordering queue: MTLCommandQueue?) -> LevelBuild? {
        guard texture.mipmapLevelCount > 1 || base != nil else { return LevelBuild(pending: nil) }
        if let builder = PictureLevels.builder(for: device) {
            guard let buffer = builder.fill(texture, copyingFirstLevelOf: base, on: queue) else { return nil }
            if let queue { return LevelBuild(pending: PendingLevels(buffer: buffer, queue: ObjectIdentifier(queue))) }
            buffer.waitUntilCompleted()
            return buffer.status == .completed ? LevelBuild(pending: nil) : nil
        }
        // No builder on this device: the stock blit, waited for.
        guard let queue = levelQueue(for: device), let buffer = queue.makeCommandBuffer(),
              let blit = buffer.namedBlitEncoder() else { return nil }
        if let base {
            blit.copy(from: base, sourceSlice: 0, sourceLevel: 0, sourceOrigin: MTLOrigin(x: 0, y: 0, z: 0),
                      sourceSize: MTLSize(width: texture.width, height: texture.height, depth: 1),
                      to: texture, destinationSlice: 0, destinationLevel: 0,
                      destinationOrigin: MTLOrigin(x: 0, y: 0, z: 0))
        }
        if texture.mipmapLevelCount > 1 { blit.generateMipmaps(for: texture) }
        blit.endEncoding()
        buffer.commit()
        buffer.waitUntilCompleted()
        return buffer.status == .completed ? LevelBuild(pending: nil) : nil
    }

    /// Make a cached texture safe for a reader whose work runs on `queue`:
    /// true when its levels are made, or will be by the time that work runs.
    ///
    /// A build still running on the reader's own queue is in front of the
    /// reader's work, so there is nothing to wait for. A reader on another
    /// queue, or with none, is in no order with the build and waits for it. A
    /// build the GPU refused (a queue that stopped taking work) left the
    /// levels holding nothing: false, and the caller makes the texture again.
    private static func settle(_ pending: inout PendingLevels?, for queue: MTLCommandQueue?) -> Bool {
        guard let build = pending else { return true }
        if build.buffer.status != .completed, build.buffer.status != .error,
           queue.map({ ObjectIdentifier($0) }) != build.queue {
            build.buffer.waitUntilCompleted()
        }
        switch build.buffer.status {
        case .completed:
            pending = nil
            return true
        case .error:
            pending = nil
            return false
        default:
            return true
        }
    }

    /// The command queue the stock blit takes on `device`, on the rare device
    /// where the level builder could not be made. A queue is made once and kept.
    private static func levelQueue(for device: MTLDevice) -> MTLCommandQueue? {
        levelQueues.withLockUnchecked { queues in
            let id = ObjectIdentifier(device)
            if let queue = queues[id], queue.device === device { return queue }
            let queue = device.makeCommandQueue()
            queue?.label = "Ollin picture levels, the blit"
            queues[id] = queue
            return queue
        }
    }

    private static let levelQueues =
        OSAllocatedUnfairLock<[ObjectIdentifier: MTLCommandQueue]>(uncheckedState: [:])

    // MARK: Sizes

    /// A file, or bytes handed over whole, can hold a picture larger than any
    /// texture. It keeps its own size, so a box and a part of it mean what they
    /// always did, and the GPU holds a copy that fits. Said once, on either
    /// texture route, since the copy is a little softer than the picture where
    /// it is drawn near its full size.
    private func noteFittedCopy() {
        let fitted = Image.uploadSize(width: width, height: height)
        guard fitted.width != width || fitted.height != height else { return }
        Image.noteOnce("a picture of \(width) by \(height) pixels is larger than a texture can be (\(Image.maxSide) a side), so it is drawn through a copy of \(fitted.width) by \(fitted.height)",
                       key: "a picture drawn through a fitted copy")
    }

    /// The most pixels a picture made from numbers holds: as many as the
    /// largest texture has.
    static let maxPixels = maxSide * maxSide

    /// The most bytes a grid made from a sketch's numbers sets aside, 4 GiB:
    /// what the histograms of the largest flame take, and the bound a mosaic's
    /// tiles and a halftone's cells are counted against.
    static let gridBudget = 1 << 32

    /// The size a `width` by `height` grid is held to. It keeps its own size,
    /// whatever its sides, while it has no more than `maxCells` cells. Past
    /// that it keeps its shape and is the size it would be drawn at, its longer
    /// side `maxSide`, and smaller again in proportion when `maxCells` is fewer
    /// than that holds. A side of zero or less is one. Holding each side on its
    /// own would change the shape, and with it the picture.
    static func heldSize(width: Int, height: Int, maxCells: Int = maxPixels) -> (width: Int, height: Int) {
        let w = max(1, width), h = max(1, height), limit = max(1, maxCells)
        let (cells, past) = w.multipliedReportingOverflow(by: h)
        if !past, cells <= limit { return (w, h) }
        var (fw, fh) = uploadSize(width: w, height: h)
        if fw * fh > limit {
            let scale = (Double(limit) / Double(fw * fh)).squareRoot()
            fw = max(1, Int(Double(fw) * scale))
            fh = max(1, Int(Double(fh) * scale))
            // A side that was raised to one pixel leaves the other to give way.
            if fw * fh > limit {
                if fw >= fh { fw = max(1, limit / fh) } else { fh = max(1, limit / fw) }
            }
        }
        return (fw, fh)
    }

    /// `heldSize`, saying once for each `what` when the size asked for was not
    /// the size kept (a side raised to one is not said).
    static func heldSize(of what: String, width: Int, height: Int,
                         maxCells: Int = maxPixels) -> (width: Int, height: Int) {
        let held = heldSize(width: width, height: height, maxCells: maxCells)
        if held.width < width || held.height < height {
            noteOnce("\(what) of \(width) by \(height) is more than can be held, so it is \(held.width) by \(held.height), the same shape", key: "held size: \(what)")
        }
        return held
    }

    /// A value in 0...1 as a byte. A value that is not a number is 0, where a
    /// bare conversion would stop the sketch.
    static func byte(ofUnit value: Double) -> UInt8 {
        value > 0 ? UInt8((min(value, 1) * 255).rounded()) : 0
    }

    /// The bytes of a `width` by `height` RGBA8 picture, or `nil` when either
    /// side is not positive or the count is past what an `Int` holds.
    static func byteCount(width: Int, height: Int) -> Int? {
        guard width > 0, height > 0 else { return nil }
        let (pixels, pastPixels) = width.multipliedReportingOverflow(by: height)
        let (bytes, pastBytes) = pixels.multipliedReportingOverflow(by: 4)
        return pastPixels || pastBytes ? nil : bytes
    }

    /// The samples a render of `width` by `height` takes at `quality` samples a
    /// pixel, or none when that is not a count: a quality that is not a number,
    /// is not above zero, or asks for more samples than an `Int` holds.
    static func sampleBudget(quality: Double, width: Int, height: Int) -> Int {
        guard quality > 0 else { return 0 }
        let samples = quality * Double(max(1, width)) * Double(max(1, height))
        guard let count = samples.int(rounded: .towardZero) else {
            noteOnce("a render at \(quality) samples a pixel is more samples than can be counted, so it draws none",
                     key: "a render's samples past a count")
            return 0
        }
        return count
    }

    /// Say once, on stderr, that `call` was asked of a picture the GPU holds,
    /// which has no pixels for it to read, and where such a picture's pixels
    /// are read.
    static func noteHeldOnTheGPU(_ call: String) {
        noteOnce("\(call) reads a picture's pixels, and a picture the GPU holds (a layer's image, a compute texture, a live feed) has none here, so the result is blank. A layer and a video are read through their snapshot() first, which is a picture with pixels; a compute texture's snapshot() is its numbers, and a texture wrapped as a picture has no pixels to read.",
                 key: "held on the GPU: \(call)")
    }

    /// The size a picture of `width` by `height` reaches the GPU at: its own,
    /// or, when a side is past the largest texture, the largest size of the same
    /// shape that fits.
    static func uploadSize(width: Int, height: Int) -> (width: Int, height: Int) {
        let longest = max(width, height)
        guard longest > maxSide else { return (width, height) }
        let scale = Double(maxSide) / Double(longest)
        return (max(1, min(maxSide, Int((Double(width) * scale).rounded()))),
                max(1, min(maxSide, Int((Double(height) * scale).rounded()))))
    }

    /// Say `message` to the developer once a run, on standard error: a size
    /// that was clamped, a picture drawn through a smaller copy.
    ///
    /// A message that carries a number a sketch can change every frame names a
    /// `key` for its kind: it is then said once for the kind, and the set of
    /// what was said stays small.
    static func noteOnce(_ message: String, key: String? = nil) {
        let isNew = notes.withLock { $0.insert(key ?? message).inserted }
        if isNew { FileHandle.standardError.write(Data("Ollin: \(message)\n".utf8)) }
    }

    /// Whether a note of this key, or with this text, was said.
    static func hasNoted(_ key: String) -> Bool { notes.withLock { $0.contains(key) } }

    /// How many notes were said, each kind or text once.
    static var notedCount: Int { notes.withLock { $0.count } }

    private static let notes = OSAllocatedUnfairLock<Set<String>>(initialState: [])

    // MARK: Pixel access

    /// Read or write one pixel's color. `(0, 0)` is the top-left; coordinates run
    /// to `(width - 1, height - 1)`. Reading out of range returns `.clear`; writing
    /// out of range does nothing — so a loop that strays off the edge is harmless.
    ///
    /// A write shows in the draws made after it. A draw made earlier in the same
    /// frame keeps the pixels it was given, so a picture drawn, written, and drawn
    /// again is two pictures; only a `Batch` made of it, which is drawn on frames
    /// to come, shows the picture as it is each time. The GPU texture rebuilds
    /// from the edited pixels, so author in `setup()` when you can rather than
    /// every frame. A picture holds each color beside its
    /// coverage, at eight bits a channel, so a color written reads back as
    /// written at every alpha, to the nearest step of `1/255`; one read from a
    /// 16-bit file, or made for a wider `ColorOutput`, holds finer steps, and
    /// for the wider output colors outside 0...1. A pixel with no
    /// coverage has no color: it reads `.clear` whatever was written there. An
    /// image the GPU holds (a layer's `image`, a compute texture, a live feed)
    /// has no pixels here: it reads `.clear` and ignores a write.
    public subscript(x: Int, y: Int) -> Color {
        get {
            // A GPU-backed image has no CPU pixels to read.
            guard x >= 0, x < width, y >= 0, y < height, hasCPUPixels else { return .clear }
            if holdsLight {
                let light = materializeLight(), i = (y * width + x) * 4
                guard i + 3 < light.count else { return .clear }
                return Image.color(ofLight: SIMD4(light[i], light[i + 1], light[i + 2], light[i + 3]), for: madeFor)
            }
            let buffer = materializePixels()
            let i = (y * width + x) * 4
            guard i + 3 < buffer.count, buffer[i + 3] > 0 else { return .clear }
            return Color(red: Double(buffer[i]) / 255, green: Double(buffer[i + 1]) / 255,
                         blue: Double(buffer[i + 2]) / 255, alpha: Double(buffer[i + 3]) / 255)
        }
        set {
            // A GPU-backed image draws its texture, so a write would never show.
            guard x >= 0, x < width, y >= 0, y < height, hasCPUPixels else { return }
            if drawn.frame != 0 { leaveToDraws() }
            let i = (y * width + x) * 4
            if !holdsLight, madeFor != .standard, newValue.isOutsideSRGB { holdAsLight() }
            if holdsLight {
                _ = materializeLight()
                guard i + 3 < (lightPixels?.count ?? 0) else { return }
                let light = Image.light(of: newValue, for: madeFor)
                lightPixels?[i] = light.x; lightPixels?[i + 1] = light.y
                lightPixels?[i + 2] = light.z; lightPixels?[i + 3] = light.w
                // The bytes read off the light, when something asked for them,
                // are of the picture before this write.
                pixelBytes = nil
                bufferIsOpaque = nil
            } else {
                _ = materializePixels()
                let (r, g, b, a) = Image.straightBytes(newValue)
                guard i + 3 < (pixelBytes?.count ?? 0) else { return }
                pixelBytes?[i] = r; pixelBytes?[i + 1] = g; pixelBytes?[i + 2] = b; pixelBytes?[i + 3] = a
                if a != 255 { bufferIsOpaque = false }
            }
            noteNumberWritten(at: i / 4)
            pixelsModified = true
            pixelGeneration += 1
            // A texture a reader asked small of before this write is made with
            // its levels again after it, and one nobody asked small of is not.
            // Only the first write after a texture was made carries the asking
            // over: the writes after it, until the next draw, have none to carry.
            // An asking no texture came of (a build that was refused) is let go.
            if cachedTexture != nil { readsSmall.color = askedSmall.color }
            if cachedLinearTexture != nil { readsSmall.data = askedSmall.data }
            askedSmall = (false, false)
            cachedTexture = nil
            cachedDeviceID = nil
            colorLevels = nil
            cachedLinearTexture = nil
            cachedLinearDeviceID = nil
            dataLevels = nil
        }
    }

    /// The picture's own RGBA8 buffer (straight, row-major, top-left origin),
    /// materialized on first access, or `nil` for a GPU-backed image, which has
    /// no CPU pixels. The bulk read for whole-image work that wants each
    /// pixel's color as it is, without paying the per-pixel `subscript`.
    func straightPixels() -> [UInt8]? {
        guard hasCPUPixels else { return nil }
        return materializePixels()
    }

    /// The picture's pixels as an 8-bit bitmap context holds them: RGBA8 with
    /// each color value multiplied by its coverage, or `nil` for a GPU-backed
    /// image. An opaque picture's are its own buffer, and so are the bytes of
    /// a picture handed over premultiplied and not read since; any other
    /// translucent picture's are made on each call. The bulk read of the
    /// whole-image transforms written against that layout (dithering, the
    /// sorts and carves), which divide the coverage back out where they want
    /// the color, and of anything that reads a picture as a map of numbers.
    func premultipliedPixels() -> [UInt8]? {
        guard hasCPUPixels else { return nil }
        if bufferIsPremultiplied, let pixelBytes { return pixelBytes }
        let straight = materializePixels()
        return hasOpaqueBuffer() ? straight : Image.premultipliedBytes(ofStraight: straight)
    }

    /// The picture's straight RGBA8 pixels for something that reads them once
    /// and lets them go (a copy at another size): the buffer when the picture
    /// holds one, and otherwise the file's pixels decoded for the caller and
    /// not kept, so a photograph resized once does not hold its pixels twice
    /// from then on. `nil` for a GPU-backed image.
    func straightPixelsOnce() -> [UInt8]? {
        guard hasCPUPixels else { return nil }
        return pixelBytes != nil ? materializePixels() : decodedStraightBytes()?.bytes
    }

    /// Whether the picture holds a CPU pixel buffer now: one made from bytes or
    /// written to always does, and a decoded one does once a pixel was read.
    var holdsPixelBuffer: Bool { pixelBytes != nil || lightPixels != nil }

    /// Whether no pixel of the picture is translucent, without keeping a
    /// buffer the picture did not already have: a decoded picture with no
    /// coverage channel is opaque unread, and one that has the channel is
    /// looked at through a bitmap that is let go.
    var isOpaquePicture: Bool {
        guard hasCPUPixels else { return false }
        if pixelBytes != nil { return hasOpaqueBuffer() }
        return Image.coverageIsFull(of: currentCGImage())
    }

    /// The bytes of a color texture `width` by `height` for this picture made
    /// smaller: a map's numbers resampled as numbers, which its texture takes
    /// as they are, and a picture's pixels resampled as light and weighed.
    private func fittedTextureBytes(width newWidth: Int, height newHeight: Int) -> [UInt8]? {
        if holdsNumbers {
            return premultipliedPixels().flatMap {
                Image.resampled($0, width: width, height: height, to: newWidth, newHeight, numbers: true)
            }
        }
        return resampledBytes(width: newWidth, height: newHeight).map(Image.weightedBytes(ofStraight:))
    }

    /// Whether no pixel of the buffer is translucent, looking once when
    /// nothing has said.
    private func hasOpaqueBuffer() -> Bool {
        if let bufferIsOpaque { return bufferIsOpaque }
        let opaque = pixelBytes?.withUnsafeBytes(Image.isOpaque) ?? true
        bufferIsOpaque = opaque
        return opaque
    }

    /// Whether the picture drawn is the file it was decoded from, untouched: the
    /// web recorder then carries the file's own bytes, which a browser decodes
    /// as the Mac did, instead of a re-encode of the pixels.
    var drawsSourceFile: Bool { sourceURL != nil && !pixelsModified && hasCPUPixels }

    /// Whether the picture drawn is a photograph out of a lossy file, untouched.
    /// When its file cannot be carried (it had to be turned upright, its colors
    /// are not sRGB's, a browser does not open it), a page carries a JPEG of it
    /// rather than every pixel exactly, at several times the size.
    var drawsLossyFile: Bool { comesFromLossyFile && !pixelsModified && hasCPUPixels }

    /// Build (once) and return the CPU RGBA8 buffer: the source `cgImage`
    /// drawn into a top-left-origin device-RGB bitmap, which for a picture
    /// with no translucent pixel is its straight bytes already. A picture that
    /// has any is read again as straight color, so an sRGB file's values
    /// arrive as stored at every coverage (the bitmap holds them multiplied by
    /// it, at eight bits) and a file in another space arrives converted; where
    /// that read is refused, the bitmap's bytes have the coverage divided back
    /// out.
    private func materializePixels() -> [UInt8] {
        if let pixelBytes {
            guard bufferIsPremultiplied else { return pixelBytes }
            // Bytes handed over premultiplied become the picture's straight
            // pixels here, on their first read. The textures already built
            // from them stand: it is the same picture.
            bufferIsPremultiplied = false
            if hasOpaqueBuffer() { return pixelBytes }
            let straight = Image.straightBytes(ofPremultiplied: pixelBytes)
            self.pixelBytes = straight
            return straight
        }
        // A bitmap that could not be made leaves the picture blank, as it
        // always has, for the readers that take a buffer whatever happens.
        let decoded = decodedStraightBytes()
            ?? ([UInt8](repeating: 0, count: Image.byteCount(width: width, height: height) ?? 0), false)
        pixelBytes = decoded.bytes
        bufferIsOpaque = decoded.isOpaque
        return decoded.bytes
    }

    /// The source `cgImage` as straight RGBA8, and whether no pixel of it is
    /// translucent: what `materializePixels()` keeps, made here and kept by
    /// nobody. `nil` when the bitmap the picture is drawn into could not be
    /// made, so a caller that makes a new picture of the bytes does not make
    /// a blank one and call it the file.
    ///
    /// A picture held as light is read here at eight bits in sRGB, each color
    /// held to what that can say, which is each pixel as the subscript has it.
    private func decodedStraightBytes() -> (bytes: [UInt8], isOpaque: Bool)? {
        let source: CGImage
        if holdsLight, pixelsModified || madeFor == .extended || cgImage.bitmapInfo.contains(.floatComponents) {
            guard let light = lightCGImage() else { return nil }
            source = light
        } else {
            source = cgImage
        }
        // A picture can name a size no memory holds (a source that makes its
        // pixels as they are asked for): it has no bytes to hand over.
        guard let count = Image.byteCount(width: width, height: height) else { return nil }
        let bytesPerRow = width * 4
        var buffer = [UInt8](repeating: 0, count: count)
        let drawn = buffer.withUnsafeMutableBytes { raw -> Bool in
            guard let base = raw.baseAddress,
                  let ctx = CGContext(data: base, width: width, height: height,
                                      bitsPerComponent: 8, bytesPerRow: bytesPerRow,
                                      space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            // No flip: this bitmap context lays out memory row 0 as the image's
            // *top* row, matching the CGImage's native orientation and `drawImage`.
            ctx.draw(source, in: CGRect(x: 0, y: 0, width: CGFloat(width), height: CGFloat(height)))
            return true
        }
        guard drawn else { return nil }
        var opaque = true
        if Image.carriesCoverage(source) {
            opaque = buffer.withUnsafeBytes(Image.isOpaque)
            if !opaque {
                if let straight = Image.straightBytes(of: source), straight.count == buffer.count {
                    buffer = straight
                } else {
                    buffer.withUnsafeMutableBufferPointer { Image.straighten($0) }
                }
            }
        }
        return (buffer, opaque)
    }

    /// Build (once) and return the light of a picture held as light. A bitmap
    /// that could not be made leaves the picture blank, as `materializePixels()`
    /// does.
    private func materializeLight() -> [Float16] {
        if let lightPixels { return lightPixels }
        let values = Image.lightBitmap(of: cgImage, for: madeFor).flatMap(Image.lightValues(of:))
            ?? [Float16](repeating: 0, count: Image.byteCount(width: width, height: height) ?? 0)
        lightPixels = values
        return values
    }

    /// The light of the picture for something that reads it once and lets it
    /// go: its own when it holds it, else the decode drawn for the caller and
    /// not kept. `nil` for a picture that is not held as light.
    func lightOnce() -> [Float16]? {
        guard holdsLight else { return nil }
        return lightPixels ?? Image.lightBitmap(of: cgImage, for: madeFor).flatMap(Image.lightValues(of:))
    }

    /// The light of a picture whose pixels were written or made here, or `nil`
    /// for one that still is its decode.
    var editedLight: [Float16]? { pixelsModified ? lightPixels : nil }

    /// Hold an 8-bit picture as light from here on: a color its bytes have no
    /// number for is about to be written to a picture made for an output that
    /// shows it.
    private func holdAsLight() {
        guard let bitmap = Image.lightBitmap(of: currentCGImage(), for: .extended),
              let values = Image.lightValues(of: bitmap) else { return }
        holdsLight = true
        lightPixels = values
        pixelBytes = nil
        bufferIsPremultiplied = false
        bufferIsOpaque = nil
    }

    /// The light of the picture as a `CGImage`.
    private func lightCGImage() -> CGImage? {
        if let lightPixels { return Image.makeCGImage(light: lightPixels, width: width, height: height) }
        return Image.lightBitmap(of: cgImage, for: madeFor)?.makeImage()
    }

    /// The color texture of a picture held as light, at the size it fits one:
    /// its values as they are, from the buffer when it has one and from the
    /// decode, drawn and let go, when it does not.
    private func lightTexture(width fitWidth: Int, height fitHeight: Int, leveled: Bool,
                              on device: MTLDevice) -> MTLTexture? {
        let fits = fitWidth == width && fitHeight == height
        if fits, lightPixels == nil {
            guard let bitmap = Image.lightBitmap(of: cgImage, for: madeFor), let data = bitmap.data else { return nil }
            return Image.lightTexture(from: data, rowBytes: bitmap.bytesPerRow, width: width, height: height,
                                      leveled: leveled, on: device)
        }
        guard let values = fits ? lightPixels : resampledLight(width: fitWidth, height: fitHeight) else { return nil }
        return values.withUnsafeBytes { raw in
            raw.baseAddress.flatMap {
                Image.lightTexture(from: $0, rowBytes: fitWidth * 8, width: fitWidth, height: fitHeight,
                                   leveled: leveled, on: device)
            }
        }
    }

    /// A `CGImage` over the pixel buffer as it stands, in the layout it is in.
    ///
    /// A picture held as light goes out at sixteen bits a channel, in sRGB or
    /// in Display P3, which any program reads, and one that may hold light past
    /// white as half floats, which are the only way to say it.
    private func bufferBackedCGImage() -> CGImage? {
        if holdsLight {
            guard let light = lightCGImage() else { return nil }
            switch madeFor {
            case .standard: return MapNumbers.sixteenBits(of: light)?.cgImage() ?? light
            case .wide: return Image.sixteenBitP3(of: light) ?? light
            case .extended: return light
            }
        }
        guard let pixelBytes else { return nil }
        return Image.makeCGImage(pixelBytes, width: width, height: height, premultiplied: bufferIsPremultiplied)
    }

    /// A `Color` as four `0...255` bytes, straight: its red, green, and blue,
    /// then its alpha. A color with no coverage is all zeros.
    private static func straightBytes(_ color: Color) -> (UInt8, UInt8, UInt8, UInt8) {
        let a = unitByte(clampUnit(color.alpha))
        guard a > 0 else { return (0, 0, 0, 0) }
        return (unitByte(clampUnit(color.red)), unitByte(clampUnit(color.green)),
                unitByte(clampUnit(color.blue)), a)
    }

    private static func clampUnit(_ v: Double) -> Double { max(0, min(1, v)) }
    private static func unitByte(_ v: Double) -> UInt8 { UInt8(max(0, min(255, (v * 255).rounded()))) }

    /// Build a top-left-origin `CGImage` over RGBA8 `buffer`: straight, the
    /// layout a picture holds, or premultiplied when the bytes are a bitmap's.
    static func makeCGImage(_ buffer: [UInt8], width: Int, height: Int, premultiplied: Bool = false) -> CGImage? {
        guard buffer.count == byteCount(width: width, height: height),
              let provider = CGDataProvider(data: Data(buffer) as CFData) else { return nil }
        let alpha: CGImageAlphaInfo = premultiplied ? .premultipliedLast : .last
        return CGImage(width: width, height: height,
                       bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4,
                       space: CGColorSpaceCreateDeviceRGB(),
                       bitmapInfo: CGBitmapInfo(rawValue: alpha.rawValue),
                       provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
    }
}

extension Sketch {
    /// Load an image from a file path, for `drawImage`. Throws a `FileError`
    /// when the file is not there or is not a picture. Call it in `setup()` and
    /// keep the result in a property, since decoding every frame is wasteful:
    /// `photo = try loadImage("photo.jpg")`. The picture keeps what this
    /// sketch's `colorOutput` can show. Sugar over
    /// `Image(contentsOf:maxSide:for:)`.
    public func loadImage(_ path: String) throws -> Image {
        try Image(contentsOf: URL(fileURLWithPath: path), for: colorOutput)
    }

    /// Load an image from a file path as a picture whose longer side is at
    /// most `maxSide` pixels: the way to bring in a photograph far larger than
    /// the canvas. Sugar over `Image(contentsOf:maxSide:for:)`.
    public func loadImage(_ path: String, maxSide: Int) throws -> Image {
        try Image(contentsOf: URL(fileURLWithPath: path), maxSide: maxSide, for: colorOutput)
    }

    /// Load an image from a file `url`. Sugar over
    /// `Image(contentsOf:maxSide:for:)`, with this sketch's `colorOutput`.
    public func loadImage(_ url: URL) throws -> Image {
        try Image(contentsOf: url, for: colorOutput)
    }

    /// Load an image from a file `url` as a picture whose longer side is at
    /// most `maxSide` pixels. Sugar over `Image(contentsOf:maxSide:for:)`.
    public func loadImage(_ url: URL, maxSide: Int) throws -> Image {
        try Image(contentsOf: url, maxSide: maxSide, for: colorOutput)
    }
}

/// How a picture meets a box it does not have the shape of.
///
/// The three answers to one question: the box has an aspect ratio, the picture
/// has another, and something has to give. Pass one to
/// ``Sketch/drawImage(_:in:fit:)``.
public enum ImageFit: Sendable, CaseIterable {
    /// Squash the picture to the box. Every pixel of both is used, and the
    /// picture's proportions are not kept. The default, and what
    /// `drawImage(_:in:)` does on its own.
    case stretch
    /// Keep the proportions and put the whole picture inside the box. The
    /// picture is centered, and the box is left showing along two of its edges.
    case contain
    /// Keep the proportions and cover the box completely. The picture is
    /// centered, and what runs past two of the edges is cropped away.
    case cover
}
