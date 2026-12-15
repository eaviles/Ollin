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
    // rather than colors: a normal map's bytes must reach the shader raw, with
    // no sRGB decode on read. Kept separate so one image can serve both reads.
    private var cachedLinearTexture: MTLTexture?
    private var cachedLinearDeviceID: ObjectIdentifier?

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
    /// pixel access (RGBA8, premultiplied alpha, row-major, top-left origin).
    private var pixelBytes: [UInt8]?
    /// Set once a pixel is written (or for a blank image authored here): the GPU
    /// texture then builds from `pixelBytes` rather than the original `cgImage`,
    /// so edits show on the next `drawImage`.
    private var pixelsModified = false
    /// Counts the pixel writes, so a reader that carries the picture somewhere
    /// (the web recorder) can tell an edited image from the one it already
    /// holds without comparing the bytes.
    private(set) var pixelGeneration = 0

    /// The file this image was decoded from, when it came from one: what the
    /// web recorder carries in place of a re-encode, since a browser reads the
    /// same file.
    private(set) var sourceURL: URL?

    /// Wrap an already-decoded `CGImage`.
    public init(cgImage: CGImage) {
        self.cgImage = cgImage
        self.width = cgImage.width
        self.height = cgImage.height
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
        let (r, g, b, a) = Image.premultipliedBytes(color)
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
        self.pixelsModified = true
    }

    /// Wrap raw pixels: `bytes` is `width × height × 4` RGBA8, premultiplied
    /// alpha, row-major from the top-left — the layout the pixel `subscript`
    /// stores. The image takes the buffer as its own pixels (no decode, no
    /// conversion), so this is the fast lane for pixels produced in bulk by
    /// other code: the GPU texture uploads straight from the buffer.
    ///
    /// Throws a `FileError` of kind `unreadable`, with no path, when the bytes
    /// are not a picture of that size: a side of zero or less, or a count that
    /// is not `width × height × 4`. The sentence names both numbers. The bytes
    /// are already there, so a side may be past `maxSide`: such a picture keeps
    /// its size and is drawn through a copy that fits a texture, as a large
    /// file is.
    public init(width: Int, height: Int, premultipliedRGBA bytes: [UInt8]) throws {
        guard let count = Image.byteCount(width: width, height: height) else {
            throw FileError.unreadable(nil, "\(width) by \(height) pixels is not a size a picture has")
        }
        guard bytes.count == count else {
            throw FileError.unreadable(nil, "a picture of \(width) by \(height) pixels is \(count) bytes of RGBA, and \(bytes.count) were handed over")
        }
        guard let cgImage = Image.makeCGImage(bytes, width: width, height: height) else {
            throw FileError.unreadable(nil, "the bytes of a \(width) by \(height) picture could not be wrapped as one")
        }
        self.width = width
        self.height = height
        self.cgImage = cgImage
        self.pixelBytes = bytes
        self.pixelsModified = true
    }

    /// Decode an image file at `url` (PNG, JPEG, HEIC, TIFF, GIF: anything
    /// ImageIO reads). Throws a `FileError`: `missing` when no file is there,
    /// `unreadable` when its bytes are not a picture.
    public convenience init(contentsOf url: URL) throws {
        try self.init(contentsOf: url, limit: nil)
    }

    /// Decode an image file at `url` as a picture whose longer side is at most
    /// `maxSide` pixels, in the file's own proportions. The smaller picture is
    /// made by the system as it decodes, and it is what is kept: a
    /// 48-megapixel photograph loaded at `maxSide: 2048` holds 3 megapixels.
    /// A file already that small loads as it is, and nothing is ever enlarged.
    /// Throws as `init(contentsOf:)` does.
    public convenience init(contentsOf url: URL, maxSide: Int) throws {
        try self.init(contentsOf: url, limit: maxSide)
    }

    private convenience init(contentsOf url: URL, limit: Int?) throws {
        try FileError.requireFile(url)
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let decoded = Image.decode(source, maxSide: limit) else {
            throw FileError.unreadable(url, "is not a picture ImageIO can decode")
        }
        self.init(cgImage: decoded.image)
        // A smaller decode is not the file, so nothing that carries the
        // file's own bytes in the picture's place may reach for it.
        self.sourceURL = decoded.isWhole ? url : nil
    }

    /// Decode image file `data` (the bytes of a PNG, JPEG, and so on). Throws
    /// an `unreadable` `FileError` when the bytes are not a picture.
    public convenience init(data: Data) throws {
        try self.init(data: data, limit: nil)
    }

    /// Decode image file `data` as a picture whose longer side is at most
    /// `maxSide` pixels, as `init(contentsOf:maxSide:)` does for a file.
    public convenience init(data: Data, maxSide: Int) throws {
        try self.init(data: data, limit: maxSide)
    }

    private convenience init(data: Data, limit: Int?) throws {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let decoded = Image.decode(source, maxSide: limit) else {
            throw FileError.unreadable(nil, "these bytes are not a picture ImageIO can decode")
        }
        self.init(cgImage: decoded.image)
    }

    /// Decode a bundled image resource. `in:` has no default on purpose: a
    /// default argument would resolve to Ollin's own bundle, never the caller's,
    /// so pass `.module` from the sketch that bundles the asset. Throws a
    /// `FileError`, `missing` when the bundle holds no such resource.
    public convenience init(resource name: String, withExtension ext: String?, in bundle: Bundle) throws {
        try self.init(contentsOf: FileError.resource(name, withExtension: ext, in: bundle), limit: nil)
    }

    /// Decode a bundled image resource as a picture whose longer side is at
    /// most `maxSide` pixels, as `init(contentsOf:maxSide:)` does for a file.
    public convenience init(resource name: String, withExtension ext: String?, in bundle: Bundle,
                            maxSide: Int) throws {
        try self.init(contentsOf: FileError.resource(name, withExtension: ext, in: bundle), limit: maxSide)
    }

    /// The first picture `source` holds: whole, or at a longer side of at most
    /// `maxSide` when one is given and the picture is larger. The picture's own
    /// size decides, read off the picture and never off the file's properties,
    /// which a file may leave out. The smaller picture is made by ImageIO from
    /// the full one (never from a preview the file carries), with its rows in
    /// the order the file stores them, as the whole decode has them. `nil`
    /// when the bytes are not a picture.
    private static func decode(_ source: CGImageSource, maxSide: Int?) -> (image: CGImage, isWhole: Bool)? {
        // This does not decode the pixels: they are read when first drawn.
        guard let whole = CGImageSourceCreateImageAtIndex(source, 0, nil) else { return nil }
        guard let maxSide else { return (whole, true) }
        let limit = max(1, maxSide)
        if max(whole.width, whole.height) <= limit { return (whole, true) }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: limit,
            kCGImageSourceCreateThumbnailWithTransform: false,
        ]
        guard let small = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
            return nil
        }
        return (small, false)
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
    func texture(for device: MTLDevice) -> MTLTexture? {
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
        if let cachedTexture, cachedDeviceID == id { return cachedTexture }

        noteFittedCopy()

        // Edited or authored pixels upload straight from the buffer: it's already
        // the texture's byte layout (premultiplied RGBA8, top-left rows), so the
        // loader's decode, the context redraw, and the sRGB self-heal below are
        // all skipped. This is what keeps per-frame published images (a
        // segmentation matte) off the expensive path.
        if pixelsModified, let pixelBytes,
           let direct = Image.sRGBTexture(premultipliedRGBA: pixelBytes, width: width,
                                          height: height, on: device) {
            cachedTexture = direct
            cachedDeviceID = id
            return direct
        }

        // After a pixel write (or for a blank image authored in memory), upload the
        // edited buffer; otherwise upload the original decode unchanged.
        let source = (pixelsModified ? bufferBackedCGImage() : nil) ?? cgImage
        // Built by hand, never through the synchronous MetalKit loader. That
        // loader decodes on a dispatch worker and parks the caller on its own
        // semaphore until the worker runs; when every worker is already parked
        // (a test run with several blocking calls in flight), the main thread
        // waits forever, which is what the CI watchdog sampled on 2026-09-06.
        // Decoding here on the calling thread and blitting the mip chain on a
        // command buffer needs no worker at all. The hand path also settles two
        // things the loader got wrong for some sources: a context-made image
        // came back in a linear format holding sRGB bytes (everything washed out
        // lighter), and a straight-alpha PNG stayed straight while the pipeline
        // blends premultiplied (a translucent pixel drew too bright). The sRGB
        // format decodes each sample to linear on read, matching the renderer's
        // linear-light blending, and each mip level averages in that light.
        guard let texture = Image.sRGBTexture(from: source, on: device) else {
            return nil
        }
        cachedTexture = texture
        cachedDeviceID = id
        return texture
    }

    /// The Metal texture for this image sampled as *data* rather than color:
    /// the bytes reach the shader raw, with no sRGB decode on read. This is what
    /// a normal map (or any value-encoding map) must sample through, since
    /// decoding its bytes as color would bend every stored direction. Built and
    /// cached on first use, separately from the color texture, so one image can
    /// serve both reads. GPU-backed images pass their live texture through
    /// unchanged (a compute-written float texture is already linear data).
    func linearTexture(for device: MTLDevice) -> MTLTexture? {
        if let externalTexture { return externalTexture }
        if let computeTextureSource { return computeTextureSource.metalTexture(for: device) }
        if let renderTargetSource { return renderTargetSource.texture }

        let id = ObjectIdentifier(device)
        if let cachedLinearTexture, cachedLinearDeviceID == id { return cachedLinearTexture }

        noteFittedCopy()

        // Edited or authored pixels upload straight from the buffer, exactly like
        // the color path, but into the non-sRGB format so the bytes read back as
        // the values that were written.
        if pixelsModified, let pixelBytes,
           let direct = Image.linearTexture(rgba: pixelBytes, width: width,
                                            height: height, on: device) {
            cachedLinearTexture = direct
            cachedLinearDeviceID = id
            return direct
        }

        let source = (pixelsModified ? bufferBackedCGImage() : nil) ?? cgImage
        // By hand, for the reason the color path gives: the synchronous loader
        // can park the main thread forever under a busy dispatch pool. The bytes
        // go in as they are, into the linear format, so a value reads back as
        // the value that was stored. A value map needs its own mip chain as
        // much as a color one: without it a normal map keeps flickering at a
        // distance the base color has stopped flickering at, which reads as
        // sparkle. The levels average the stored values (no sRGB decode), and
        // the fragment renormalizes the bent normal, so a shortened average
        // direction stays a direction.
        guard let texture = Image.linearTexture(from: source, on: device) else {
            return nil
        }
        cachedLinearTexture = texture
        cachedLinearDeviceID = id
        return texture
    }

    /// Upload RGBA8 `bytes` as a plain `.rgba8Unorm` texture: the bytes pass
    /// through verbatim and read back as the same values. The data twin of
    /// `sRGBTexture(premultipliedRGBA:...)` below.
    ///
    /// One level, no mip chain: this is the path a sketch that writes pixels
    /// takes *every frame*, and building the chain there costs about 0.7 ms a
    /// frame at canvas size to smooth a read that a full-size image never makes.
    /// The decoded-once paths above, which is where a mesh's maps come from,
    /// carry the chain.
    private static func linearTexture(rgba bytes: [UInt8], width: Int,
                                      height: Int, on device: MTLDevice) -> MTLTexture? {
        // Past the largest texture there is no verbatim upload: the caller goes
        // on to the route that fits the picture to one.
        guard width <= maxSide, height <= maxSide else { return nil }
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .rgba8Unorm, width: width, height: height, mipmapped: false)
        descriptor.usage = .shaderRead
        descriptor.storageMode = ollinUploadStorageMode
        guard let texture = device.makeTexture(descriptor: descriptor) else { return nil }
        bytes.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            texture.replace(region: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0,
                            withBytes: base, bytesPerRow: width * 4)
        }
        return texture
    }

    /// Upload premultiplied RGBA8 `bytes` as an `.rgba8Unorm_srgb` texture: the
    /// bytes pass through verbatim, and each sample decodes sRGB → linear on
    /// read. The fast path for buffer-backed pixels: no decode, no redraw, and
    /// one level for the reason stated above.
    private static func sRGBTexture(premultipliedRGBA bytes: [UInt8], width: Int,
                                    height: Int, on device: MTLDevice) -> MTLTexture? {
        // Past the largest texture there is no verbatim upload: the caller goes
        // on to the route that fits the picture to one.
        guard width <= maxSide, height <= maxSide else { return nil }
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .rgba8Unorm_srgb, width: width, height: height, mipmapped: false)
        descriptor.usage = .shaderRead
        descriptor.storageMode = ollinUploadStorageMode
        guard let texture = device.makeTexture(descriptor: descriptor) else { return nil }
        bytes.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            texture.replace(region: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0,
                            withBytes: base, bytesPerRow: width * 4)
        }
        return texture
    }

    /// Upload `source` as a `.bgra8Unorm_srgb` texture by hand: draw it into a
    /// premultiplied BGRA sRGB bitmap (the byte layout the texture stores) and
    /// copy the rows in. The one way a color image reaches the GPU; see
    /// `texture(for:)` for why the MetalKit loader is not used.
    private static func sRGBTexture(from source: CGImage, on device: MTLDevice) -> MTLTexture? {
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

        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .bgra8Unorm_srgb, width: width, height: height, mipmapped: true)
        descriptor.usage = .shaderRead
        descriptor.storageMode = ollinUploadStorageMode
        guard let texture = device.makeTexture(descriptor: descriptor) else { return nil }
        texture.replace(region: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0,
                        withBytes: bytes, bytesPerRow: bytesPerRow)
        Image.fillSmallerLevels(of: texture, on: device)
        return texture
    }

    /// Upload `source` as a `.rgba8Unorm` texture by hand: draw it into an RGBA
    /// bitmap in the image's *own* color space, so no conversion touches the
    /// stored values, and copy the rows in. The data twin of
    /// `sRGBTexture(from:on:)`, with a mip chain for the reason
    /// `linearTexture(for:)` gives. A source in a space that is not RGB (gray,
    /// indexed) draws through device RGB instead, since a 32-bit RGBA context
    /// needs an RGB space to draw into.
    private static func linearTexture(from source: CGImage, on device: MTLDevice) -> MTLTexture? {
        let (width, height) = uploadSize(width: source.width, height: source.height)
        let bytesPerRow = width * 4
        let own = source.colorSpace.flatMap { $0.model == .rgb ? $0 : nil }
        let space = own ?? CGColorSpaceCreateDeviceRGB()
        guard let context = CGContext(data: nil, width: width, height: height,
                                      bitsPerComponent: 8, bytesPerRow: bytesPerRow, space: space,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
                                          | CGBitmapInfo.byteOrder32Big.rawValue),
              let bytes = context.data else { return nil }
        if width != source.width || height != source.height { context.interpolationQuality = .high }
        context.draw(source, in: CGRect(x: 0, y: 0, width: width, height: height))

        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .rgba8Unorm, width: width, height: height, mipmapped: true)
        descriptor.usage = .shaderRead
        descriptor.storageMode = ollinUploadStorageMode
        guard let texture = device.makeTexture(descriptor: descriptor) else { return nil }
        texture.replace(region: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0,
                        withBytes: bytes, bytesPerRow: bytesPerRow)
        Image.fillSmallerLevels(of: texture, on: device)
        return texture
    }

    /// Fill a hand-built texture's smaller levels. The MetalKit loader used to
    /// run this blit itself for the textures it made; every texture is uploaded
    /// by hand now, and asks for it here. An sRGB format averages each level in linear light (a black-and-white
    /// checker comes back 188, not 128), so a level agrees with the light the
    /// renderer blends in.
    private static func fillSmallerLevels(of texture: MTLTexture, on device: MTLDevice) {
        guard texture.mipmapLevelCount > 1,
              let queue = levelQueue(for: device),
              let buffer = queue.makeCommandBuffer(),
              let blit = buffer.namedBlitEncoder() else { return }
        blit.generateMipmaps(for: texture)
        blit.endEncoding()
        buffer.commit()
        buffer.waitUntilCompleted()
    }

    /// The command queue the level builds share on `device`. A queue is made
    /// once and kept: a picture's first draw used to make one of its own, and a
    /// sketch that loads a few hundred pictures made a few hundred queues.
    private static func levelQueue(for device: MTLDevice) -> MTLCommandQueue? {
        levelQueues.withLockUnchecked { queues in
            let id = ObjectIdentifier(device)
            if let queue = queues[id], queue.device === device { return queue }
            let queue = device.makeCommandQueue()
            queue?.label = "Ollin picture levels"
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
    /// A write shows wherever the picture is drawn in the frame it is made in,
    /// draws recorded before the write included: the frame is drawn after
    /// `draw()` returns, from the pixels as they stand then. The GPU texture
    /// rebuilds from the edited pixels, so author in `setup()` when you can
    /// rather than every frame. Colors pass through the image's premultiplied
    /// storage at eight bits, so a translucent color written and read back can
    /// shift: by a step of `1/255` near full alpha, and by more as alpha falls,
    /// since a channel multiplied by a small alpha has few levels left. An image the GPU
    /// holds (a layer's `image`, a compute texture, a live feed) has no pixels
    /// here: it reads `.clear` and ignores a write.
    public subscript(x: Int, y: Int) -> Color {
        get {
            // A GPU-backed image has no CPU pixels to read.
            guard x >= 0, x < width, y >= 0, y < height, hasCPUPixels else { return .clear }
            let buffer = materializePixels()
            let i = (y * width + x) * 4
            let a = Double(buffer[i + 3]) / 255
            guard a > 0 else { return .clear }
            // Un-premultiply (straight = premultiplied / alpha); clamp for rounding.
            return Color(red:   min(1, Double(buffer[i])     / 255 / a),
                         green: min(1, Double(buffer[i + 1]) / 255 / a),
                         blue:  min(1, Double(buffer[i + 2]) / 255 / a),
                         alpha: a)
        }
        set {
            // A GPU-backed image draws its texture, so a write would never show.
            guard x >= 0, x < width, y >= 0, y < height, hasCPUPixels else { return }
            _ = materializePixels()
            let (r, g, b, a) = Image.premultipliedBytes(newValue)
            let i = (y * width + x) * 4
            pixelBytes?[i] = r; pixelBytes?[i + 1] = g; pixelBytes?[i + 2] = b; pixelBytes?[i + 3] = a
            pixelsModified = true
            pixelGeneration += 1
            cachedTexture = nil
            cachedDeviceID = nil
            cachedLinearTexture = nil
            cachedLinearDeviceID = nil
        }
    }

    /// The premultiplied RGBA8 pixel buffer (row-major, top-left origin),
    /// materialized on first access, or `nil` for a GPU-backed image, which has
    /// no CPU pixels. The bulk read for whole-image transforms (dithering), so
    /// they can walk bytes instead of paying the per-pixel `subscript`.
    func premultipliedPixels() -> [UInt8]? {
        guard hasCPUPixels else { return nil }
        return materializePixels()
    }

    /// Whether the picture drawn is the file it was decoded from, untouched: the
    /// web recorder then carries the file's own bytes, which a browser decodes
    /// as the Mac did, instead of a re-encode of the pixels.
    var drawsSourceFile: Bool { sourceURL != nil && !pixelsModified && hasCPUPixels }

    /// Build (once) and return the CPU RGBA8 buffer, drawing the source `cgImage`
    /// into a top-left-origin, premultiplied, device-RGB bitmap.
    private func materializePixels() -> [UInt8] {
        if let pixelBytes { return pixelBytes }
        let bytesPerRow = width * 4
        var buffer = [UInt8](repeating: 0, count: bytesPerRow * height)
        buffer.withUnsafeMutableBytes { raw in
            guard let base = raw.baseAddress,
                  let ctx = CGContext(data: base, width: width, height: height,
                                      bitsPerComponent: 8, bytesPerRow: bytesPerRow,
                                      space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return }
            // No flip: this bitmap context lays out memory row 0 as the image's
            // *top* row, matching the CGImage's native orientation and `drawImage`.
            ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: CGFloat(width), height: CGFloat(height)))
        }
        pixelBytes = buffer
        return buffer
    }

    /// A `CGImage` over the edited pixel buffer, for re-uploading after writes.
    private func bufferBackedCGImage() -> CGImage? {
        guard let pixelBytes else { return nil }
        return Image.makeCGImage(pixelBytes, width: width, height: height)
    }

    /// A straight RGBA `Color` premultiplied into four `0...255` bytes.
    private static func premultipliedBytes(_ color: Color) -> (UInt8, UInt8, UInt8, UInt8) {
        let a = clampUnit(color.alpha)
        return (unitByte(clampUnit(color.red)   * a),
                unitByte(clampUnit(color.green) * a),
                unitByte(clampUnit(color.blue)  * a),
                unitByte(a))
    }

    private static func clampUnit(_ v: Double) -> Double { max(0, min(1, v)) }
    private static func unitByte(_ v: Double) -> UInt8 { UInt8(max(0, min(255, (v * 255).rounded()))) }

    /// Build a top-left-origin `CGImage` over RGBA8 premultiplied `buffer`.
    static func makeCGImage(_ buffer: [UInt8], width: Int, height: Int) -> CGImage? {
        guard buffer.count == byteCount(width: width, height: height),
              let provider = CGDataProvider(data: Data(buffer) as CFData) else { return nil }
        return CGImage(width: width, height: height,
                       bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4,
                       space: CGColorSpaceCreateDeviceRGB(),
                       bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                       provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
    }
}

extension Sketch {
    /// Load an image from a file path, for `drawImage`. Throws a `FileError`
    /// when the file is not there or is not a picture. Call it in `setup()` and
    /// keep the result in a property, since decoding every frame is wasteful:
    /// `photo = try loadImage("photo.jpg")`. Sugar over `Image(contentsOf:)`.
    public func loadImage(_ path: String) throws -> Image {
        try Image(contentsOf: URL(fileURLWithPath: path))
    }

    /// Load an image from a file path as a picture whose longer side is at
    /// most `maxSide` pixels: the way to bring in a photograph far larger than
    /// the canvas. Sugar over `Image(contentsOf:maxSide:)`.
    public func loadImage(_ path: String, maxSide: Int) throws -> Image {
        try Image(contentsOf: URL(fileURLWithPath: path), maxSide: maxSide)
    }

    /// Load an image from a file `url`. Sugar over `Image(contentsOf:)`.
    public func loadImage(_ url: URL) throws -> Image {
        try Image(contentsOf: url)
    }

    /// Load an image from a file `url` as a picture whose longer side is at
    /// most `maxSide` pixels. Sugar over `Image(contentsOf:maxSide:)`.
    public func loadImage(_ url: URL, maxSide: Int) throws -> Image {
        try Image(contentsOf: url, maxSide: maxSide)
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
