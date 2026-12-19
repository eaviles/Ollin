import Foundation

/// A builder for one curved or straight outline, sampled into a polygonal
/// `Contour` (and a single-contour `Shape`) you can fill or stroke.
///
/// `Path` is the curve-aware way to author a `Shape`: you trace an outline with
/// pen-style commands — `move(to:)` to start, then `line`, `curve`, `quadCurve`,
/// or `cubicCurve`, and an optional `close()` — and the curves are *sampled to
/// points* when you read `contour`/`shape`, so they go through the same triangulated
/// fill + stroked path everything else does (no special pipeline).
///
/// The three curve verbs differ in who supplies the bend:
/// - `curve(to:)` — a smooth curve that passes *through* the points, with the
///   tangents derived automatically from the neighbors (a Catmull-Rom spline).
///   Consecutive `curve(to:)` calls form one smooth run. This is the "draw a
///   wiggle straight from points" curve; see also the top-level `drawCurve`.
/// - `quadCurve(to:control:)` — a quadratic Bézier; you give one control point.
/// - `cubicCurve(to:control1:control2:)` — a cubic Bézier; you give two.
///
/// A `Path` describes a *single* outline (open or closed). For a filled region
/// with holes (a donut, a frame), compose contours with `Shape(outer:holes:)`.
///
/// ```swift
/// let blob = Path { p in
///     p.move(to: Vector2(200, 300))
///     p.curve(to: Vector2(400, 200))
///     p.curve(to: Vector2(600, 360))
///     p.close()
/// }
/// drawShape(blob.shape)
/// ```
public struct Path: Equatable, Sendable {
    /// One recorded pen command. Curves keep their control points; sampling
    /// happens lazily when the outline is read.
    enum Command: Equatable, Sendable {
        case move(Vector2)
        case line(Vector2)
        case curve(Vector2)                                       // Catmull-Rom anchor
        case quad(control: Vector2, end: Vector2)                 // quadratic Bézier
        case cubic(control1: Vector2, control2: Vector2, end: Vector2)  // cubic Bézier
        case close
    }

    private var commands: [Command] = []

    /// An empty path; trace it with the pen methods.
    public init() {}

    /// Build a path inline: `Path { p in p.move(to: a); p.curve(to: b) }`.
    public init(_ build: (inout Path) -> Void) {
        var path = Path()
        build(&path)
        self = path
    }

    // MARK: Pen commands

    /// Set where the outline starts (lift the pen and put it down). Typically
    /// the first call.
    public mutating func move(to point: Vector2) { commands.append(.move(point)) }

    /// Add a straight segment to `point`.
    public mutating func line(to point: Vector2) { commands.append(.line(point)) }

    /// Add a smooth segment to `point`, passing through it with tangents derived
    /// from the surrounding points (Catmull-Rom). Consecutive `curve(to:)` calls
    /// form one continuous smooth run.
    public mutating func curve(to point: Vector2) { commands.append(.curve(point)) }

    /// Add a quadratic Bézier curve to `point`, bending toward `control`.
    public mutating func quadCurve(to point: Vector2, control: Vector2) {
        commands.append(.quad(control: control, end: point))
    }

    /// Add a cubic Bézier curve to `point`, shaped by `control1` (leaving the
    /// current point) and `control2` (arriving at `point`).
    public mutating func cubicCurve(to point: Vector2, control1: Vector2, control2: Vector2) {
        commands.append(.cubic(control1: control1, control2: control2, end: point))
    }

    /// Close the outline (join the end back to the start), making it a fillable
    /// loop. Optional — an unclosed path is an open, stroke-only outline.
    public mutating func close() { commands.append(.close) }

    // MARK: Outputs

    /// The outline sampled into a polygonal `Contour` (curves flattened to
    /// points). `isClosed` reflects whether `close()` was called.
    ///
    /// Each curve is cut into enough straight pieces to stay within a tenth
    /// of a unit of itself, which is a tenth of a pixel when the path is drawn
    /// at its own size. `contour(tolerance:)` names another distance, for a
    /// path that will be drawn enlarged.
    public var contour: Contour { contour(tolerance: CurveSampling.tolerance) }

    /// The outline as a single-contour `Shape`, ready for `drawShape`.
    public var shape: Shape { shape(tolerance: CurveSampling.tolerance) }

    /// The outline as a `Contour` whose straight pieces stay within
    /// `tolerance` of the curves they stand for, in the path's own units.
    ///
    /// A path drawn ten times its size wants a tenth of the usual tolerance
    /// (`0.01`) to look as smooth as one drawn at its own. `drawShape { }`
    /// and `drawCurve` work that out from the transform they draw under; this
    /// is for a contour made once and kept.
    public func contour(tolerance: Double) -> Contour {
        let (points, closed) = sampledPoints(tolerance: tolerance)
        return Contour(points, closed: closed)
    }

    /// The outline as a single-contour `Shape` whose straight pieces stay
    /// within `tolerance` of its curves (see `contour(tolerance:)`).
    public func shape(tolerance: Double) -> Shape { Shape(contours: [contour(tolerance: tolerance)]) }

    // MARK: Sampling

    /// Walk the recorded commands into a flat point list, flattening each curve
    /// as it goes. A run of consecutive `curve` anchors is splined together (they
    /// need each other as tangents); Béziers flatten independently.
    private func sampledPoints(tolerance: Double) -> (points: [Vector2], closed: Bool) {
        var points: [Vector2] = []
        var current = Vector2.zero
        var started = false
        var closed = false

        func start(at p: Vector2) {
            current = p
            points.append(p)
            started = true
        }

        var i = 0
        while i < commands.count {
            switch commands[i] {
            case .move(let p):
                // One outline: a later move just relocates the pen, connecting on.
                start(at: p)
                i += 1
            case .line(let p):
                if !started { start(at: p) } else { points.append(p); current = p }
                i += 1
            case .quad(let c, let end):
                if !started { start(at: current) }
                points.append(contentsOf: CurveSampling.quadratic(from: current, control: c, end: end,
                                                                  tolerance: tolerance))
                current = end
                i += 1
            case .cubic(let c1, let c2, let end):
                if !started { start(at: current) }
                points.append(contentsOf: CurveSampling.cubic(from: current, control1: c1, control2: c2, end: end,
                                                              tolerance: tolerance))
                current = end
                i += 1
            case .curve:
                // Gather the maximal run of consecutive curve anchors, including
                // the current pen position as the run's first anchor.
                var anchors: [Vector2] = started ? [current] : []
                while i < commands.count, case .curve(let p) = commands[i] {
                    anchors.append(p)
                    i += 1
                }
                if !started, let first = anchors.first { start(at: first) }
                // anchors[0] is already the last appended point; add the rest.
                let sampled = CurveSampling.catmullRom(through: anchors, closed: false, tolerance: tolerance)
                points.append(contentsOf: sampled.dropFirst())
                if let last = anchors.last { current = last }
            case .close:
                closed = true
                i += 1
            }
        }
        return (points, closed)
    }
}

public extension Path {
    /// Every command as a cubic Bézier, in order: a straight segment as a
    /// cubic whose handles lie on it, a quadratic raised to a cubic, each
    /// span of a smooth `curve(to:)` run as the cubic it samples, and
    /// `close()` as the straight run back to the start when the pen is not
    /// there already. The path and its cubics trace the same outline, so
    /// this is how to count a fit's curves or draw their handles.
    var cubics: [CubicBezier] {
        var out: [CubicBezier] = []
        var current = Vector2.zero
        var start = Vector2.zero
        var started = false
        func straight(to p: Vector2) -> CubicBezier {
            CubicBezier(start: current, control1: current + (p - current) / 3,
                        control2: current + (p - current) * (2.0 / 3.0), end: p)
        }
        var i = 0
        while i < commands.count {
            switch commands[i] {
            case .move(let p):
                current = p
                start = p
                started = true
                i += 1
            case .line(let p):
                if started { out.append(straight(to: p)) } else { start = p; started = true }
                current = p
                i += 1
            case .quad(let c, let end):
                if !started { start = current; started = true }
                out.append(CubicBezier(start: current, control1: current + (c - current) * (2.0 / 3.0),
                                       control2: end + (c - end) * (2.0 / 3.0), end: end))
                current = end
                i += 1
            case .cubic(let c1, let c2, let end):
                if !started { start = current; started = true }
                out.append(CubicBezier(start: current, control1: c1, control2: c2, end: end))
                current = end
                i += 1
            case .curve:
                var anchors: [Vector2] = started ? [current] : []
                while i < commands.count, case .curve(let p) = commands[i] {
                    anchors.append(p)
                    i += 1
                }
                if !started, let first = anchors.first { start = first; started = true }
                let n = anchors.count
                if n >= 2 {
                    func at(_ index: Int) -> Vector2 { anchors[Swift.min(Swift.max(index, 0), n - 1)] }
                    for j in 0 ..< (n - 1) {
                        let p0 = at(j - 1), p1 = at(j), p2 = at(j + 1), p3 = at(j + 2)
                        out.append(CubicBezier(start: p1, control1: p1 + (p2 - p0) / 6,
                                               control2: p2 - (p3 - p1) / 6, end: p2))
                    }
                }
                if let last = anchors.last { current = last }
            case .close:
                if started, current.distance(to: start) > 1e-12 { out.append(straight(to: start)) }
                current = start
                i += 1
            }
        }
        return out
    }
}

/// One cubic Bézier curve: a start, two handles, and an end. It is what a
/// `Path` is made of (`Path.cubics`), what a `HobbySpline` fits one of per
/// gap, and what `Contour.fitted(tolerance:)` traces a dense outline with.
public struct CubicBezier: Equatable, Sendable {
    public var start: Vector2
    public var control1: Vector2
    public var control2: Vector2
    public var end: Vector2

    public init(start: Vector2, control1: Vector2, control2: Vector2, end: Vector2) {
        self.start = start
        self.control1 = control1
        self.control2 = control2
        self.end = end
    }

    /// The point a fraction `t` (0...1) along the Bézier.
    public func point(at t: Double) -> Vector2 {
        let u = 1 - t
        return start * (u * u * u)
            + control1 * (3 * u * u * t)
            + control2 * (3 * u * t * t)
            + end * (t * t * t)
    }

    /// The direction of travel a fraction `t` along the Bézier, unit length.
    public func direction(at t: Double) -> Vector2 {
        derivative(at: t).normalized
    }

    /// The rate of travel at `t`: the derivative with respect to `t`.
    func derivative(at t: Double) -> Vector2 {
        let u = 1 - t
        return (control1 - start) * (3 * u * u)
            + (control2 - control1) * (6 * u * t)
            + (end - control2) * (3 * t * t)
    }

    /// The second derivative with respect to `t`.
    func secondDerivative(at t: Double) -> Vector2 {
        (control2 - control1 * 2 + start) * (6 * (1 - t))
            + (end - control2 * 2 + control1) * (6 * t)
    }
}

/// Curve-to-polyline flattening shared by `Path` and the `curveThrough`
/// convenience initialisers. A curve is cut at even steps of its parameter
/// into enough pieces to stay within a tolerance of its chords, and never
/// into fewer than its length alone asks for (an 8-point chord, six pieces).
enum CurveSampling {
    /// Target chord length per flattened segment, in points.
    private static let targetEdge = 8.0

    /// How far a flattened curve may stand from the curve itself, in the
    /// curve's own units, where no caller says: a tenth of a pixel for a
    /// curve drawn at its own size.
    static let tolerance = 0.1

    /// The pieces to cut a curve into. `bend` is the largest second
    /// difference of its control points and `degree` the curve's own (2 or
    /// 3): cut at even steps of its parameter into the square root of
    /// `degree * (degree - 1) / 8 * bend / tolerance` pieces, a Bezier curve
    /// stays within `tolerance` of its chords. The length's count is kept as
    /// a floor, so a curve is never cut coarser than its length asks.
    ///
    /// Clamped while it is still a `Double`: a curve of no finite length (a
    /// point at infinity, read from a file) takes the most segments rather
    /// than trapping at the narrowing, and one that is not a number the fewest.
    private static func segments(forLength length: Double, bend: Double, degree: Double,
                                 tolerance: Double) -> Int {
        let byLength = (length / targetEdge).rounded(.up)
        let byBend = (degree * (degree - 1) / 8 * bend / max(tolerance, 1e-9)).squareRoot().rounded(.up)
        let floor = byLength.isNaN ? 6 : min(100, max(6, byLength))
        return Int(max(floor, byBend.isNaN ? 0 : min(maxSegments, byBend)))
    }

    /// The most pieces one curve is cut into, whatever its bend asks.
    private static let maxSegments = 1000.0

    /// A quadratic Bézier flattened to points, **excluding** the start `from`
    /// (the caller already has it).
    static func quadratic(from: Vector2, control: Vector2, end: Vector2,
                          tolerance: Double = CurveSampling.tolerance) -> [Vector2] {
        let length = (control - from).length + (end - control).length
        let bend = (from - control * 2 + end).length
        let n = segments(forLength: length, bend: bend, degree: 2, tolerance: tolerance)
        var out: [Vector2] = []
        out.reserveCapacity(n)
        for i in 1...n {
            let t = Double(i) / Double(n)
            let u = 1 - t
            out.append(from * (u * u) + control * (2 * u * t) + end * (t * t))
        }
        return out
    }

    /// A cubic Bézier flattened to points, **excluding** the start `from`.
    static func cubic(from: Vector2, control1: Vector2, control2: Vector2, end: Vector2,
                      tolerance: Double = CurveSampling.tolerance) -> [Vector2] {
        let length = (control1 - from).length + (control2 - control1).length + (end - control2).length
        let bend = max((from - control1 * 2 + control2).length, (control1 - control2 * 2 + end).length)
        let n = segments(forLength: length, bend: bend, degree: 3, tolerance: tolerance)
        var out: [Vector2] = []
        out.reserveCapacity(n)
        for i in 1...n {
            let t = Double(i) / Double(n)
            let u = 1 - t
            out.append(from * (u * u * u)
                       + control1 * (3 * u * u * t)
                       + control2 * (3 * u * t * t)
                       + end * (t * t * t))
        }
        return out
    }

    /// A smooth Catmull-Rom curve through `anchors`, returned as the full sampled
    /// polyline (including the first anchor). Open runs clamp their end tangents
    /// by duplicating the endpoints; closed loops wrap around.
    static func catmullRom(through anchors: [Vector2], closed: Bool,
                           tolerance: Double = CurveSampling.tolerance) -> [Vector2] {
        let n = anchors.count
        guard n >= 3 else { return anchors }   // 0/1/2 points: nothing to smooth

        func at(_ index: Int) -> Vector2 {
            if closed { return anchors[((index % n) + n) % n] }
            return anchors[min(max(index, 0), n - 1)]
        }

        var out: [Vector2] = [anchors[0]]
        let lastSegment = closed ? n : n - 1
        for i in 0..<lastSegment {
            let p0 = at(i - 1), p1 = at(i), p2 = at(i + 1), p3 = at(i + 2)
            // The span is a cubic, and its bend is read off the Bezier it is.
            let c1 = p1 + (p2 - p0) / 6, c2 = p2 - (p3 - p1) / 6
            let bend = max((p1 - c1 * 2 + c2).length, (c1 - c2 * 2 + p2).length)
            let steps = segments(forLength: (p2 - p1).length, bend: bend, degree: 3, tolerance: tolerance)
            // On a closed loop the final segment's t = 1 lands back on the start,
            // which the closed contour already implies — so skip it.
            let top = (closed && i == lastSegment - 1) ? steps - 1 : steps
            guard top >= 1 else { continue }
            for s in 1...top {
                let t = Double(s) / Double(steps)
                out.append(catmullRomPoint(p0, p1, p2, p3, t))
            }
        }
        return out
    }

    /// The centripetal Catmull-Rom curve through `anchors` (Yuksel, Schaefer, and
    /// Keyser, 2011), returned as `catmullRom` returns the uniform one. A repeated
    /// anchor is taken once, and an open run's ends go on straight for a span.
    static func centripetal(through anchors: [Vector2], closed: Bool,
                            tolerance: Double = CurveSampling.tolerance) -> [Vector2] {
        func apart(_ a: Vector2, _ b: Vector2) -> Double { hypot(b.x - a.x, b.y - a.y) }
        let anchors = distinct(anchors, closed: closed, apart: apart), n = anchors.count
        guard n >= 3 else { return anchors }
        var out: [Vector2] = [anchors[0]]
        for i in 0..<(closed ? n : n - 1) {
            let p1 = anchors[i], p2 = anchors[(i + 1) % n], chord = p2 - p1
            // The chord itself at an open end, never a point set a chord past it:
            // on a chord too short for that the point lands back on the anchor.
            let before = closed || i > 0 ? p1 - anchors[(i - 1 + n) % n] : chord
            let after = closed || i < n - 2 ? anchors[(i + 2) % n] - p2 : chord
            let length = hypot(chord.x, chord.y), along = chord / length
            let behind = hypot(before.x, before.y), beyond = hypot(after.x, after.y)
            let c1 = p1 + (along + before / behind) * centripetalReach(behind: behind, ahead: length)
            let c2 = p2 - (along + after / beyond) * centripetalReach(behind: beyond, ahead: length)
            let steps = cubic(from: p1, control1: c1, control2: c2, end: p2, tolerance: tolerance)
            out += closed && i == n - 1 ? steps.dropLast() : steps[...]
        }
        return out
    }

    /// `points` with each one no distance from the one before it left out, and on
    /// a closed run the last when it is none from the first.
    static func distinct<Point>(_ points: [Point], closed: Bool, apart: (Point, Point) -> Double) -> [Point] {
        var kept: [Point] = []
        kept.reserveCapacity(points.count)
        for p in points {
            if let last = kept.last, apart(p, last) == 0 { continue }
            kept.append(p)
        }
        while closed, kept.count > 1, apart(kept[kept.count - 1], kept[0]) == 0 { kept.removeLast() }
        return kept
    }

    /// How far a centripetal span's handle stands from one of its two points, along
    /// the sum of the two unit directions the curve runs in there: the span's own
    /// chord, of length `ahead`, and the neighboring chord, of length `behind`.
    ///
    /// The time between two points is the square root of the distance between them.
    /// The published control point, gathered by chord, gives both directions this
    /// one length, with no term to cancel against another or to run out of range
    /// where one chord is far shorter than the other.
    static func centripetalReach(behind: Double, ahead: Double) -> Double {
        let a = behind.squareRoot(), b = ahead.squareRoot()
        return ahead * (a / (a + b)) / 3
    }

    /// Uniform Catmull-Rom interpolation on the segment between `p1` and `p2`.
    private static func catmullRomPoint(_ p0: Vector2, _ p1: Vector2, _ p2: Vector2,
                                        _ p3: Vector2, _ t: Double) -> Vector2 {
        let t2 = t * t
        let t3 = t2 * t
        return (p1 * 2.0
                + (p2 - p0) * t
                + (p0 * 2.0 - p1 * 5.0 + p2 * 4.0 - p3) * t2
                + (p1 * 3.0 - p0 - p2 * 3.0 + p3) * t3) * 0.5
    }
}

/// Which curve threads a list of points when you ask for a smooth curve
/// through them (`drawCurve`, `Contour(curveThrough:)`, `Shape(curveThrough:)`).
///
/// - `.catmullRom` sets each point's tangent from its two neighbors and
///   nothing else. Local and cheap, the default, and the one `Path.curve(to:)`
///   runs use.
/// - `.centripetal` is the same curve paced by the distance between the points,
///   so it takes a short gap slowly and a long one fast. It bends less where the
///   points bunch up, and never loops or comes to a cusp between two of them.
/// - `.hobby` fits the whole run at once so the bend flows evenly from point
///   to point, the curve a practiced hand draws through a few dots. The typed
///   form is `HobbySpline`, which also hands back the Béziers themselves;
///   `.hobby(tension:curl:)` tunes it.
public struct Spline: Equatable, Sendable {
    enum Kind: Equatable, Sendable {
        case catmullRom
        case centripetal
        case hobby(tension: Double, curl: Double)
    }
    let kind: Kind

    /// Tangents from the neighbors, one point at a time.
    public static let catmullRom = Spline(kind: .catmullRom)

    /// Tangents from the neighbors and how far away each of them is: the curve to
    /// choose where some points stand close together and others far apart.
    public static let centripetal = Spline(kind: .centripetal)

    /// Hobby's fit at its natural tension and curl.
    public static let hobby = Spline(kind: .hobby(tension: 1, curl: 1))

    /// Hobby's fit with the control points pulled in by `tension` (from 0.75
    /// up; 1 is natural, 2 hugs the chords) and the ends of an open curve bent
    /// by `curl` (1 matches the neighbor's bend, 0 runs straight out).
    public static func hobby(tension: Double = 1, curl: Double = 1) -> Spline {
        Spline(kind: .hobby(tension: tension, curl: curl))
    }

    /// The curve through `points`, flattened to a polyline that starts on the
    /// first point. A closed run leaves out the sample that lands back on it.
    func sampled(through points: [Vector2], closed: Bool,
                 tolerance: Double = CurveSampling.tolerance) -> [Vector2] {
        switch kind {
        case .catmullRom:
            return CurveSampling.catmullRom(through: points, closed: closed, tolerance: tolerance)
        case .centripetal:
            return CurveSampling.centripetal(through: points, closed: closed, tolerance: tolerance)
        case .hobby(let tension, let curl):
            return HobbySpline(through: points, closed: closed, tension: tension, curl: curl)
                .sampledPoints(tolerance: tolerance)
        }
    }
}

public extension Contour {
    /// A smooth contour passing through `points`. Closed loops wrap for
    /// seamless smoothness; open ones clamp their ends. `spline` picks the
    /// curve: `.catmullRom` (the default), `.centripetal`, or `.hobby`.
    init(curveThrough points: [Vector2], closed: Bool = true, spline: Spline = .catmullRom) {
        self.init(spline.sampled(through: points, closed: closed), closed: closed)
    }
}

public extension Shape {
    /// A single-contour shape whose outline is a smooth curve through `points`
    /// (see `Contour(curveThrough:closed:spline:)`).
    init(curveThrough points: [Vector2], closed: Bool = true, spline: Spline = .catmullRom) {
        self.init(contours: [Contour(curveThrough: points, closed: closed, spline: spline)])
    }
}
