import Foundation
import simd
import COllinShaders

/// A number the spray keeps at zero or above: a value below zero, or one that is
/// not a number at all, is zero. Applied wherever one is given and wherever one
/// is set afterward, so a count or the GPU never meets anything else.
private func heldAtZeroOrAbove(_ value: Double) -> Double {
    value.isFinite ? max(0, value) : 0
}

/// One line of light for a `LineSpray`: a segment in world space with light at
/// each end and a weight. A pass scatters points along it, each point carrying
/// the line's share of light, so over many passes the line adds up to exactly
/// its `light` however many points draw it (the average of `light` and
/// `endLight` where the two differ, since the points carry the blend).
///
/// The light is linear RGB radiance, the numbers a lighting calculation ends
/// with, so a sketch that works in light hands it over as it is. A line named
/// as a tone and a brightness converts on the way in: `color: .orange,
/// intensity: 2` is the line whose light is `Color.orange.linearRGB * 2`.
public struct SprayLine: Sendable, Equatable {
    /// The segment's ends, world space.
    public var start: Vector3
    public var end: Vector3
    /// The light at `start`: linear RGB radiance emitted per pass, with no
    /// ceiling, so a line can shine well past white. `endLight` is the light at
    /// `end`, and the points between carry the blend.
    public var light: SIMD3<Double>
    public var endLight: SIMD3<Double>
    /// How many points this line gets beside the others, at the same light
    /// whatever the count. Under length sampling it scales the line's share of
    /// the pass relative to its length (2 draws twice the points, at half the
    /// light each). Under per-line sampling it is the share of `n` the line
    /// draws: 0.5 draws half of them, rounded and never fewer than one, and `n`
    /// is the most any line draws, so a weight past 1 draws `n`. A faint line
    /// can ask for fewer points this way, and a weight that changes every frame
    /// rebuilds nothing. Never below zero: a negative weight, or one that is not
    /// a number, is zero.
    public var weight: Double {
        didSet { weight = heldAtZeroOrAbove(weight) }
    }

    /// A line carrying `light` (linear RGB radiance per pass) at its start and
    /// `endLight` at its end; `endLight` defaults to `light`.
    public init(from start: Vector3, to end: Vector3,
                light: SIMD3<Double>, endLight: SIMD3<Double>? = nil,
                weight: Double = 1) {
        self.start = start
        self.end = end
        self.light = light
        self.endLight = endLight ?? light
        self.weight = heldAtZeroOrAbove(weight)
    }

    /// A line named as a tone and a brightness: `color` (an sRGB `Color`) times
    /// `intensity` (a linear multiplier) becomes the light at the start, and
    /// `endColor` times `endIntensity` the light at the end, each defaulting to
    /// the start's. `SprayLine(from: a, to: b)` is a white line at intensity 1.
    public init(from start: Vector3, to end: Vector3,
                color: Color = .white, endColor: Color? = nil,
                intensity: Double = 1, endIntensity: Double? = nil,
                weight: Double = 1) {
        self.init(from: start, to: end,
                  light: color.linearRGB * intensity,
                  endLight: (endColor ?? color).linearRGB * (endIntensity ?? intensity),
                  weight: weight)
    }

    /// The segment's length in world units.
    public var length: Double { start.distance(to: end) }

    /// Whether the line carries no light at either end. It has nothing to
    /// deposit, so a pass gives it no points at all.
    var isDark: Bool { light == .zero && endLight == .zero }
}

/// A flat surface in the spray, sampled over its area.
///
/// Where a ``SprayLine`` is a wire, a quad is a face: the parallelogram spanned
/// by two edges from one corner. Its points land anywhere on it, so a scene
/// made of quads is a scene of surfaces rather than a wireframe of one.
///
/// ```swift
/// SprayQuad(corner: Vector3(-1, 0, -1),
///           edge1: Vector3(2, 0, 0), edge2: Vector3(0, 0, 2),
///           color: .white, intensity: 0.6)   // a lit floor, two units square
/// ```
///
/// The light follows the same rule a line's does: `light` is the **whole quad's**
/// radiance per pass, not a brightness per unit of area. Scaling a quad spreads
/// the same light over more surface rather than making it brighter, so a scene
/// that works in light per unit area multiplies by its own extent on the way in.
public struct SprayQuad: Sendable, Equatable {
    /// The corner the two edges run from, world space.
    public var corner: Vector3
    /// One edge from `corner`. With `edge2` it spans the surface.
    public var edge1: Vector3
    /// The other edge from `corner`.
    public var edge2: Vector3
    /// Linear RGB radiance emitted per pass over the whole quad, with no
    /// ceiling, so a quad can shine well past white.
    public var light: SIMD3<Double>
    /// The patch of the spray's ``LineSpray/picture`` this quad reads, in
    /// `0...1` across it, or nil to read none and stand on its `light` alone.
    /// While the spray has no picture a patch reads nothing either.
    public var pictureBounds: Rectangle?
    /// How many points this quad gets beside the others, as a line's
    /// ``SprayLine/weight`` is: under length sampling its share relative to its
    /// area, under per-line sampling the share of `n` it draws, `n` the most.
    /// Never below zero, as a line's is.
    public var weight: Double {
        didSet { weight = heldAtZeroOrAbove(weight) }
    }

    /// A quad carrying `light` (linear RGB radiance per pass) over its surface.
    public init(corner: Vector3, edge1: Vector3, edge2: Vector3,
                light: SIMD3<Double>, pictureBounds: Rectangle? = nil, weight: Double = 1) {
        self.corner = corner
        self.edge1 = edge1
        self.edge2 = edge2
        self.light = light
        self.pictureBounds = pictureBounds
        self.weight = heldAtZeroOrAbove(weight)
    }

    /// A quad named as a tone and a brightness: `color` (an sRGB `Color`) times
    /// `intensity` (a linear multiplier) becomes its light.
    public init(corner: Vector3, edge1: Vector3, edge2: Vector3,
                color: Color = .white, intensity: Double = 1,
                pictureBounds: Rectangle? = nil, weight: Double = 1) {
        self.init(corner: corner, edge1: edge1, edge2: edge2,
                  light: color.linearRGB * intensity, pictureBounds: pictureBounds, weight: weight)
    }

    /// The surface's area in world units, the length of the cross product of
    /// its two edges. A quad whose edges are parallel has none.
    public var area: Double { edge1.cross(edge2).length }

    /// Whether the quad carries no light, so a pass gives it no points.
    var isDark: Bool { light == .zero }
}

/// The shape a lens scatters light through: the hole an out-of-focus highlight
/// takes the form of.
///
/// A sample is pushed to a random spot inside the aperture, so the aperture is
/// what a point of light too far from focus turns into. The default is round,
/// which is the ball every lens here scattered in before there was a choice.
/// An iris of straight blades gives the polygonal highlight a real camera does:
/// six blades for the hexagonal sparkle, five for the pentagon, three for a
/// triangle, and enough of them to be round again.
///
/// ```swift
/// spray.bokeh.aperture = .blades(6)                    // hexagonal sparkles
/// spray.bokeh.aperture = .blades(count: 5, rotation: .pi / 10)
/// ```
///
/// A shape no number of straight blades describes is drawn or loaded instead:
/// ``picture(_:)`` takes any `Image`, which is as readily a small render target
/// a sketch drew its own iris into as a file it loaded. Nothing is bundled.
///
/// ```swift
/// let iris = makeRenderTarget(width: 128, height: 128)
/// withTarget(iris) {
///     background(.black)
///     fill(.white)
///     drawPolygon((0 ..< 6).map { ... })
/// }
/// spray.bokeh.aperture = .picture(iris.image)
/// ```
///
/// Unchecked rather than checked `Sendable` because a drawn or loaded aperture
/// is an `Image`, which is a reference the main actor owns. The lens travels
/// with the spray, and a `LineSpray` is main-actor bound, so the reference
/// never crosses to another thread. Two pictures are the same aperture when
/// they are the same picture: the same `Image`, or two values that show one
/// layer, which is what a layer's `image` hands back each time it is read.
public enum Aperture: @unchecked Sendable, Equatable {
    /// The round default: a uniform spot in a ball, the scatter every picture
    /// made before there was a choice.
    case round
    /// An iris of `count` straight blades, turned by `rotation` radians
    /// counterclockwise on the canvas. Three or more; below that there is no
    /// shape to scatter in and it reads round.
    ///
    /// The polygon has the area of the circle a round opening of the same
    /// `strength` reaches, so a count of blades changes a highlight's shape
    /// and not its light or the area it covers.
    /// Unturned, a light past the plane of focus has the middle of an edge on
    /// its left, so an odd count points a corner to the right: the way round
    /// the canvas camera's blur and a traced export draw the same iris. A
    /// light nearer than the plane of focus is turned half around, as a lens
    /// turns it.
    case blades(count: Int, rotation: Double)
    /// A shape drawn or loaded: the image is read across the aperture, and a
    /// sample's light is multiplied by what it finds, so white passes and black
    /// stops. Only the red channel is read, since a mask has one number, and
    /// it is read as light: a file's gray of 128 passes 0.22 of the light, the
    /// gray it is when the picture is drawn.
    ///
    /// A light past the plane of focus takes the picture's shape the way the
    /// picture is drawn, its top at the top, and a light nearer than the plane
    /// of focus takes it turned half around, as a lens turns it. A layer the
    /// sketch draws is read as drawn this frame.
    case picture(Image)

    /// An iris of `count` straight blades, unturned: `.blades(6)` is the
    /// hexagonal highlight.
    public static func blades(_ count: Int) -> Aperture { .blades(count: count, rotation: 0) }

    /// How the kernel reads it: the blade count, or zero for round and for a
    /// picture, which the kernel tells apart by whether one is bound.
    var bladeCount: Int {
        guard case .blades(let count, _) = self else { return 0 }
        return count >= 3 ? count : 0
    }

    /// The turn on the blades, radians; a turn that is not a number is none.
    var rotation: Double {
        guard case .blades(_, let rotation) = self, rotation.isFinite else { return 0 }
        return rotation
    }

    /// The mask this aperture reads, if it is one.
    var picture: Image? {
        guard case .picture(let image) = self else { return nil }
        return image
    }

    public static func == (a: Aperture, b: Aperture) -> Bool {
        switch (a, b) {
        case (.round, .round):
            return true
        case (.blades(let aCount, let aTurn), .blades(let bCount, let bTurn)):
            // A turn that is not a number is no turn, as the lens reads it,
            // and so equals itself: a lens set once does not read as changed
            // every frame after.
            return aCount == bCount && (aTurn.isFinite ? aTurn : 0) == (bTurn.isFinite ? bTurn : 0)
        case (.picture(let aImage), .picture(let bImage)):
            return aImage.isSamePicture(as: bImage)
        default:
            return false
        }
    }
}

/// The lens a `LineSpray` scatters through: how far the plane of focus sits, how
/// fast the blur grows away from it, and how the light fades with distance.
///
/// Every sample is pushed to a random spot inside a ball whose radius is
/// `strength × defocus^power`, never smaller than `minSize`, where `defocus` is
/// the sample's distance from the focal plane along the camera's axis. Summing
/// millions of those samples *is* the blur: a line on the focal plane stays
/// crisp, one far from it dissolves, and nothing is filtered afterward.
///
/// Every number here is zero or above. One given or set below zero, or one that
/// is not a number, is zero.
public struct Bokeh: Sendable, Equatable {
    /// Distance from the camera to the plane of focus, along the view axis, in
    /// world units.
    public var focalDistance: Double {
        didSet { focalDistance = heldAtZeroOrAbove(focalDistance) }
    }
    /// The ball's radius per unit of defocus (world units per world unit): the
    /// aperture, in effect. At 0 nothing blurs with distance and every sample
    /// scatters in the `minSize` ball alone; with both at 0 the lens is a
    /// pinhole.
    public var strength: Double {
        didSet { strength = heldAtZeroOrAbove(strength) }
    }
    /// The smallest ball a sample scatters in, world units, so a line exactly in
    /// focus still has a body rather than a hairline.
    public var minSize: Double {
        didSet { minSize = heldAtZeroOrAbove(minSize) }
    }
    /// The exponent the defocus distance takes before `strength` scales it. 1
    /// grows the blur in proportion to distance; 1.5 keeps the region near focus
    /// crisper and lets far things dissolve faster.
    public var power: Double {
        didSet { power = heldAtZeroOrAbove(power) }
    }
    /// How fast light fades away from the focal plane: each sample's light is
    /// multiplied by `exp(-attenuation × defocus)`. 0 keeps every sample at full
    /// light.
    public var attenuation: Double {
        didSet { attenuation = heldAtZeroOrAbove(attenuation) }
    }
    /// The shape light scatters through, round unless told otherwise. See
    /// ``Aperture``.
    public var aperture: Aperture = .round

    public init(focalDistance: Double, strength: Double = 0.05, minSize: Double = 0.015,
                power: Double = 1, attenuation: Double = 0, aperture: Aperture = .round) {
        self.aperture = aperture
        self.focalDistance = heldAtZeroOrAbove(focalDistance)
        self.strength = heldAtZeroOrAbove(strength)
        self.minSize = heldAtZeroOrAbove(minSize)
        self.power = heldAtZeroOrAbove(power)
        self.attenuation = heldAtZeroOrAbove(attenuation)
    }
}

/// Lines of light rendered as depth of field: the sandpainting lens.
///
/// Give it an array of `SprayLine`s once. Each frame, `drawLineSpray` scatters a
/// pass of points along them on the GPU (each point a fresh spot in its own
/// equal piece of its line, then a fresh spot in the bokeh ball around it,
/// projected through the sketch's camera), adds them as light into an
/// `Accumulator`, and the running mean converges into a photograph with a real
/// lens: lines on the focal plane sharp, the rest dissolved into bokeh, no blur
/// filter anywhere. Print it with `developed`.
///
/// ```swift
/// var spray: LineSpray!
/// override func setup() {
///     spray = makeLineSpray(lines, sampling: .byLength(pointsPerPass: 50_000), passesPerFrame: 5)
///     spray.bokeh = Bokeh(focalDistance: 49, strength: 0.095)
/// }
/// override func draw() {
///     camera(.orbiting(radius: 49, azimuth: -0.46, elevation: -0.42, fieldOfView: 20 * .pi / 180))
///     drawLineSpray(spray)                                   // one frame of passes
///     drawImage(spray.developed(exposure: 500, ground: Color(hex: 0x151010)).image, 0, 0)
/// }
/// ```
///
/// Moving the camera or turning the lens restarts the average on its own: the
/// samples drawn before no longer describe the picture. `passes` says how far
/// the picture has converged. A scene that moves hands its new lines to
/// `setLines(_:)` each frame; that restarts the average too, and it is built to
/// be called every frame (nothing is allocated while the lines keep their point
/// counts, and the same lines again cost nothing at all).
///
/// Persistent, like the `Accumulator` it owns: create it once in `setup()` and
/// hold it. A spray is drawn once a frame; a second `drawLineSpray` of the same
/// one in the same frame draws nothing, and `passesPerFrame` is how a frame
/// asks for more.
@MainActor
public final class LineSpray {

    /// How a pass distributes its points over the lines.
    public enum Sampling: Sendable, Equatable {
        /// Every line gets up to `n` points per pass, whatever its length: all
        /// `n` at its default weight of 1, and the share its `weight` names
        /// below that.
        case perLine(Int)
        /// A pass's `pointsPerPass` points are shared out by length (times each
        /// line's `weight`), at least one per line, so a long line is drawn as
        /// densely as a short one.
        case byLength(pointsPerPass: Int)

        /// Whether a pass lays the lit primitives' slots end to end, leaving the
        /// dark ones out of the records, rather than naming each point's
        /// primitive in a table.
        var packsLitPrimitives: Bool {
            if case .perLine = self { return true }
            return false
        }

        /// The same sampling with its number held between one point and the
        /// most a frame scatters, which is what a spray keeps.
        var held: Sampling {
            switch self {
            case .perLine(let n):
                return .perLine(min(max(1, n), LineSpray.mostPointsInAFrame))
            case .byLength(let n):
                return .byLength(pointsPerPass: min(max(1, n), LineSpray.mostPointsInAFrame))
            }
        }
    }

    /// The lens. Changing it restarts the average.
    public var bokeh: Bokeh

    /// A picture the quads read, or nil. Each ``SprayQuad`` names the patch of
    /// it that belongs to the quad through `pictureBounds`, and its light is
    /// multiplied by what it finds there, so a photograph or a sheet of glyphs
    /// becomes an object made of light for the lens to throw out of focus.
    ///
    /// The texels are read as light, the same units a quad's own `light` is
    /// in and what the picture shows when it is drawn: a file's colors are
    /// decoded on the way, so its gray of 128 is 0.22 of white, and a layer or
    /// a kernel's output is read as it stands. A patch reads its own texels
    /// and none of its neighbor's on a sheet: the read is held half a texel
    /// inside the patch's edges, as a part of a picture drawn with
    /// `drawImage(_:in:source:)` is, so a patch thinner than a texel reads its
    /// middle. A picture whose rows run from the bottom is read the way it is
    /// drawn. Changing the picture
    /// restarts the average, and so does
    /// writing its pixels; a layer the sketch draws is read as drawn this
    /// frame, and naming the same layer again each frame changes nothing. A
    /// layer whose drawing changes is the sketch's to `reset()`, since the
    /// spray cannot see what was drawn into it.
    public var picture: Image? {
        didSet {
            switch (picture, oldValue) {
            case (nil, nil): return
            case let (now?, before?) where now.isSamePicture(as: before): return
            default: break
            }
            pictureSource = picture.map { ImageComputeTexture($0, readsLight: true) }
            sceneEdits &+= 1
            reset()
        }
    }

    /// The picture as the dispatch binds it, built once when it is set rather
    /// than wrapped again every frame.
    private var pictureSource: ImageComputeTexture?

    /// What the quads read while the spray has no picture: one white texel, so
    /// a quad that names a patch stands on its own light.
    private static let noPicture: ImageComputeTexture? =
        Image(width: 1, height: 1, premultipliedRGBA: [255, 255, 255, 255]).map { ImageComputeTexture($0) }

    /// The aperture's mask, bound the same way. Rebuilt when the lens changes
    /// to an aperture drawn or loaded rather than described by a blade count.
    private var apertureSource: ImageComputeTexture?
    /// The aperture the mask was built for, so it is wrapped again only when
    /// the lens actually changed shape.
    private var apertureShape: Aperture = .round

    /// The diameter, in canvas points, each sample's light spreads over. The total
    /// light is the same at any size (a wider point is dimmer), so this softens
    /// the grain without changing the exposure. 1 is the reference's one-pixel
    /// point and the cheapest to draw. Always a size above zero: one set at or
    /// below it is the smallest a point is drawn at, and one that is not a
    /// number is 1.
    public var pointSize: Double = 1 {
        didSet { pointSize = pointSize.isFinite ? max(LineSpray.smallestPoint, pointSize) : 1 }
    }

    /// The smallest diameter a point is drawn at, canvas points.
    static let smallestPoint = 1e-3

    /// Passes drawn per frame: more converge faster and cost proportionally.
    /// At least one, and no more than the points a frame scatters, since a
    /// pass of any light is a point at least.
    public var passesPerFrame: Int {
        didSet { passesPerFrame = LineSpray.heldPasses(passesPerFrame) }
    }

    /// A pass count held between one and the most points a frame scatters.
    static func heldPasses(_ passes: Int) -> Int {
        min(max(1, passes), mostPointsInAFrame)
    }

    /// The lines, as given.
    public private(set) var lines: [SprayLine]

    /// The quads, as given. Empty unless a scene has surfaces in it.
    public private(set) var quads: [SprayQuad] = []

    /// How the points are shared out. Its number is held between one point and
    /// the most a frame scatters.
    public let sampling: Sampling

    /// The running mean the passes converge into.
    public let accumulator: Accumulator

    /// Passes accumulated so far (`accumulator.passes`).
    public var passes: Int { accumulator.passes }

    /// The running mean as an `Image`, linear light: the picture before printing.
    public var image: Image { accumulator.image }

    /// The mean printed: scaled by `exposure`, rolled off through the Reinhard
    /// curve, and laid on `ground` (see `Filter.develop(exposure:ground:)`).
    public func developed(exposure: Double, ground: Color = .black) -> RenderTarget {
        accumulator.developed(exposure: exposure, ground: ground)
    }

    /// Start the average over. Called for you when the camera, the lens, the
    /// lines, or the point size change.
    public func reset() { accumulator.reset() }

    /// Replace the lines (a scene that moves between frames). Restarts the
    /// average when the lines changed; the same lines again leave it alone, so
    /// a sketch that rebuilds its scene every draw still converges under a
    /// settled export. Cheap to call every frame: while every line keeps its
    /// point count (always under `.perLine`, and under `.byLength` while the
    /// lengths round to the same shares) the point table is kept and the line
    /// records are rewritten into a ring of buffers rather than allocated.
    public func setLines(_ lines: [SprayLine]) {
        guard lines != self.lines else { return }
        self.lines = lines
        linesChanged = true
        sceneEdits &+= 1
        reset()
    }

    /// Replace the quads, the surfaces beside the lines. Restarts the average
    /// when they changed; the same quads again leave it alone, exactly as
    /// ``setLines(_:)`` does, and for the same reason.
    ///
    /// Lines and quads are one picture: both scatter into the same accumulator
    /// in the same pass, so a scene mixes wires and surfaces and prints once.
    public func setQuads(_ quads: [SprayQuad]) {
        guard quads != self.quads else { return }
        self.quads = quads
        quadsChanged = true
        sceneEdits &+= 1
        reset()
    }

    // The GPU side: the line records, the table naming each point's line, and
    // the points.
    //
    // The records live in a ring of `ringDepthLimit` buffers, one slot written
    // per frame at most, so a slot is only ever rewritten after every frame
    // that read it has completed. That is one buffer more than the frames the
    // GPU can hold: the records are written while a frame is recorded, and a
    // path that waits for a slot afterward (a take) records while the oldest
    // of those frames may still be reading. Under per-line sampling there is no
    // table: a pass is every lit line's `n` slots end to end, a thread finds
    // its line by dividing, and the records carry each line's own count, so
    // counts that change every frame (a weight, a line going dark) only rewrite
    // the records, and the ring is made again only for a new number of lines.
    // Under length sampling the table names each point's line, and a scene
    // whose shares round differently rebuilds it.
    static let ringDepthLimit = MetalRenderer.maxFramesInFlight + 1

    /// The most points a spray scatters in one frame, lines and quads together
    /// over all of the frame's passes, and the most a sampling asks for in one
    /// pass. One buffer holds a frame's worth of particles, and at this many
    /// it is under a gigabyte, which every GPU here makes; a frame that asks
    /// for more draws nothing and says so. It costs a picture nothing: the
    /// mean converges on the points of every frame, so more frames stand in
    /// for more points in one.
    nonisolated static let mostPointsInAFrame = 1 << 24
    private var lineBuffers: [ComputeBuffer<OllinSprayLine>] = []
    private var lineSlot = 0
    private var lineBuffer: ComputeBuffer<OllinSprayLine>? { lineBuffers.isEmpty ? nil : lineBuffers[lineSlot] }
    private var pointLines: ComputeBuffer<UInt32>?
    private var counts: [Int] = []
    private var pointsPerPass = 0
    // The same three for the quads, kept apart because a surface's share is its
    // area and a line's is its length, which are not the same units.
    private var quadBuffers: [ComputeBuffer<OllinSprayQuad>] = []
    private var quadSlot = 0
    private var quadBuffer: ComputeBuffer<OllinSprayQuad>? { quadBuffers.isEmpty ? nil : quadBuffers[quadSlot] }
    private var pointQuads: ComputeBuffer<UInt32>?
    private var quadCounts: [Int] = []
    private var quadPointsPerPass = 0
    private var quadsChanged = false
    /// The quads' own mark, kept apart from the lines' so one refresh cannot
    /// consume the frame the other is testing against.
    private var lastQuadWriteFrame = -1
    private var points: PingPong<OllinParticle>?
    private var pointsAllocated = 0
    private var lastSignature: Signature?
    /// Set by `setLines`, consumed by the next `record`, which is what bounds the
    /// writes to one per frame however many times the lines are set between draws.
    private var linesChanged = false
    /// The frame the ring last advanced in, so a second draw of the same frame
    /// rewrites the same slot rather than one a frame in flight may be reading.
    private var lastWriteFrame = -1

    /// The recording the spray was last drawn in: the drawer, and its own
    /// count of frames, which only ever goes up (a sketch's `frameCount` starts
    /// over when the sketch is driven again). A spray is drawn once a frame: a
    /// second draw would share the first one's records and points.
    private var lastDrawn: Recording?
    /// How many frames this spray has scattered, which goes into each frame's
    /// word: a sketch that hands over the same random number every frame (one
    /// that reseeds its generator at the top of `draw()`) still gets new points
    /// each time. It counts from the spray's making and `reset()` leaves it, so
    /// a run repeats and a restarted mean does not draw its first points again.
    private var draws: UInt32 = 0
    private struct Recording: Equatable {
        var drawer: UInt64
        var frame: Int
    }

    /// How many times the scene was replaced (the lines, the quads, the
    /// picture). Part of what a pass depends on, so a scene set after the
    /// frame's draw restarts the average at the next one, where the reset the
    /// setter made was spent on the frame already drawn.
    private var sceneEdits = 0

    /// What a pass depends on; a change to any of it restarts the average. Of
    /// the camera it is the two matrices the kernels project through, since
    /// nothing else of it reaches a sample (its own iris is the canvas
    /// blur's), and of a picture it is how many times its pixels were written
    /// and which way up its rows run: one texture named again the other way
    /// up is the same picture to every other comparison here.
    private struct Signature: Equatable {
        var view: simd_float4x4
        var projection: simd_float4x4
        var bokeh: Bokeh
        var pointSize: Double
        var width: Double, height: Double
        var lines: Int
        var quads: Int
        var sceneEdits: Int
        var pictureEdits: Int
        var apertureEdits: Int
        var pictureFlips: Bool
        var apertureFlips: Bool
    }

    init(lines: [SprayLine], sampling: Sampling, passesPerFrame: Int, bokeh: Bokeh,
         accumulator: Accumulator) {
        self.lines = lines
        self.sampling = sampling.held
        self.passesPerFrame = LineSpray.heldPasses(passesPerFrame)
        self.bokeh = bokeh
        self.accumulator = accumulator
        rebuild()
        rebuildQuads()
    }

    /// Lay the lines out for the GPU from scratch: each line's record with its
    /// count, and under length sampling the point-to-line table a thread reads
    /// to find its line.
    private func rebuild() {
        guard !lines.isEmpty else {
            lineBuffers = []; lineSlot = 0; counts = []; pointLines = nil; pointsPerPass = 0
            return
        }
        counts = LineSpray.pointCounts(for: lines, sampling: sampling)
        lineBuffers = [ComputeBuffer(LineSpray.records(for: lines, counts: counts, sampling: sampling))]
        lineSlot = 0
        (pointLines, pointsPerPass) = LineSpray.pointTable(counts: counts, sampling: sampling)
    }

    /// The same, for the surfaces: each quad's record with its count, and the
    /// point-to-quad table under length sampling.
    private func rebuildQuads() {
        guard !quads.isEmpty else {
            quadBuffers = []; quadSlot = 0; quadCounts = []; pointQuads = nil; quadPointsPerPass = 0
            return
        }
        quadCounts = LineSpray.quadPointCounts(for: quads, sampling: sampling)
        quadBuffers = [ComputeBuffer(LineSpray.quadRecords(for: quads, counts: quadCounts, sampling: sampling))]
        quadSlot = 0
        (pointQuads, quadPointsPerPass) = LineSpray.pointTable(counts: quadCounts, sampling: sampling)
    }

    /// Whether new counts can be written over the layout the GPU already
    /// holds: under per-line sampling while the number of primitives holds,
    /// under length sampling only while every count does.
    private func keepsLayout(_ newCounts: [Int], _ heldCounts: [Int], ringCount: Int?) -> Bool {
        guard let ringCount else { return false }
        if case .perLine = sampling { return ringCount == newCounts.count }
        return newCounts == heldCounts
    }

    /// The quad twin of `refresh`, on the same once-a-frame rule and the same
    /// ring, so a scene whose surfaces move every frame costs no allocation
    /// while their layout holds.
    private func refreshQuads(frame: Int) {
        guard quadsChanged else { return }
        quadsChanged = false
        let newCounts = quads.isEmpty ? [] : LineSpray.quadPointCounts(for: quads, sampling: sampling)
        guard keepsLayout(newCounts, quadCounts, ringCount: quadBuffers.first?.count) else {
            rebuildQuads()
            lastQuadWriteFrame = frame
            return
        }
        if newCounts != quadCounts {
            quadCounts = newCounts
            quadPointsPerPass = LineSpray.pointTable(counts: quadCounts, sampling: sampling).points
        }
        let records = LineSpray.quadRecords(for: quads, counts: quadCounts, sampling: sampling)
        if frame != lastQuadWriteFrame {
            quadSlot = (quadSlot + 1) % LineSpray.ringDepthLimit
            lastQuadWriteFrame = frame
        }
        if quadSlot < quadBuffers.count {
            quadBuffers[quadSlot].replaceContents(records)
        } else {
            quadBuffers.append(ComputeBuffer(records))
        }
    }

    /// Bring the GPU side up to date with lines set since the last pass, at
    /// most once per frame: the records are rewritten into the ring's next slot
    /// while the layout holds, and everything is rebuilt when it does not.
    private func refresh(frame: Int) {
        guard linesChanged else { return }
        linesChanged = false
        let newCounts = lines.isEmpty ? [] : LineSpray.pointCounts(for: lines, sampling: sampling)
        guard keepsLayout(newCounts, counts, ringCount: lineBuffers.first?.count) else {
            rebuild()
            lastWriteFrame = frame
            return
        }
        if newCounts != counts {
            counts = newCounts
            pointsPerPass = LineSpray.pointTable(counts: counts, sampling: sampling).points
        }
        let records = LineSpray.records(for: lines, counts: counts, sampling: sampling)
        if frame != lastWriteFrame {
            lineSlot = (lineSlot + 1) % LineSpray.ringDepthLimit
            lastWriteFrame = frame
        }
        if lineSlot < lineBuffers.count {
            lineBuffers[lineSlot].replaceContents(records)
        } else {
            lineBuffers.append(ComputeBuffer(records))
        }
    }

    /// The GPU records: each line's ends, its light at each, its share of a
    /// pass (`start.w`, one over its point count), and the count itself
    /// (`end.w`), which is where a per-line slot past it learns to stop.
    ///
    /// Under per-line sampling the lit lines are packed to the front, since a
    /// pass is their slots end to end, and the records run on to the number of
    /// lines given with nothing in them: a frame whose lit count moves writes
    /// over the same buffer rather than making a new one, and nothing reads
    /// past the lit ones. Under length sampling every line keeps its own
    /// record, and a dark one is simply named by no point.
    static func records(for lines: [SprayLine], counts: [Int], sampling: Sampling) -> [OllinSprayLine] {
        var records: [OllinSprayLine] = []
        records.reserveCapacity(lines.count)
        let packs = sampling.packsLitPrimitives
        // Where each line's points start in a pass under length sampling, the
        // order the point table names them in. A `Float` holds it exactly: a
        // frame scatters no more points than a `Float` counts.
        var first = 0
        for (i, line) in lines.enumerated() {
            let n = counts[i]
            if packs && n == 0 { continue }
            let a = line.light, b = line.endLight
            records.append(OllinSprayLine(
                start: SIMD4<Float>(Float(line.start.x), Float(line.start.y), Float(line.start.z),
                                    n > 0 ? 1 / Float(n) : 0),
                end: SIMD4<Float>(Float(line.end.x), Float(line.end.y), Float(line.end.z), Float(n)),
                startColor: SIMD4<Float>(Float(a.x), Float(a.y), Float(a.z), Float(first)),
                endColor: SIMD4<Float>(Float(b.x), Float(b.y), Float(b.z), 0)))
            first += n
        }
        while records.count < lines.count { records.append(OllinSprayLine()) }
        return records
    }

    /// The table naming each point's primitive under length sampling, and the
    /// points one pass draws. Per-line sampling needs no table, since its pass
    /// is every lit primitive's `n` slots end to end.
    static func pointTable(counts: [Int], sampling: Sampling) -> (table: ComputeBuffer<UInt32>?, points: Int) {
        if case .perLine(let n) = sampling {
            return (nil, counts.reduce(0) { $1 > 0 ? $0 + 1 : $0 } * max(1, n))
        }
        var table: [UInt32] = []
        table.reserveCapacity(counts.reduce(0, +))
        for (i, n) in counts.enumerated() {
            table.append(contentsOf: repeatElement(UInt32(i), count: n))
        }
        return (table.isEmpty ? nil : ComputeBuffer(table), table.count)
    }

    /// What the tests read: how many record buffers the ring holds, the point
    /// table's and the particles' identity, so a rewrite in place can be told
    /// from a rebuild, and how many points a pass dispatches.
    var ringDepth: Int { lineBuffers.count }
    var pointTable: AnyObject? { pointLines }
    var particleStore: AnyObject? { points }
    /// The threads one pass dispatches over the lines and the quads together.
    var pointsInAPass: Int { pointsPerPass + quadPointsPerPass }

    /// How many particles to make room for when a frame asks for `count`: a
    /// sixteenth more, rounded up to a whole block, so a total that drifts from
    /// frame to frame stays inside what is already there. Room is given back only
    /// once a scene needs less than a quarter of it.
    static func particleCapacity(for count: Int) -> Int {
        let block = 4096
        return (count + count / 16 + block - 1) / block * block
    }

    /// Points per line for one pass: a line's share of `n` by its weight, or
    /// its share of the pass by length; none for a line with no light, which
    /// has nothing to deposit.
    static func pointCounts(for lines: [SprayLine], sampling: Sampling) -> [Int] {
        counts(dark: lines.map(\.isDark), sizes: lines.map(\.length),
               weights: lines.map(\.weight), sampling: sampling)
    }

    /// Points per quad for one pass: a quad's share of `n` by its weight, or
    /// its share of the pass by area; none for a quad with no light.
    ///
    /// Under length sampling the quads draw from a pool of their own rather
    /// than from the lines', because a length and an area are not the same
    /// units and a budget shared between them would mean nothing. The number
    /// is the same one, spent twice.
    static func quadPointCounts(for quads: [SprayQuad], sampling: Sampling) -> [Int] {
        counts(dark: quads.map(\.isDark), sizes: quads.map(\.area),
               weights: quads.map(\.weight), sampling: sampling)
    }

    /// The counts both kinds of primitive share: under per-line sampling a
    /// weight's share of `n`, rounded, at least one and at most `n`; under
    /// length sampling a share of the pass by size times weight, rounded down
    /// and at least one, with the dark ones taking no part in the sharing.
    private static func counts(dark: [Bool], sizes: [Double], weights: [Double],
                               sampling: Sampling) -> [Int] {
        switch sampling {
        case .perLine(let n):
            let cap = max(1, n)
            return zip(dark, weights).map { isDark, weight in
                guard !isDark else { return 0 }
                let share = (Double(cap) * weight).rounded()
                guard share < Double(cap) else { return cap }
                return max(1, share.int() ?? 1)
            }
        case .byLength(let total):
            let weighted = (0 ..< sizes.count).map { dark[$0] ? 0 : sizes[$0] * weights[$0] }
            let sum = weighted.reduce(0, +)
            guard sum > 0 else { return dark.map { $0 ? 0 : 1 } }
            let perUnit = Double(max(1, total)) / sum
            return zip(dark, weighted).map { isDark, share in
                isDark ? 0 : max(1, (perUnit * share).int(rounded: .down) ?? 1)
            }
        }
    }

    /// The rows a quad's `points` are laid out in for one pass, so that its
    /// cells come out near square: the count's square root on a square quad,
    /// more on one that is long along its second edge and fewer on one long
    /// along its first, one at least and never more than there are points.
    static func quadRows(points: Int, edge1: Double, edge2: Double) -> Int {
        guard points > 1, edge1.isFinite, edge2.isFinite, edge2 > 0 else { return 1 }
        guard edge1 > 0 else { return points }
        let rows = (Double(points) * edge2 / edge1).squareRoot().rounded()
        return min(points, max(1, rows.int() ?? points))
    }

    /// The word one frame's points are keyed by: the random number the sketch
    /// gave the draw, so another seed is another set of points, mixed with the
    /// spray's own count of draws, so a sketch that hands over the same number
    /// every frame still gets new points. The mixing is the finishing step of
    /// the SplitMix64 generator.
    static func frameSeed(random: UInt64, draw: UInt32) -> UInt32 {
        var z = random &+ (UInt64(draw) &+ 1) &* 0x9E37_79B9_7F4A_7C15
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return UInt32(truncatingIfNeeded: z ^ (z >> 31))
    }

    /// The GPU records: each quad's corner and edges, its light, the patch of
    /// the picture it reads, its share of a pass (`corner.w`, one over its
    /// point count), which is what keeps the light the whole quad's, the
    /// count itself (`edge1.w`), the rows that count is laid out in
    /// (`edge2.w`), and the first of its points in a pass under length
    /// sampling (`light.w`). Packed under per-line sampling exactly as the
    /// lines' records are.
    static func quadRecords(for quads: [SprayQuad], counts: [Int], sampling: Sampling) -> [OllinSprayQuad] {
        var records: [OllinSprayQuad] = []
        records.reserveCapacity(quads.count)
        let packs = sampling.packsLitPrimitives
        var first = 0
        for (i, quad) in quads.enumerated() {
            let n = counts[i]
            if packs && n == 0 { continue }
            let bounds = quad.pictureBounds
            let rows = quadRows(points: n, edge1: quad.edge1.length, edge2: quad.edge2.length)
            records.append(OllinSprayQuad(
                corner: SIMD4<Float>(Float(quad.corner.x), Float(quad.corner.y), Float(quad.corner.z),
                                     n > 0 ? 1 / Float(n) : 0),
                edge1: SIMD4<Float>(Float(quad.edge1.x), Float(quad.edge1.y), Float(quad.edge1.z), Float(n)),
                edge2: SIMD4<Float>(Float(quad.edge2.x), Float(quad.edge2.y), Float(quad.edge2.z), Float(rows)),
                light: SIMD4<Float>(Float(quad.light.x), Float(quad.light.y), Float(quad.light.z),
                                    Float(first)),
                texture: SIMD4<Float>(Float(bounds?.x ?? 0), Float(bounds?.y ?? 0),
                                      Float(bounds?.width ?? 0), Float(bounds?.height ?? 0))))
            first += n
        }
        while records.count < quads.count { records.append(OllinSprayQuad()) }
        return records
    }

    /// What both kernels share, declared once so the two cannot drift apart:
    /// the block they read at buffer 11, and the lens every sample goes
    /// through. The counts are whole numbers and travel as such, so none of
    /// them is rounded on the way: a `float` holds a count exactly only as far
    /// as the most points a frame scatters.
    static let sharedDeclarations = """
        struct OllinSprayParams {
            OllinCameraMatrices camera;
            float4 lens;   // x focal distance, y strength, z minimum size, w power
            float4 misc;   // x attenuation, y point size, z 1 when the quads' picture
                           // has its rows from the bottom
            float4 hole;   // x blades (0 none), y rotation, z 1 when a mask is bound,
                           // w 1 when the mask has its rows from the bottom
            uint4 counts;  // x points per pass, y slots per primitive under per-line
                           // sampling (0 reads the table), z the first particle
                           // written, w the word this frame's points are keyed by
        };

        // The numbers a point draws come from a key of three whole numbers: the
        // point's thread, the frame's word, and which draw it is. Each kind of
        // primitive has its own pair, so the same thread of a line and of a
        // quad are scattered apart, and where a sample sits never decides where
        // the lens sends it.
        constant uint kSprayLinePlace = 0x4C31u;
        constant uint kSprayLineLens = 0x4C32u;
        constant uint kSprayQuadPlace = 0x5131u;
        constant uint kSprayQuadLens = 0x5132u;

        // A particle that draws nothing: a slot no sample fills, or a sample
        // the camera does not see.
        static inline OllinParticle ollin_spray_nothing() {
            OllinParticle o;
            o.position = float2(-16.0);
            o.velocity = float2(0.0);
            o.color = float4(0.0);
            o.size = 0.0;
            o.life = 1.0;
            o.seedA = 0.0;
            o.seedB = 0.0;
            return o;
        }

        // One sample through the lens: a spot in the bokeh ball around it in
        // camera space, faded by attenuation and projected through the camera,
        // as the particle the light path draws. `drawn` is the three numbers
        // that place it in the opening, each uniform in [0, 1).
        static inline OllinParticle ollin_spray_sample(float3 world, float3 light, float3 drawn,
                                                      texture2d<float> mask,
                                                      constant OllinComputeUniforms &u,
                                                      constant OllinSprayParams &p) {
            // Into camera space; the defocus is measured along the view axis.
            float3 eye = (p.camera.view * float4(world, 1.0)).xyz;
            // A sample outside the camera's depth range is not drawn, as nothing
            // else there is. The range is asked of the sample and never of where
            // the lens scatters it, so a blur that crosses the near or the far
            // plane loses nothing to them. A place that is not a number fails
            // every comparison here and is dropped with the rest.
            float4 seen = p.camera.projection * float4(eye, 1.0);
            if (!(seen.w > 0.0 && seen.z >= 0.0 && seen.z <= seen.w)) { return ollin_spray_nothing(); }
            // Past the plane of focus a light takes the opening's own shape,
            // and nearer than it the shape turned half around, as a lens
            // turns it: `side` is which of the two this sample is.
            float past = -eye.z - p.lens.x;
            float side = past < 0.0 ? -1.0 : 1.0;
            float defocus = abs(past);
            float radius = max(pow(defocus, p.lens.w) * p.lens.y, p.lens.z);
            // The aperture: the shape the sample is scattered through, which is
            // what a point too far from focus turns into. Round is the ball,
            // untouched; blades place the sample in the iris exactly; a mask
            // takes the square and lets the picture say what passes.
            uint blades = uint(p.hole.x);
            if (blades >= 3u) {
                eye += float3(irisPoint(drawn, blades, p.hole.y) * (side * radius), 0.0);
            } else if (p.hole.z > 0.5) {
                // The picture is read where the sample went through it, its
                // top row at the top of the opening: the picture's rows run
                // down, and camera space's y runs up.
                float2 uv = drawn.xy;
                float2 across = float2(uv.x * 2.0 - 1.0, 1.0 - uv.y * 2.0);
                eye += float3(across * (side * radius), 0.0);
                if (p.hole.w > 0.5) { uv.y = 1.0 - uv.y; }
                constexpr sampler maskSampler(filter::linear, address::clamp_to_edge);
                light *= mask.sample(maskSampler, uv, level(0)).r;
            } else {
                eye += ballPoint(drawn) * radius;
            }
            light *= exp(-defocus * p.misc.x);

            float4 screen = ollin_project_eye(p.camera, eye, u.resolution);
            // Scattered behind the camera, or to no place at all: draw nothing.
            if (!(screen.w > 0.0) || !all(isfinite(screen.xy))) { return ollin_spray_nothing(); }
            // A point's whole light lands in its disc: alpha spreads it over the
            // disc's area in canvas points, so the exposure is the same at any size.
            float size = max(p.misc.y, 1e-3);
            OllinParticle o = ollin_spray_nothing();
            o.position = screen.xy;
            o.size = size;
            o.color = float4(light, 1.27323954474 / (size * size));
            return o;
        }
        """

    /// The bytes of an `OllinSprayParams` for one dispatch: `perPass` points a
    /// pass over the dispatch's own primitives, `slots` of them to each under
    /// per-line sampling (0 to read the table), written from particle `first`.
    static func lensParams(camera: Camera3D, aspect: Double, bokeh: Bokeh, pointSize: Double,
                           seed: UInt32, hasMask: Bool,
                           perPass: Int, slots: Int, first: Int,
                           pictureFlips: Bool = false) -> ComputeParams {
        var params = ComputeParams()
        params.append(camera: camera, aspect: aspect)
        params.append(SIMD4<Float>(Float(bokeh.focalDistance), Float(bokeh.strength),
                                   Float(bokeh.minSize), Float(bokeh.power)))
        params.append(SIMD4<Float>(Float(bokeh.attenuation), Float(pointSize), pictureFlips ? 1 : 0, 0))
        params.append(SIMD4<Float>(Float(bokeh.aperture.bladeCount), Float(bokeh.aperture.rotation),
                                   hasMask ? 1 : 0,
                                   bokeh.aperture.picture?.flipsVertically == true ? 1 : 0))
        params.append(UInt32(clamping: perPass))
        params.append(UInt32(clamping: slots))
        params.append(UInt32(clamping: first))
        params.append(seed)
        return params
    }

    /// The scatter kernel: one thread per point per pass. Finds its line, picks
    /// a spot along it and a spot in the bokeh ball around that spot in camera
    /// space, fades by attenuation, projects through the camera, and writes the
    /// particle the light path draws.
    ///
    /// A pass spreads a line's points evenly: with `n` of them the line is `n`
    /// equal pieces, each point owns one, and it lands anywhere inside its own.
    /// A stretch of the line then gets the same number of points every pass,
    /// to within one at each of its ends, where points thrown at random leave
    /// the number to chance.
    ///
    /// Under per-line sampling a thread finds its line by dividing its place in
    /// the pass by the slots each line owns, and a slot past the line's own
    /// count (a weight below 1 asked for fewer) marks its particle empty and
    /// stops there, before any of the lens. Under length sampling the table
    /// names the line.
    static let kernel = ComputeKernel(entry: "ollin_line_spray", """
        \(sharedDeclarations)

        kernel void ollin_line_spray(device const OllinSprayLine *lines [[buffer(0)]],
                                     device const uint *lineOf [[buffer(1)]],
                                     device OllinParticle *out [[buffer(2)]],
                                     texture2d<float> mask [[texture(0)]],
                                     constant OllinComputeUniforms &u [[buffer(10)]],
                                     constant OllinSprayParams &p [[buffer(11)]],
                                     uint id [[thread_position_in_grid]]) {
            if (id >= u.particleCount) { return; }
            uint perPass = max(p.counts.x, 1u);
            uint point = id % perPass;
            uint slots = p.counts.y;
            uint index = slots > 0u ? point / slots : lineOf[point];
            OllinSprayLine line = lines[index];
            uint slot = p.counts.z + id;
            if (slots > 0u && point - index * slots >= uint(line.end.w)) {
                out[slot] = ollin_spray_nothing();   // a slot this line's weight leaves unused
                return;
            }

            // The point's place among its line's own, and its piece of the line.
            uint count = max(uint(line.end.w), 1u);
            uint rank = min(slots > 0u ? point - index * slots : point - uint(line.startColor.w),
                            count - 1u);
            float3 place = ollin_uniform24x3(uint3(id, p.counts.w, kSprayLinePlace));
            float t = (float(rank) + place.x) / float(count);
            float3 world = mix(line.start.xyz, line.end.xyz, t);
            float3 light = mix(line.startColor.xyz, line.endColor.xyz, t) * line.start.w;
            float3 drawn = ollin_uniform24x3(uint3(id, p.counts.w, kSprayLineLens));
            out[slot] = ollin_spray_sample(world, light, drawn, mask, u, p);
        }
        """)

    /// The quad scatter kernel: one thread per point per pass over the surfaces.
    ///
    /// The same lens, the same layout, and the same deposit as the lines'. What
    /// differs is the sample: two numbers place it on the parallelogram, and
    /// the same two read the picture at the matching spot, so a texel travels
    /// with the place it belongs to rather than with the thread.
    ///
    /// A pass spreads a quad's points evenly too. The quad is cut into as many
    /// cells of one area as it has points: rows along its second edge, as many
    /// as keep the cells near square, each row as tall as its share of the
    /// points and cut into that many cells along the first edge. Any count
    /// works, a prime one included, since rows need not hold the same number:
    /// the first few hold one more than the rest.
    static let quadKernel = ComputeKernel(entry: "ollin_quad_spray", """
        \(sharedDeclarations)

        kernel void ollin_quad_spray(device const OllinSprayQuad *quads [[buffer(0)]],
                                     device const uint *quadOf [[buffer(1)]],
                                     device OllinParticle *out [[buffer(2)]],
                                     texture2d<float> picture [[texture(0)]],
                                     texture2d<float> mask [[texture(1)]],
                                     constant OllinComputeUniforms &u [[buffer(10)]],
                                     constant OllinSprayParams &p [[buffer(11)]],
                                     uint id [[thread_position_in_grid]]) {
            if (id >= u.particleCount) { return; }
            uint perPass = max(p.counts.x, 1u);
            uint point = id % perPass;
            uint slots = p.counts.y;
            uint index = slots > 0u ? point / slots : quadOf[point];
            OllinSprayQuad quad = quads[index];
            uint slot = p.counts.z + id;
            if (slots > 0u && point - index * slots >= uint(quad.edge1.w)) {
                out[slot] = ollin_spray_nothing();   // a slot this quad's weight leaves unused
                return;
            }

            // The point's place among its quad's own, and its cell of the quad.
            uint count = max(uint(quad.edge1.w), 1u);
            uint rank = min(slots > 0u ? point - index * slots : point - uint(quad.light.w),
                            count - 1u);
            // Every row holds `each` cells, and the first `longRows` one more,
            // which is every point accounted for; `start` is the first point
            // of this point's row.
            uint rows = clamp(uint(quad.edge2.w), 1u, count);
            uint each = count / rows;
            uint longRows = count - each * rows;
            uint longEnd = longRows * (each + 1u);
            uint cells = rank < longEnd ? each + 1u : each;
            uint start = rank < longEnd ? rank / cells * cells
                                        : longEnd + (rank - longEnd) / cells * cells;
            float3 place = ollin_uniform24x3(uint3(id, p.counts.w, kSprayQuadPlace));
            float su = (float(rank - start) + place.x) / float(cells);
            float sv = (float(start) + place.y * float(cells)) / float(count);
            float3 world = quad.corner.xyz + su * quad.edge1.xyz + sv * quad.edge2.xyz;
            float3 light = quad.light.xyz * quad.corner.w;

            // The picture, read where the sample landed. A patch of no size
            // means the quad carries no picture and its light stands alone.
            if (quad.texture.z > 0.0 && quad.texture.w > 0.0) {
                constexpr sampler pictureSampler(filter::linear, address::clamp_to_edge);
                // The read is held half a texel inside the patch's own edges,
                // the rule a part of a picture drawn through `drawImage` with
                // a source rectangle keeps, so the filter never reaches the
                // texels of the tile beside it on a sheet. A patch thinner
                // than a texel reads its middle, which keeps a picture cut
                // into quads finer than its texels a smooth ramp.
                float2 texel = 0.5 / float2(float(picture.get_width()), float(picture.get_height()));
                float2 middle = quad.texture.xy + 0.5 * quad.texture.zw;
                float2 low = min(quad.texture.xy + texel, middle);
                float2 high = max(quad.texture.xy + quad.texture.zw - texel, middle);
                float2 uv = clamp(quad.texture.xy + float2(su, sv) * quad.texture.zw, low, high);
                if (p.misc.z > 0.5) { uv.y = 1.0 - uv.y; }
                light *= picture.sample(pictureSampler, uv, level(0)).rgb;
            }
            float3 drawn = ollin_uniform24x3(uint3(id, p.counts.w, kSprayQuadLens));
            out[slot] = ollin_spray_sample(world, light, drawn, mask, u, p);
        }
        """)

    /// One frame: reset if anything the picture depends on changed, scatter
    /// `passesPerFrame` passes of points, and add them into the accumulator.
    ///
    /// `seed` is asked for once the frame is certain to scatter, so a draw that
    /// is refused spends nothing of the sketch's, its random numbers included.
    /// It is the bits of a random number of the sketch's, which the spray mixes
    /// with its own count of draws into the word the frame's points are keyed by.
    func record(into drawer: Drawer, camera: Camera3D, width: Double, height: Double,
                seed: () -> UInt64) {
        // A recording holds only replayable geometry, and the accumulator's
        // block would be refused inside one: nothing of the spray is spent.
        guard !drawer.isRecordingBatch else {
            drawer.noteOnce("drawLineSpray inside makeBatch { } is not recorded (a spray adds to a running mean every frame); draw it where the batch is drawn.")
            return
        }
        let recording = Recording(drawer: drawer.serial, frame: drawer.frameSerial)
        guard recording != lastDrawn else {
            drawer.noteOnce("drawLineSpray draws a spray once a frame, and this frame already drew this one, so the second call draws nothing. For more passes in a frame, raise the spray's passesPerFrame.")
            return
        }
        // The frame's points, lines and quads together. Past the limit nothing
        // is drawn: the kernels count in 32 bits and a buffer has to hold them.
        let frame = recording.frame
        refresh(frame: frame)
        refreshQuads(frame: frame)
        let (lineCount, linesOverflow) = pointsPerPass.multipliedReportingOverflow(by: passesPerFrame)
        let (quadCount, quadsOverflow) = quadPointsPerPass.multipliedReportingOverflow(by: passesPerFrame)
        let (count, sumOverflow) = lineCount.addingReportingOverflow(quadCount)
        guard !linesOverflow, !quadsOverflow, !sumOverflow, count <= LineSpray.mostPointsInAFrame else {
            drawer.noteOnce("This spray asks for more points in a frame than it can scatter (\(LineSpray.mostPointsInAFrame) at most, lines and quads together, over all of the frame's passes), so it draws nothing. Lower its sampling or its passesPerFrame.")
            return
        }
        lastDrawn = recording
        let seed = LineSpray.frameSeed(random: seed(), draw: draws)
        draws &+= 1
        if bokeh.aperture != apertureShape {
            apertureShape = bokeh.aperture
            apertureSource = bokeh.aperture.picture.map { ImageComputeTexture($0, readsLight: true) }
        }

        let aspect = height > 0 ? width / height : 1
        let matrices = camera.matrices(aspect: aspect)
        let signature = Signature(view: matrices.view, projection: matrices.projection,
                                  bokeh: bokeh, pointSize: pointSize,
                                  width: width, height: height,
                                  lines: lines.count, quads: quads.count,
                                  sceneEdits: sceneEdits,
                                  pictureEdits: picture?.pixelGeneration ?? 0,
                                  apertureEdits: bokeh.aperture.picture?.pixelGeneration ?? 0,
                                  pictureFlips: picture?.flipsVertically == true,
                                  apertureFlips: bokeh.aperture.picture?.flipsVertically == true)
        if signature != lastSignature {
            lastSignature = signature
            accumulator.reset()
        }

        // A frame with no point to scatter still adds its passes, of no light:
        // a scene whose pieces all went dark, or one handed over with nothing
        // in it, develops dark rather than holding the last picture it had.
        var drawn: ComputeBuffer<OllinParticle>?
        if count > 0 {
            // The particles are kept from frame to frame, with room to spare. Under
            // length sampling a scene whose lines stretch or whose surfaces breathe
            // asks for a few points more or fewer every frame, and a buffer sized to
            // the count exactly would be thrown away and made again each time, which
            // at a few million points is hundreds of megabytes a frame. Nothing reads
            // past `count`: both dispatches and the draw are handed it outright.
            let wanted = LineSpray.particleCapacity(for: count)
            if points == nil || count > pointsAllocated || wanted * 4 <= pointsAllocated {
                points = PingPong(count: wanted)
                pointsAllocated = wanted
            }
            guard let points else { return }

            // Per-line sampling's slots per primitive, which is how a thread finds
            // its line without a table; 0 tells the kernels to read the table.
            let slots: Int
            if case .perLine(let n) = sampling { slots = max(1, n) } else { slots = 0 }
            // The lens and the print are the same for both, so the two dispatches
            // differ only in where they start writing and how many points a pass
            // spreads over their own primitive.
            func params(perPass: Int, first: Int) -> [UInt8] {
                LineSpray.lensParams(camera: camera, aspect: aspect, bokeh: bokeh, pointSize: pointSize,
                                     seed: seed, hasMask: apertureSource != nil,
                                     perPass: perPass, slots: slots, first: first,
                                     pictureFlips: picture?.flipsVertically == true).bytes
            }

            let write = points.write
            // With no table (per-line sampling) the records stand in at the table's
            // index: the kernel never reads it then, but every buffer it declares
            // is bound.
            if let lineBuffer, lineCount > 0 {
                // A 1-D dispatch that may bind an aperture mask, so it takes the
                // 2-D form with a height of one, as every textured kernel here does.
                drawer.recordDispatch(RecordedDispatch(
                    kernel: LineSpray.kernel, gridWidth: lineCount, gridHeight: 1,
                    textures: [apertureSource],
                    buffers: [lineBuffer, pointLines ?? lineBuffer, write],
                    params: params(perPass: pointsPerPass, first: 0)))
            }
            if let quadBuffer, quadCount > 0 {
                // A 1-D dispatch that also binds a picture, so it takes the 2-D
                // form with a height of one, the way every textured kernel here
                // does. With no picture set the quads read one white texel, so a
                // patch named without one leaves the quad's light as it is.
                drawer.recordDispatch(RecordedDispatch(
                    kernel: LineSpray.quadKernel, gridWidth: quadCount, gridHeight: 1,
                    textures: [pictureSource ?? LineSpray.noPicture, apertureSource],
                    buffers: [quadBuffer, pointQuads ?? quadBuffer, write],
                    params: params(perPass: quadPointsPerPass, first: lineCount)))
            }
            points.swap()
            drawn = write
        }

        // One accumulator, one pass count, one picture: the wires and the
        // surfaces are the same image and print together.
        drawer.withAccumulator(accumulator, passes: passesPerFrame) {
            drawer.blendMode(.add)
            // Every point the kernels write is `pointSize` across (or 0, an
            // unused slot), so the draw knows its largest particle and each
            // point is one vertex where it fits.
            if let drawn {
                drawer.recordParticles(drawn, count: count, style: .light, maxSize: pointSize)
            }
        }
    }
}
