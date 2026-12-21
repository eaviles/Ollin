import Foundation
import Metal

/// A layer that keeps a running **mean** of what is drawn into it, frame after
/// frame: the substrate of progressive light accumulation, where every frame
/// scatters another pass of faint samples and the picture is the average of all
/// of them so far. The renderer keeps the sum in single-precision float (and a
/// frame's pass too, when it is light particles alone) and the number of passes
/// beside it, and `image` hands back the mean, so the picture *converges* as
/// passes pile up rather than brightening without end. That is the difference
/// between this and a `noClear()` canvas, which only ever adds.
///
/// ```swift
/// var light: Accumulator!
/// override func setup() { light = makeAccumulator() }   // make once, store it
///
/// override func draw() {
///     background(.black)
///     withAccumulator(light) {                           // one pass of samples
///         blendMode(.add)
///         drawParticles(spray, style: .light)
///     }
///     drawImage(light.developed(exposure: 40).image, 0, 0)   // the mean, printed
/// }
/// ```
///
/// A pass is one visit to the block; a block that draws several passes' worth
/// of samples says so with `withAccumulator(_:passes:_:)`, and the mean divides
/// by the passes counted. `reset()` starts the average over, which is what a
/// moved camera or a turned lens wants (`LineSpray` does it for you).
///
/// Like `Feedback`, it's **persistent**: create it once in `setup()` and hold it.
/// Its identity is what ties one frame's sum to the next; make a fresh one each
/// `draw()` and it never converges. A reference type for the same reason
/// `RenderTarget` is: it names GPU resources the renderer fills.
public final class Accumulator {

    /// The layer's logical size in canvas points: the size `image` draws at and
    /// the coordinate space a `withAccumulator` block uses.
    public let width: Int
    public let height: Int

    /// Internal resolution as a fraction of the logical size (1 = full), like
    /// `RenderTarget.scale`. Clamped to a sane range.
    public let scale: Double

    /// How many bits per channel a frame's pass is drawn in. The running sum is
    /// single precision whatever this says; what it decides is the pass that is
    /// added to it. Half float, the default, is plenty for a pass of paint or of
    /// a few hundred faint marks. A pass that piles thousands of faint shapes
    /// onto one pixel wants `.float32`: half float stops adding a shape once the
    /// pixel holds about two thousand times what the shape brings, so five
    /// thousand squares of one ten-thousandth leave an eighth where they should
    /// leave a half, and in single precision the pass keeps every one, at twice
    /// the memory. On a GPU that cannot multisample a single-precision layer the
    /// pass stays half float.
    public let precision: LayerPrecision

    /// How many passes the running sum holds so far: what `image` divides by. It
    /// counts at record time, so a sketch can read it in the same `draw()` that
    /// added a pass. Zero before the first block, and zero after a `reset()`
    /// called ahead of the frame's block; a `reset()` called after the block
    /// leaves the passes that block added, since they are the fresh mean's first.
    /// A frame that was drawn and never reached the GPU (a window with no
    /// surface to give that refresh) is taken back out when the next one is
    /// recorded, so the count stays the passes the sum really holds.
    public private(set) var passes: Int = 0

    /// The drawer that owns the recording. Weak: the drawer outlives per-frame
    /// work; the sketch owns the `Accumulator`.
    weak var drawer: Drawer?

    /// This frame's write surface: the block's geometry lands here (a transient
    /// layer the renderer clears every frame), and the renderer then adds it into
    /// the persistent sum. Tagged `.accumulate(self)` so the renderer routes it.
    ///
    /// A pass of light particles alone (a `LineSpray`'s, or `drawParticles`
    /// with `.light`) is drawn single-sample in single precision, which their
    /// own coverage allows and every Apple GPU can blend: one frame's pass can
    /// pile many thousands of faint samples onto a pixel (a line in focus puts
    /// every one of its points on a few), and half float stops adding a sample
    /// once the pixel holds one to two thousand times what that sample brings,
    /// so in half float an in-focus dot of sixteen thousand points keeps a
    /// twentieth of its light. Anything else drawn here takes the multisampled
    /// pass every layer has, in the accumulator's `precision`.
    let writeLayer: RenderTarget

    /// A read-only texture carrier the renderer points at the mean each frame,
    /// so `image` resolves to it. Not drawn into; reused so `image` is a steady
    /// handle.
    let meanLayer: RenderTarget

    /// The same carrier for the raw sum, for a sketch that would rather divide
    /// in its own shader.
    let sumLayer: RenderTarget

    /// Set by `reset()`, consumed by the renderer at the next encode: the sum is
    /// zeroed before this frame's pass is added.
    var needsClear = true

    /// The passes the most recent block asked to add, read by the renderer when
    /// it divides. Kept beside `passes` so a second encode of one frame (a frame
    /// grab) divides by the same count.
    var passesAtRecord: Int = 0

    /// The frame the most recent block was recorded in (`Drawer.frameSerial`),
    /// and the passes that frame's blocks have added: what a `reset()` later in
    /// the same `draw()` keeps.
    private var recordedFrame = -1
    private var passesThisFrame = 0

    /// The passes recorded that the renderer has not added to the sum yet:
    /// this frame's, until its pass is encoded. Passes still here when another
    /// frame is recorded belonged to a frame that never drew, and are not in
    /// the sum the mean divides.
    private var passesNotYetAdded = 0

    /// Pixel dimensions of the backing textures (logical size × `scale`, ≥ 1).
    var pixelWidth: Int { RenderTarget.pixels(width, at: scale) }
    var pixelHeight: Int { RenderTarget.pixels(height, at: scale) }

    init(width: Int, height: Int, scale: Double, drawer: Drawer?,
         precision: LayerPrecision = .float16) {
        // The size and the scale its layers are kept at, so each pair is one.
        (self.width, self.height) = RenderTarget.heldLogical(width: width, height: height)
        self.scale = RenderTarget.fittedScale(min(4, max(0.05, scale)), width: self.width, height: self.height)
        self.precision = precision
        self.drawer = drawer
        self.writeLayer = RenderTarget(width: self.width, height: self.height,
                                       scale: self.scale, drawer: drawer, precision: precision)
        self.meanLayer = RenderTarget(width: self.width, height: self.height,
                                      scale: self.scale, drawer: drawer)
        self.sumLayer = RenderTarget(width: self.width, height: self.height,
                                     scale: self.scale, drawer: drawer, precision: .float32)
        self.meanLayer.isCarrier = true
        self.sumLayer.isCarrier = true
        self.writeLayer.origin = .accumulate(.init(self))
        drawer?.noteKeepsAPicture(self, through: [writeLayer, meanLayer, sumLayer])
    }

    /// The running mean, as a drawable `Image`: the sum so far over the passes
    /// so far, linear light. Composite it with `drawImage`, or print it with
    /// `developed(exposure:ground:)`. Resolves the renderer's mean texture lazily
    /// at draw time.
    public var image: Image { meanLayer.image }

    /// The raw running sum (single-precision float), for a sketch that divides
    /// by `passes` in a shader of its own.
    public var sum: Image { sumLayer.image }

    /// The mean through a `Filter`, returning a new layer to composite: the
    /// same effects substrate every layer uses. The running state stays untouched.
    public func filtered(_ filter: Filter) -> RenderTarget { meanLayer.filtered(filter) }

    /// The mean as the base of a two-input `Combine`, with `aux` as the second
    /// input, returning a new layer as `RenderTarget.combined(with:_:)` does.
    /// The running state stays untouched.
    public func combined(with aux: RenderTarget, _ op: Combine) -> RenderTarget {
        meanLayer.combined(with: aux, op)
    }

    /// The same combine with another persistent layer as the second input: a
    /// feedback layer's picture of this frame, an accumulator's mean, or a
    /// simulation field's state, as `RenderTarget.combined(with:_:)` takes them.
    public func combined(with aux: Feedback, _ op: Combine) -> RenderTarget {
        meanLayer.combined(with: aux.combineLayer, op)
    }
    /// The same combine with an accumulator's running mean as the second input.
    public func combined(with aux: Accumulator, _ op: Combine) -> RenderTarget {
        meanLayer.combined(with: aux.combineLayer, op)
    }
    /// The same combine with a simulation field's state as the second input.
    public func combined(with aux: SimField, _ op: Combine) -> RenderTarget {
        meanLayer.combined(with: aux.combineLayer, op)
    }

    /// The layer a combine reads when this accumulator is one of its two
    /// inputs: the running mean, the picture `image` shows.
    var combineLayer: RenderTarget { meanLayer }

    /// The mean printed as a picture: scaled by `exposure`, rolled off by the
    /// Reinhard curve, and laid on `ground`, which is added after the curve as a
    /// display color (see `Filter.develop(exposure:ground:)`). Composite the
    /// result with `drawImage(light.developed(exposure: 40).image, 0, 0)`.
    public func developed(exposure: Double, ground: Color = .black) -> RenderTarget {
        meanLayer.filtered(.develop(exposure: exposure, ground: ground))
    }

    /// Start the average over: the frame it is called in begins a fresh sum.
    /// Call it when the scene, the camera, or the lens moved, since the samples
    /// drawn before no longer describe the picture. It means the same wherever
    /// in `draw()` it is called: this frame's block is the fresh mean's first
    /// pass whether the block comes after the call or came before it. Called
    /// between frames (from an input hook), the next block is the first.
    public func reset() {
        needsClear = true
        // The renderer clears the sum and then adds this frame's pass, so a
        // block already recorded in this `draw()` is counted, and nothing else.
        let alreadyDrawn = drawer.map { $0.isFrameOpen && $0.frameSerial == recordedFrame } ?? false
        passes = alreadyDrawn ? passesThisFrame : 0
        passesNotYetAdded = passes
        passesAtRecord = passes
    }

    /// Record one visit to the block in the frame numbered `frame`: `count`
    /// passes join the sum. Called by the drawer as the block opens, so `passes`
    /// reads right inside it.
    func notePasses(_ count: Int, frame: Int) {
        if frame != recordedFrame {
            // The frame before this one recorded passes the renderer never
            // added: it was not drawn, so they are not in the sum.
            passes = max(0, passes - passesNotYetAdded)
            passesNotYetAdded = 0
            recordedFrame = frame
            passesThisFrame = 0
        }
        // A block is `mostPassesInABlock` at most, so these sums stay far
        // inside an `Int` for longer than any run lasts; they are held at the
        // largest count all the same, rather than stopping the program.
        let count = min(max(0, count), Accumulator.mostPassesInABlock)
        passesThisFrame = Accumulator.sum(passesThisFrame, count)
        passes = Accumulator.sum(passes, count)
        passesNotYetAdded = Accumulator.sum(passesNotYetAdded, count)
        passesAtRecord = passes
    }

    /// The most passes one block counts as. The mean divides by the passes
    /// counted, and the count has to stay a number it can be taken back from
    /// when a frame is recorded and never drawn.
    static let mostPassesInABlock = 1 << 24

    /// Two pass counts added, held at the largest an `Int` holds.
    private static func sum(_ a: Int, _ b: Int) -> Int {
        let (total, overflow) = a.addingReportingOverflow(b)
        return overflow ? .max : total
    }

    /// The renderer added this frame's pass to the sum: every pass recorded so
    /// far is in it.
    func notePassesAdded() {
        passesNotYetAdded = 0
    }

    /// A run starts over: the mean, the sum, and the count are the run
    /// before's. Nothing shows them and no pass is counted until a block adds
    /// one, which the renderer lays into a sum made new.
    func startOverWithTheRun() {
        writeLayer.texture = nil
        meanLayer.texture = nil
        sumLayer.texture = nil
        needsClear = true
        passes = 0
        passesAtRecord = 0
        passesThisFrame = 0
        passesNotYetAdded = 0
        recordedFrame = -1
    }

    /// The renderer made the sum anew (the first frame, or a renderer that is
    /// not the one the passes so far were added by): it holds nothing, so only
    /// the passes still to be added count, and they are the mean's first.
    func noteSumMadeNew() {
        needsClear = true
        passes = passesNotYetAdded
        passesAtRecord = passes
    }
}

extension Accumulator: StartsOverWithARun {}
