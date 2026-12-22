import Foundation
import Metal
import os
import simd

/// How many bits a layer keeps per channel. Every layer composites in linear
/// floating point. Half precision is plenty for a picture drawn once, and it
/// is the default for a layer made each frame and for a simulation field. Two
/// things want single precision. A layer that *sums* small values across
/// thousands of frames, since half float stops moving once a value's step
/// falls under its spacing (about one part in a thousand near 1). And a layer
/// that writes its own result back every frame, since a half float is stored
/// cut off, never rounded, and a loop compounds the half step each store
/// loses. So whatever keeps its own picture from one frame to the next keeps
/// single precision by default: a `Feedback`, a canvas kept with `noClear()`,
/// and an `Accumulator`'s running sum.
public enum LayerPrecision: Sendable, Equatable {
    /// Sixteen bits per channel (`rgba16Float`): the default for a layer made
    /// each frame and for a simulation field, and half the memory for a loop
    /// that does not need its light held.
    case float16
    /// Thirty-two bits per channel (`rgba32Float`): twice the memory, the
    /// precision a running sum keeps over any number of frames, and the
    /// precision a loop needs to hold its light. The default for a feedback
    /// layer and a kept canvas.
    case float32

    /// Whether this GPU can keep a loop in single precision: a feedback
    /// layer's pass and a kept canvas are multisampled, and their pictures are
    /// read back through a filtering sampler, and a GPU may do neither in that
    /// format. Every Mac this runs on does both. Read once from the system's
    /// default device; a variable only so a test can stand in a GPU that cannot.
    nonisolated(unsafe) static var gpuKeepsALoopInSinglePrecision: Bool = {
        guard let device = MTLCreateSystemDefaultDevice() else { return true }
        return device.supports32BitMSAA && device.supports32BitFloatFiltering
    }()

    var pixelFormat: MTLPixelFormat {
        switch self {
        case .float16: return .rgba16Float
        case .float32: return .rgba32Float
        }
    }
}

/// An off-screen layer a sketch draws into and then reads back: the substrate of
/// layered effects. Draw into it with `withTarget(_:)`, sample it as an `Image`
/// (`target.image`, composited with `drawImage`), or run a `Filter` over it
/// (`target.filtered(_:)`). It lives on the GPU: the texture is filled by the
/// renderer and sampled by later draws with no CPU round-trip.
///
/// ```swift
/// override func draw() {
///     let layer = makeRenderTarget()                 // a full-canvas off-screen layer
///     withTarget(layer) {
///         background(.black)
///         fill(.orange); drawCircle(width / 2, height / 2, 200)
///     }
///     let glow = layer.filtered(.bloom(amount: 1.4))
///     drawImage(layer.image, 0, 0)               // the sharp shape…
///     blendMode(.add)
///     drawImage(glow.image, 0, 0)                // …plus its glow, added as light
/// }
/// ```
///
/// Create a target inside `draw()`: it's a per-frame handle, recorded fresh each
/// frame, and the renderer reuses its GPU texture across frames behind the scenes.
/// A layer holds what this frame drew into it: one kept in a property starts
/// clear every frame, and is empty on a frame that draws nothing into it. A
/// picture that should last across frames belongs in a `Feedback`.
/// A reference type: it names a GPU resource, and `filtered(_:)` records work
/// against the drawer that made it.
public final class RenderTarget {

    /// The layer's logical size in canvas points: the size `image` draws at and
    /// the coordinate space `withTarget` geometry uses.
    public let width: Int
    public let height: Int

    /// Internal resolution as a fraction of the logical size (1 = full). Drop it
    /// below 1 to render a layer at fewer pixels: effects are fill-rate bound, so
    /// a blurred or glow layer rarely needs full resolution, and the result
    /// upsamples when drawn back. It sets how finely the layer is kept and
    /// nothing else: a filter's sizes are canvas pixels at any scale, so a blur
    /// of 8 is as wide and an outline of 4 as thick on a layer kept at half
    /// size. Clamped to a sane range.
    public let scale: Double

    /// Bits per channel in the backing texture (`makeRenderTarget(precision:)`).
    /// Half float by default; `.float32` for a layer whose values are sums.
    public let precision: LayerPrecision

    /// The Metal format `precision` names.
    var pixelFormat: MTLPixelFormat { precision.pixelFormat }

    /// How this target gets filled. A `.geometry` target is drawn into by a
    /// `withTarget` block; a `.generator` target is filled by a procedural pattern
    /// pass; a `.filter` target is the output of `filtered(_:)`, run from `input`;
    /// a `.combine` target is the output of `combined(with:_:)`, run from `base`
    /// modulated by `aux`; a `.feedback` target is a `Feedback` layer's per-frame
    /// write surface, filled like a `.geometry` target but into persistent
    /// ping-pong storage the renderer keeps across frames; an `.ocean` target is
    /// one frame of a wave field, filled by the spectrum pass, the inverse
    /// Fourier ladder, and the resolve; an `.accumulate` target is an
    /// `Accumulator`'s per-frame write surface, drawn like a `.geometry` target
    /// and then added into the running sum the renderer keeps across frames.
    /// Internal: the renderer reads it at render time.
    enum Origin {
        case geometry
        case generator(Generator)
        case filter(input: RenderTarget, filter: Filter)
        case combine(base: RenderTarget, aux: RenderTarget, op: Combine)
        case feedback(Owner<Feedback>)
        case simField(Owner<SimField>)
        case ocean(OceanRequest)
        case accumulate(Owner<Accumulator>)
    }

    /// The layers a filter or a combine reads (its input, or its base and its
    /// aux); empty for any other layer.
    var opInputs: [RenderTarget] {
        switch origin {
        // A filter reads the layer it is run over, and the slit scan a second
        // one when its delay map is a layer's picture.
        case let .filter(input, filter): return [input] + filter.layersRead
        case let .combine(base, aux, _): return [base, aux]
        default: return []
        }
    }

    /// The layer a `Feedback`, `SimField`, or `Accumulator` target writes for,
    /// held weakly. The layer owns its write target, so a strong reference back
    /// would keep both alive for the life of the process, and with them the
    /// storage the renderer keeps for the layer until its owner is gone. The
    /// drawer holds each owner it records until the frame is rendered, so a
    /// layer made and dropped inside `draw()` still draws that frame.
    struct Owner<Layer: AnyObject> {
        weak var layer: Layer?
        init(_ layer: Layer) { self.layer = layer }
    }

    /// The layer object this target's origin names, while it is alive.
    var owningLayer: AnyObject? {
        switch origin {
        case .feedback(let owner): owner.layer
        case .simField(let owner): owner.layer
        case .accumulate(let owner): owner.layer
        default: nil
        }
    }
    /// Settable so a `Feedback` can stamp its write layer with `.feedback(self)`
    /// once `self` exists (the layer is built before the back-reference is known).
    var origin: Origin

    /// The drawer that created this target, so `filtered(_:)` can record the effect
    /// op. Weak: the drawer outlives per-frame targets and owns the recording.
    weak var drawer: Drawer?

    /// The clear color for a drawn layer, set by `background(_:)` inside one of
    /// its blocks. Transparent at the start of every frame (the drawer resets it
    /// where the frame first opens the layer), so a layer holds what this frame
    /// drew into it and nothing a frame before set.
    var clearColor: Color = .clear

    /// Whether the renderer fills this layer on behalf of another: a layer's
    /// depth or normals, a feedback layer's last frame, an accumulator's mean or
    /// sum. Such a layer is never drawn into and is no entry of its own in the
    /// frame's fill order; it is ready when the layer it belongs to is.
    var isCarrier = false

    /// The layer whose depth or normals this carrier holds. Weak: the layer
    /// owns its carriers.
    weak var carrierOf: RenderTarget?

    /// Whether a block can draw into this layer: one a sketch made with
    /// `makeRenderTarget`, or the write surface of a feedback layer, a
    /// simulation field, or an accumulator. A filter's or a combine's result, a
    /// generated pattern, an ocean field, and a carrier are each made by the
    /// renderer from something else, and a block's drawing has nowhere to land.
    var takesDrawing: Bool {
        if isCarrier { return false }
        switch origin {
        case .geometry, .feedback, .simField, .accumulate: return true
        case .generator, .filter, .combine, .ocean: return false
        }
    }

    /// Whether this is a layer a sketch draws into for one frame: made by
    /// `makeRenderTarget`, with no storage the renderer carries across frames.
    /// On a frame that draws nothing into it, it is empty.
    var isPlainLayer: Bool {
        if case .geometry = origin { return !isCarrier }
        return false
    }

    /// The GPU texture the renderer fills for this target this frame, then later
    /// draws sample. Set during the render pass; `nil` before the frame renders.
    var texture: MTLTexture?

    /// What last filled this layer, for a plain layer: which renderer, in
    /// which run of the sketch, and for which of its frames. A handle's
    /// texture is the picture of the frame before only while the frame named
    /// here is the one before the frame being drawn; after that the texture
    /// may be another layer's (the window's pool gives it out again), or a
    /// run's that is over, and the handle lets it go
    /// (`MetalRenderer.letGoOfStaleLayers`).
    var filledBy: LayerFill?

    /// The frame this layer was made in (`Drawer.frameSerial`). A layer read in
    /// the frame that made it may be a per-frame handle, gone by the next
    /// frame, and its read is answered by the call that asked; a layer read in
    /// a later frame is one the sketch keeps, and is answered as itself
    /// (`LayerReadbackAsker`).
    let madeInFrame: Int

    /// This layer's own number, which no other layer ever has: what a read
    /// knows a kept layer by, where an address can pass to a layer made later.
    let serial: UInt64 = RenderTarget.serials.withLock { $0 += 1; return $0 }
    private static let serials = OSAllocatedUnfairLock<UInt64>(initialState: 0)

    /// Set during recording when 3D geometry (a mesh or point cloud) is drawn into
    /// this target. 3D needs a depth attachment to z-test correctly, so this both
    /// makes the target's pass carry depth *and* makes `depth` available. A pure-2D
    /// target leaves it false and allocates no depth, so the 2D path is untouched.
    var needsDepth = false

    /// Set during recording when a clip region (`withClip`) is pushed inside this
    /// target, so its pass carries a stencil attachment. An unclipped target
    /// allocates no stencil and its pass is byte-identical to before.
    var needsStencil = false

    /// The depth layer (`depth`), created lazily the first time it's read. Held here
    /// so the renderer can fill its texture from this target's resolved depth buffer.
    /// `nil` until accessed, so a 3D target you draw but never defocus pays only for
    /// its own occlusion, not the extra depth-resolve + normalize work.
    var depthLayer: RenderTarget?

    /// The view-space normal layer (`normals`), created lazily the first time it's
    /// read. Filled by the renderer's dedicated mesh-normal pass when a combine of the
    /// frame reads the layer's normals (`Drawer.asksNormals`),
    /// so a combine that needs a true surface normal (ambient occlusion) can sample it.
    /// `nil` until accessed, like `depthLayer`.
    var normalLayer: RenderTarget?

    /// Camera parameters captured when this layer is filled as a normalized depth layer,
    /// so a combine that reconstructs view-space geometry from the depth (ambient
    /// occlusion) can rebuild it. Stamped by the renderer alongside the depth normalize;
    /// `nil` on any other layer.
    var depthReconstruction: DepthReconstruction?

    /// Pixel dimensions of the backing texture (logical size × `scale`, at
    /// least 1 and at most `Image.maxSide`, which `fittedScale` holds the
    /// scale to).
    var pixelWidth: Int { RenderTarget.pixels(width, at: scale) }
    var pixelHeight: Int { RenderTarget.pixels(height, at: scale) }

    /// A layer's side in pixels at `scale`.
    static func pixels(_ side: Int, at scale: Double) -> Int {
        min(Image.maxSide, max(1, Int((Double(side) * scale).rounded())))
    }

    /// The scale a layer of `width` by `height` is kept at when `asked` is the
    /// scale it wants: `asked`, unless that puts the longer side past the
    /// largest texture once rounded to pixels, and then the scale that puts it
    /// exactly there. One scale for both axes, so what is drawn keeps its
    /// shape. A layer's own width and height are its coordinates and are never
    /// changed for this.
    static func fittedScale(_ asked: Double, width: Int, height: Int) -> Double {
        let longest = Double(max(1, width, height))
        guard (longest * asked).rounded() > Double(Image.maxSide) else { return asked }
        let fitted = Double(Image.maxSide) / longest
        Image.noteOnce("a layer of \(width) by \(height) at scale \(asked) is larger than a texture can be (\(Image.maxSide) pixels a side), so it is kept at scale \(fitted)",
                       key: "a layer past the largest texture")
        return fitted
    }

    /// The longest a layer's own side can be: what the largest texture holds
    /// at 0.05, the lowest scale a layer is kept at. Under it a fitted scale is
    /// never below that floor, and nothing that multiplies a layer's sides
    /// meets a number near the end of an `Int`.
    static let maxLogicalSide = Image.maxSide * 20

    /// The width and height a layer of the size asked for has: its own, each
    /// at least one, and when the longer is past `maxLogicalSide`, both made
    /// smaller in proportion until it is not.
    static func heldLogical(width: Int, height: Int) -> (width: Int, height: Int) {
        let w = max(1, width), h = max(1, height), longest = max(w, h)
        guard longest > maxLogicalSide else { return (w, h) }
        let scale = Double(maxLogicalSide) / Double(longest)
        Image.noteOnce("a layer of \(width) by \(height) is larger than a layer can be (\(maxLogicalSide) a side), so it is made smaller in the same shape",
                       key: "a layer past the largest texture")
        return (max(1, min(maxLogicalSide, Int((Double(w) * scale).rounded()))),
                max(1, min(maxLogicalSide, Int((Double(h) * scale).rounded()))))
    }

    init(width: Int, height: Int, scale: Double, drawer: Drawer?, origin: Origin = .geometry,
         precision: LayerPrecision = .float16) {
        (self.width, self.height) = RenderTarget.heldLogical(width: width, height: height)
        self.scale = RenderTarget.fittedScale(min(4, max(0.05, scale)), width: self.width, height: self.height)
        self.drawer = drawer
        self.origin = origin
        self.precision = precision
        madeInFrame = drawer?.frameSerial ?? -1
    }

    /// A layer's depth is the layer's: a handle to it that outlives the layer
    /// shows nothing, where it would otherwise go on naming a texture of the
    /// frame the layer was drawn in.
    deinit {
        depthLayer?.texture = nil
    }

    /// This layer as a drawable `Image`, for `drawImage`. The image resolves the
    /// target's GPU texture lazily at draw time, so it always reflects what was
    /// drawn into the layer this frame.
    public var image: Image { Image(renderTarget: self) }

    /// This target's per-pixel depth as a sampleable gray layer (0 near … 1 far),
    /// linear in depth along the camera's view axis between its near and far planes
    /// (not distance from the eye). Feed it to `.defocus` as the aux
    /// to defocus a real 3D scene by its own depth
    /// (`scene.combined(with: scene.depth, .defocus(...))`), or draw/filter it like
    /// any layer to visualize the scene's depth.
    ///
    /// Available only after 3D geometry was drawn into this target (the depth buffer
    /// the layer reads from doesn't exist otherwise). On a 2D-only target it stays
    /// empty, so the combine that reads it is a no-op.
    ///
    /// ```swift
    /// let scene = makeRenderTarget()
    /// withTarget(scene) {
    ///     camera(.perspective(eye: Vector3(0, 0, 6), target: .zero))
    ///     drawSphere(radius: 1)                       // 3D → depth captured
    /// }
    /// let dof = scene.combined(with: scene.depth, .defocus(focus: 0.4, maxBlur: 30))
    /// drawImage(dof.image, 0, 0)
    /// ```
    public var depth: RenderTarget {
        if let depthLayer { return depthLayer }
        let layer = RenderTarget(width: width, height: height, scale: scale, drawer: drawer)
        layer.isCarrier = true
        layer.carrierOf = self
        depthLayer = layer
        return layer
    }

    /// This target's per-pixel view-space surface normal as a sampleable layer, filled
    /// by the renderer's mesh-normal pass when the target captured 3D geometry. Internal
    /// plumbing: the ambient-occlusion combine reads it to occlude against a true normal
    /// rather than one reconstructed from depth. Like `depth`, it exists only after 3D
    /// was drawn into this target; on a 2D-only target it stays empty.
    var normals: RenderTarget {
        if let normalLayer { return normalLayer }
        let layer = RenderTarget(width: width, height: height, scale: scale, drawer: drawer)
        layer.isCarrier = true
        layer.carrierOf = self
        normalLayer = layer
        return layer
    }

    /// Run `filter` over this layer and return the result as a new layer, itself
    /// filterable, so effects chain (`layer.filtered(.bloom()).filtered(...)`).
    /// The work runs on the GPU during the frame's render; this just records it.
    public func filtered(_ filter: Filter) -> RenderTarget {
        drawer?.recordFilter(filter, of: self) ?? self
    }

    /// Combine this layer (the base) with `aux` using a two-input `op` — mask,
    /// displace, or mix — and return the result as a new layer, itself filterable
    /// and combinable, so multi-input effects chain like single-input ones
    /// (`scene.combined(with: mask, .mask()).filtered(.bloom())`). The result takes
    /// this layer's size and resolution; `aux` is sampled by normalized coordinates,
    /// so it may render at a different scale. Runs on the GPU at render time.
    public func combined(with aux: RenderTarget, _ op: Combine) -> RenderTarget {
        drawer?.recordCombine(self, aux, op) ?? self
    }

    /// The same combine with a feedback layer as the second input: what its
    /// block drew this frame (its `image`), read once the block is filled. On a
    /// frame that opens no block on it, that is what the last block drew.
    ///
    /// ```swift
    /// drawImage(scene.combined(with: trails, .mask()).image, 0, 0)   // the scene, where the trails are
    /// ```
    public func combined(with aux: Feedback, _ op: Combine) -> RenderTarget {
        combined(with: aux.combineLayer, op)
    }

    /// The same combine with an accumulator's running mean as the second input.
    public func combined(with aux: Accumulator, _ op: Combine) -> RenderTarget {
        combined(with: aux.combineLayer, op)
    }

    /// The same combine with a simulation field's state as the second input: a
    /// field as the map that displaces a picture, or the mask that reveals it.
    /// Like the field's `image`, reading it here keeps the field stepping.
    public func combined(with aux: SimField, _ op: Combine) -> RenderTarget {
        combined(with: aux.combineLayer, op)
    }
}

/// What filled a plain layer (`RenderTarget.filledBy`). A layer is only ever
/// named by frames of the drawer that made it, so the drawer needs no number
/// here.
struct LayerFill: Equatable {
    /// The renderer's own number (`MetalRenderer.serial`).
    var renderer: UInt64
    /// The run the layer's drawer was drawing (`Drawer.runSerial`).
    var run: Int
    /// The frame it was drawing (`Drawer.frameSerial`), which counts every
    /// frame the sketch draws, rendered or not.
    var frame: Int
}

/// The camera geometry needed to rebuild a view-space position from a normalized depth
/// layer (0 near … 1 far). A unified form for all three projections: `tanHalfFov*` are
/// the view-frustum half-extents at unit distance (perspective and the intrinsic pinhole
/// frustum) or the framed half-size (orthographic, where `isPerspective` is false and the
/// XY isn't scaled by distance); `principal*` shift the projection center for an off-axis
/// intrinsic frustum (0.5 for a centered one). View-space distance is `near + t·(far−near)`.
struct DepthReconstruction {
    var near: Float
    var far: Float
    var tanHalfFovX: Float
    var tanHalfFovY: Float
    var principalX: Float
    var principalY: Float
    var isPerspective: Bool
    /// The scene camera's view→clip and inverse view→world transforms, stamped so a
    /// combine that reprojects across frames (screen-space reflections' temporal
    /// resolve) can map a reconstructed view-space point to world and into the previous
    /// frame. Identity when the aux carries no camera; only the temporal pass reads
    /// them, so every other depth combine is unaffected.
    var viewProjection: simd_float4x4 = matrix_identity_float4x4
    var inverseView: simd_float4x4 = matrix_identity_float4x4
    /// How many blades the scene camera's iris has, stamped so the depth-of-field
    /// combine shapes its highlights like the opening the rest of the camera already
    /// uses. `0` (a round opening) whenever the aux carries no camera, which is what
    /// leaves a hand-drawn depth ramp round unless the call names a blade count itself.
    var apertureBlades: Int = 0

    /// A neutral default used when a depth combine reads an aux that carries no camera
    /// (a hand-drawn depth map): a centered 60° perspective over a 0.1 … 100 range, so the
    /// op still produces a plausible result rather than nothing.
    static let neutral = DepthReconstruction(
        near: 0.1, far: 100, tanHalfFovX: 0.5774, tanHalfFovY: 0.5774,
        principalX: 0.5, principalY: 0.5, isPerspective: true)

    init(near: Float, far: Float, tanHalfFovX: Float, tanHalfFovY: Float,
         principalX: Float, principalY: Float, isPerspective: Bool) {
        self.near = near; self.far = far
        self.tanHalfFovX = tanHalfFovX; self.tanHalfFovY = tanHalfFovY
        self.principalX = principalX; self.principalY = principalY
        self.isPerspective = isPerspective
    }

    /// Build the reconstruction for `camera` at a layer of `pixelWidth` × `pixelHeight`.
    /// Read from the lens the layer is drawn through, so a measured lens fitted into
    /// a layer of another shape, or one eye of a stereo pair, rebuilds the positions
    /// it drew.
    init(camera: Camera3D, pixelWidth: Int, pixelHeight: Int) {
        let aspect = Float(pixelWidth) / Float(max(1, pixelHeight))
        let camera = camera.drawable
        let lens = camera.lensTerms(aspect: Double(pixelWidth) / Double(max(1, pixelHeight)))
        near = Float(camera.near)
        far = Float(camera.measuredFar)   // what the layer's shares are shares of
        tanHalfFovX = Float(1 / lens.scaleX)
        tanHalfFovY = Float(1 / lens.scaleY)
        isPerspective = !lens.isFlat
        // Where the lens looks straight ahead, 0 to 1 across and down. A flat
        // camera's slide grows with the depth, which no one place can say.
        principalX = lens.isFlat ? 0.5 : Float((1 - lens.slideX) / 2)
        principalY = lens.isFlat ? 0.5 : Float((1 + lens.slideY) / 2)
        let view = camera.viewMatrix
        viewProjection = camera.projectionMatrix(aspect: Double(aspect)) * view
        inverseView = simd_inverse(view)
        apertureBlades = max(0, camera.apertureBlades)
    }
}

// MARK: - A layer as a feed

extension RenderTarget: VideoFeed {
    /// The layer's live image, so a layer stands wherever a feed does: drawn with
    /// `drawFrame(_:)`, and above all lighting a scene as its environment,
    /// `environment(.feed(layer))`, where a polished metal reflects what the layer
    /// holds, the sketch's own drawing wrapped round the scene. The bake reads the
    /// layer as it stands when the frame's environment resolves, so a scene
    /// reflects the layer a frame late at most.
    public var frame: Image? { image }
    /// The layer's size in canvas points.
    public var frameSize: Vector2? { Vector2(Double(width), Double(height)) }
    public var waitingMessage: String { "Waiting for the layer…" }
}
