import Metal

/// A layer that remembers itself across frames: the substrate of previous-frame
/// feedback. Each frame you read last frame's content (`previous`), transform it
/// (fade, zoom, rotate, offset), and draw new content on top; the result becomes
/// next frame's `previous`. That read-transform-write loop is what makes trails,
/// tunnels, and video-feedback looks, and it's what an off-screen `RenderTarget`
/// can't do alone: a target is a per-frame handle, while a feedback layer keeps a
/// ping-pong pair of textures the renderer carries from one frame to the next.
///
/// ```swift
/// var trail: Feedback!
/// override func setup() { trail = makeFeedback() }   // make once, store it
///
/// override func draw() {
///     background(.black)
///     withFeedback(trail) { prev in              // prev = last frame's content
///         scale(1.01); rotate(0.003)             // zoom + spin the old frame
///         tint(.init(white: 1, alpha: 0.96))     // gentle decay
///         drawImage(prev, 0, 0)
///         noTint()
///         fill(.white); drawCircle(mouseX, mouseY, 12)
///     }
///     drawImage(trail.image, 0, 0)               // composite the result to canvas
/// }
/// ```
///
/// Unlike `makeRenderTarget()` (a per-frame handle), a `Feedback` is **persistent**:
/// create it once in `setup()` and hold it. Its identity is what ties this frame's
/// write to last frame's read: make a fresh one each `draw()` and it never builds
/// up. A reference type, for the same reason `RenderTarget` is: it names GPU
/// resources the renderer fills.
public final class Feedback {

    /// The layer's logical size in canvas points: the size `image`/`previous` draw
    /// at and the coordinate space a `withFeedback` block uses.
    public let width: Int
    public let height: Int

    /// Internal resolution as a fraction of the logical size (1 = full), like
    /// `RenderTarget.scale`: drop it below 1 for a cheaper, softer feedback layer.
    /// Clamped to a sane range.
    public let scale: Double

    /// Bits per channel in the ping-pong pair (`makeFeedback(precision:)`), and
    /// in whatever a filter or a combine makes from the layer. Single precision
    /// by default, which holds a fade to its gain and a mean to its value; a
    /// loop in `.float16` loses a little every frame, since a half float is
    /// stored cut off. On a GPU that cannot multisample and filter single
    /// precision the layer keeps half float whatever was asked, and this says
    /// so.
    public let precision: LayerPrecision

    /// The drawer that owns the recording, so a `withFeedback` block records against
    /// it. Weak: the drawer outlives per-frame work; the sketch owns the `Feedback`.
    weak var drawer: Drawer?

    /// This frame's write surface: a `RenderTarget` whose `texture` the renderer sets
    /// to the **back** buffer each frame (where the block's geometry lands). Reused
    /// across frames (stable identity), so `image` is a steady handle. Tagged
    /// `.feedback(self)` so the renderer routes it to persistent ping-pong storage.
    let writeLayer: RenderTarget

    /// A read-only texture carrier whose `texture` the renderer sets to the **front**
    /// buffer (last frame's content) each frame. Not drawn into and not in the
    /// drawer's `renderTargets` list; it only resolves `previous` to a sampleable
    /// image. Reused across frames so `previous` is a steady handle.
    let previousLayer: RenderTarget

    /// Pixel dimensions of the backing textures (logical size × `scale`, ≥ 1): the
    /// size the renderer allocates the ping-pong pair at.
    var pixelWidth: Int { RenderTarget.pixels(width, at: scale) }
    var pixelHeight: Int { RenderTarget.pixels(height, at: scale) }

    init(width: Int, height: Int, scale: Double, drawer: Drawer?,
         precision: LayerPrecision = .float32) {
        // The size and the scale its layers are kept at, so each pair is one.
        (self.width, self.height) = RenderTarget.heldLogical(width: width, height: height)
        self.scale = RenderTarget.fittedScale(min(4, max(0.05, scale)), width: self.width, height: self.height)
        // The loop draws through a multisampled pass and is read back through a
        // filtering sampler, so single precision needs a GPU that does both.
        let precision = LayerPrecision.gpuKeepsALoopInSinglePrecision ? precision : .float16
        self.precision = precision
        self.drawer = drawer
        self.writeLayer = RenderTarget(width: self.width, height: self.height,
                                       scale: self.scale, drawer: drawer, precision: precision)
        self.previousLayer = RenderTarget(width: self.width, height: self.height,
                                          scale: self.scale, drawer: drawer, precision: precision)
        self.previousLayer.isCarrier = true
        // Stamp the write layer now that `self` exists, so the renderer can recover
        // this `Feedback` (and its persistent textures) from the recorded target.
        self.writeLayer.origin = .feedback(.init(self))
        drawer?.noteKeepsAPicture(self, through: [writeLayer, previousLayer])
    }

    /// Last frame's content, as a drawable/transformable `Image`. The image you read,
    /// fade, and move inside the block; also what `withFeedback` hands in as `prev`.
    /// Resolves the renderer's front texture lazily at draw time. On a frame that
    /// opens no block on the layer, it is what the last block drew. Reading it
    /// waits on nothing, so another layer can draw it whatever the order of the
    /// frame's blocks.
    public var previous: Image { previousLayer.image }

    /// This frame's written content, as an `Image`, to composite onto the canvas
    /// with `drawImage`. Resolves the renderer's back texture lazily at draw time.
    /// On a frame that opens no block on the layer, it is what the last block drew.
    public var image: Image { writeLayer.image }

    /// This frame's written content through a `Filter`, returning a new layer to
    /// composite: bloom the trails, recolor them through a gradient map, the same
    /// effects substrate every layer uses. The filter reads the written result; the
    /// persistent state the loop carries forward stays untouched.
    public func filtered(_ filter: Filter) -> RenderTarget { writeLayer.filtered(filter) }

    /// This frame's written content as the base of a two-input `Combine`, with
    /// `aux` as the second input: mask the trails by another layer, displace them
    /// by a field, mix them with a scene. Returns a new layer to composite or
    /// filter further, exactly as `RenderTarget.combined(with:_:)` does; the
    /// persistent state the loop carries forward stays untouched.
    ///
    /// ```swift
    /// drawImage(trails.combined(with: lit, .mask(channel: .alpha)).image, 0, 0)
    /// ```
    public func combined(with aux: RenderTarget, _ op: Combine) -> RenderTarget {
        writeLayer.combined(with: aux, op)
    }

    /// The same combine with another persistent layer as the second input: a
    /// feedback layer's picture of this frame, an accumulator's mean, or a
    /// simulation field's state, as `RenderTarget.combined(with:_:)` takes them.
    public func combined(with aux: Feedback, _ op: Combine) -> RenderTarget {
        writeLayer.combined(with: aux.combineLayer, op)
    }
    /// The same combine with an accumulator's running mean as the second input.
    public func combined(with aux: Accumulator, _ op: Combine) -> RenderTarget {
        writeLayer.combined(with: aux.combineLayer, op)
    }
    /// The same combine with a simulation field's state as the second input.
    public func combined(with aux: SimField, _ op: Combine) -> RenderTarget {
        writeLayer.combined(with: aux.combineLayer, op)
    }

    /// The layer a combine reads when this feedback layer is one of its two
    /// inputs: this frame's written content, the picture `image` shows.
    var combineLayer: RenderTarget { writeLayer }
}

/// Something a sketch holds that keeps a picture on the GPU from one frame to
/// the next. A run started over begins from nothing whichever of these the
/// sketch still holds, so each is told when one starts (`Drawer.beginRun`),
/// ahead of `setup()`: it lets go of whatever would show, count, or read the
/// run before. The renderer drops the storage itself when it meets the run.
protocol StartsOverWithARun: AnyObject {
    func startOverWithTheRun()
}

extension Feedback: StartsOverWithARun {
    func startOverWithTheRun() {
        writeLayer.texture = nil
        previousLayer.texture = nil
    }
}
