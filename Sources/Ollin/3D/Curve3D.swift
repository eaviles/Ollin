import Foundation

/// A path through space: an ordered run of 3D points, open or closed, with a
/// frame at every point that turns with the path and never twists about it.
///
/// It is the spine a profile travels along (`Mesh.sweep(_:along:)`), and the
/// rail a thing rides when it should face the way the path goes: a bead on a
/// wire, a car on a roller coaster, a camera on a track. The points are joined
/// by straight segments, so a curve wants enough of them;
/// `Curve3D(curveThrough:closed:segments:)` threads a smooth one through a few.
///
/// ```swift
/// let knot = Curve3D(curveThrough: anchors, closed: true)
/// drawMesh(.sweep(Profile.star(points: 5, outerRadius: 0.2, innerRadius: 0.1), along: knot))
///
/// let f = knot.frame(at: time * 0.1)            // a bead riding the loop
/// withState {
///     translate(f.position)
///     rotate(f.rotation)                         // x, y, z onto normal, binormal, tangent
///     drawBox(width: 0.3, height: 0.1, depth: 0.5)
/// }
/// ```
///
/// **The frames do not twist.** Each one is carried to the next by two
/// reflections (the double reflection method), which turns it exactly as far
/// as the path bends and not at all about the path, so a flat ribbon swept
/// along a knot stays flat to the knot instead of corkscrewing. The first
/// frame stands upright: its `binormal` leans toward world up (`+y`), or its
/// `normal` toward `+x` when the path starts straight up or down, so a path
/// heading along `+z` carries a profile exactly the way `Mesh.extrude` does.
/// `up` names another direction to lean toward, for a path whose start moves
/// through the vertical, where the upright rule changes its mind at once.
/// On a closed curve the frames carried once around generally come back
/// turned (a curve that is not flat makes them), and that leftover turn is
/// spread evenly along the walked length so the loop meets itself with no
/// seam.
public struct Curve3D: Equatable, Sendable {

    /// The points the path runs through, in order.
    public let points: [Vector3]

    /// Whether the last point joins back to the first.
    public let isClosed: Bool

    /// The frame at each point, paired with `points` by index.
    public let frames: [Frame]

    /// The distance walked to each point from the first; one entry per point.
    let walked: [Double]

    /// The direction the first frame's `binormal` leans toward, where the path was
    /// given one; `nil` for the upright start.
    public let up: Vector3?

    /// The points where the path turns a hard corner, by index.
    let corners: [Int: Corner]

    /// The distance walked along the segments end to end, plus the closing
    /// segment back to the start when the curve is closed.
    public let length: Double

    /// A path through `points` as given, joined by straight segments. `closed`
    /// joins the last point back to the first. `up` is the direction a profile's
    /// +y leans toward where the path starts, +y itself when it is left out; one
    /// that lies along the path there has nowhere to lean, and the start is then
    /// the upright one.
    public init(_ points: [Vector3], closed: Bool = false, up: Vector3? = nil) {
        self.init(points, closed: closed, up: up, startNormal: { Curve3D.startNormal($0, up: up) })
    }

    /// A path whose first frame's normal `startNormal` picks from the first
    /// tangent (`Mesh.tube(along:)` starts its rings off the tangent crossed
    /// with world up). `ends` is the way an open path runs at its first and last
    /// point, when the caller knows the curve the points were taken from.
    init(_ points: [Vector3], closed: Bool, ends: (Vector3, Vector3)? = nil, up: Vector3? = nil,
         startNormal: (Vector3) -> Vector3) {
        self.points = points
        self.isClosed = closed
        self.up = up
        var walked = [Double]()
        walked.reserveCapacity(points.count)
        var total = 0.0
        for i in points.indices {
            if i > 0 { total += (points[i] - points[i - 1]).length }
            walked.append(total)
        }
        if closed, points.count > 1 { total += (points[0] - points[points.count - 1]).length }
        self.walked = walked
        self.length = total
        var (tangents, corners) = Curve3D.tangents(points, closed: closed, length: total)
        if let ends, !closed, let last = points.indices.last, last > 0 {
            tangents[0] = ends.0.direction(or: tangents[0])
            tangents[last] = ends.1.direction(or: tangents[last])
        }
        self.corners = corners
        self.frames = Curve3D.rotationMinimizingFrames(points, tangents: tangents, corners: corners, closed: closed, walked: walked,
                                                       length: total, startNormal: startNormal)
    }

    /// A smooth path threaded through `points` (a Catmull-Rom curve, the same
    /// one `Contour(curveThrough:)` draws in the plane), flattened to straight
    /// steps: about `segments` of them between two neighboring points, more
    /// across a long gap and fewer across a short one. Closed loops wrap for a
    /// seamless curve; open ones clamp their ends. Fewer than three points are
    /// kept as given, and `segments` is held where the path reaches a million
    /// points.
    ///
    /// `spline` picks the curve: `.catmullRom` (the default), or `.centripetal`,
    /// which keeps from swinging wide or looping where some points stand close
    /// together and others far apart. `up` is the direction a profile's +y leans
    /// toward where the path starts, as in `init(_:closed:up:)`.
    public init(curveThrough points: [Vector3], closed: Bool = false, spline: Spline3D = .catmullRom,
                segments: Int = 16, up: Vector3? = nil) {
        self.init(Curve3D.threaded(through: points, closed: closed, spline: spline,
                                   segments: min(max(segments, 1), Curve3D.mostPoints)),
                  closed: closed, up: up)
    }

    /// A copy whose points march an even `spacing` apart along the walked path,
    /// keeping `isClosed` and `up`, with the frames worked out again. A sweep lays
    /// one copy of its shape at each point of the path, so a twist or a taper
    /// along a path of few points turns in visible steps; respaced, it turns
    /// smoothly. An open path keeps its last point, so its last step may come
    /// out shorter, as may a closed path's step back to the start. A `spacing`
    /// past the path's whole length leaves an open path its two ends, and one
    /// that would cut it into more than a million points is held there. A path
    /// of fewer than two points, or a `spacing` that is not positive, comes
    /// back unchanged.
    public func resampled(spacing wanted: Double) -> Curve3D {
        guard points.count >= 2, wanted > 0, wanted.isFinite, length > 0, length.isFinite else { return self }
        let spacing = max(wanted, length / Double(Curve3D.mostPoints - 1))
        // What counts as landing on an end: a billionth of a step, or of the
        // whole path where a step is longer than that.
        let landed = min(spacing, length) * 1e-9
        // Each point's place is counted from the start, so a million steps drift
        // no more than one.
        let steps = Int((length / spacing * (1 + 1e-12) + 1e-9).rounded(.down))
        var result = [points[0]]
        result.reserveCapacity(steps + 2)
        let count = points.count, spans = isClosed ? count : count - 1
        var i = 0
        func end(_ i: Int) -> Double { i + 1 < count ? walked[i + 1] : length }
        for step in 1..<(steps + 1) {
            let place = Double(step) * spacing
            // A closed walk that lands back on its start has no closing step left
            // to make, and an open one keeps its own end.
            if length - place <= landed { break }
            while i + 1 < spans, end(i) < place { i += 1 }
            let a = points[i], b = points[(i + 1) % count], segment = end(i) - walked[i]
            result.append(segment > 0 ? a + (b - a) * ((place - walked[i]) / segment) : b)
        }
        // An open path keeps its end, however short the last step.
        if !isClosed { result.append(points[count - 1]) }
        return Curve3D(result, closed: isClosed, up: up)
    }

    /// The point a fraction `t` of the way along the path *by walked length*.
    /// An open path clamps `t` to `0...1`; a closed one wraps it, so `1.25`
    /// is a quarter of the way round again and a clock can run straight into
    /// it.
    public func point(at t: Double) -> Vector3 {
        guard let place = locate(t) else { return points.first ?? .zero }
        let a = points[place.index], b = points[(place.index + 1) % points.count]
        return a + (b - a) * place.weight
    }

    /// The frame a fraction `t` of the way along the path by walked length,
    /// the same measure `point(at:)` takes and with the same clamping and
    /// wrapping. Between two points it turns steadily from one point's frame
    /// to the next, and at a point it is that point's frame.
    public func frame(at t: Double) -> Frame {
        guard let place = locate(t) else {
            return frames.first ?? Frame(position: .zero, tangent: .unitZ, normal: .unitX, binormal: .unitY)
        }
        let a = frames[place.index]
        guard place.weight > 0 else { return a }
        let b = frames[(place.index + 1) % frames.count]
        return Curve3D.between(a, b, place.weight, position: point(at: t))
    }

    /// Which segment a fraction lands on (its first point's index) and how far
    /// through it; nil for a path with fewer than two points or no length.
    private func locate(_ t: Double) -> (index: Int, weight: Double)? {
        let n = points.count
        guard n >= 2, length > 0, t.isFinite else { return nil }
        let f = isClosed ? t - t.rounded(.down) : Swift.min(Swift.max(t, 0), 1)
        let target = f * length
        // The last point whose walked distance has not passed the target.
        var lo = 0, hi = n - 1
        while lo < hi {
            let mid = (lo + hi + 1) / 2
            if walked[mid] <= target { lo = mid } else { hi = mid - 1 }
        }
        if !isClosed && lo == n - 1 { lo = n - 2 }
        let end = lo + 1 < n ? walked[lo + 1] : length
        let span = end - walked[lo]
        let weight = span > 0 ? Swift.min(Swift.max((target - walked[lo]) / span, 0), 1) : 0
        if weight >= 1 { return ((lo + 1) % n, 0) }
        return (lo, weight)
    }
}

public extension Curve3D {
    /// Where a path is and which way it faces at one place: the `tangent` it
    /// runs along, and the `normal` and `binormal` square to it that a
    /// profile is laid out in. The three are unit length and square to each
    /// other, and `binormal` is `tangent × normal`, so normal, binormal, and
    /// tangent stand the way x, y, and z do.
    struct Frame: Equatable, Sendable {
        /// The point on the path.
        public let position: Vector3
        /// The direction the path runs here. At a corner sharper than 30° it is
        /// the direction halfway between the one it arrives in and the one it
        /// leaves in.
        public let tangent: Vector3
        /// The first direction across the path: where a profile's x goes.
        public let normal: Vector3
        /// The second direction across the path: where a profile's y goes.
        public let binormal: Vector3

        /// The turn that takes the x, y, and z axes onto `normal`, `binormal`,
        /// and `tangent`. `rotate(frame.rotation)` after
        /// `translate(frame.position)` draws the model's xy-plane across the
        /// path and its z-axis along it.
        public var rotation: Rotation3D {
            Rotation3D(columns: normal, binormal, tangent)
        }

        /// The point `offset` away from the path in this frame's plane:
        /// `offset.x` along `normal` and `offset.y` along `binormal`. This is
        /// where a profile's point lands at this place on the path.
        public func point(_ offset: Vector2) -> Vector3 {
            position + normal * offset.x + binormal * offset.y
        }
    }
}

// MARK: - The frames (shared with `Mesh.tube(along:)`)

extension Curve3D {

    /// The first frame's normal for a path starting along `tangent`, its binormal
    /// leaning toward `up`, or upright where no direction is given or the one
    /// given lies along the path.
    static func startNormal(_ tangent: Vector3, up: Vector3?) -> Vector3 {
        guard let up else { return uprightNormal(tangent) }
        let toward = up.direction(or: .zero)
        let across = toward - tangent * toward.dot(tangent)
        guard across.length > 1e-6 else { return uprightNormal(tangent) }
        return across.normalized.cross(tangent).normalized
    }

    /// The first frame's normal for a path starting along `tangent`: upright,
    /// so the binormal leans toward `+y`, or toward `+x` when the path starts
    /// straight up or down. A path along `+z` gets `normal` `+x` and
    /// `binormal` `+y`, the axes `Mesh.extrude` lays a shape out in.
    static func uprightNormal(_ tangent: Vector3) -> Vector3 {
        if abs(tangent.y) < 0.99 {
            let binormal = (Vector3.unitY - tangent * tangent.y).normalized
            return binormal.cross(tangent).normalized
        }
        return (Vector3.unitX - tangent * tangent.x).normalized
    }

    /// The most points a path is cut into, a million: what `resampled` and a
    /// threaded curve stop at, so a spacing of almost nothing is a fine path
    /// rather than a program that never comes back.
    static let mostPoints = 1 << 20

    /// A place where the path turns more than 30°: the directions it arrives
    /// and leaves in, and the turn from one to the other.
    struct Corner: Equatable, Sendable {
        let arriving: Vector3
        let leaving: Vector3
        /// The axis the path turns about here. A path that doubles straight back
        /// turns about any line across it.
        let axis: Vector3
        /// How far it turns, up to π.
        let turn: Double

        init(arriving: Vector3, leaving: Vector3) {
            self.arriving = arriving
            self.leaving = leaving
            let cross = arriving.cross(leaving)
            turn = cross.length > 1e-6 ? atan2(cross.length, arriving.dot(leaving)) : .pi
            axis = cross.length > 1e-6 ? cross.normalized : Curve3D.perpendicular(.unitY, to: arriving)
        }

        /// How much of its width a ring keeps when it is laid in the plane that
        /// halves the corner.
        var width: Double { cos(turn / 2) }
        /// The direction across the corner, from outside the bend to inside it.
        var bend: Vector3 { (leaving - arriving).normalized }
        /// The direction halfway between the two.
        var middle: Vector3 { Curve3D.perpendicular(Mesh.rotate(arriving, around: axis, by: turn / 2), to: axis) }
    }

    /// Two places this much of a path's length apart are one place.
    static let samePlace = 1e-9

    /// The direction the path runs at each point: the difference of the two
    /// neighbors (wrapping on a closed path, one-sided at an open end), and
    /// where the path turns a hard corner, the direction halfway between the two
    /// it joins, which is square to the plane that halves the corner. A point
    /// given twice looks past its double for its neighbors. A point whose
    /// neighbors coincide borrows the nearest direction that has a length, and a
    /// path with none at all runs along `+z`.
    static func tangents(_ points: [Vector3], closed: Bool, length: Double) -> ([Vector3], [Int: Corner]) {
        let n = points.count
        guard n > 1 else { return ([Vector3](repeating: .unitZ, count: n), [:]) }
        let near = length.isFinite ? length * samePlace : 0
        func same(_ a: Int, _ b: Int) -> Bool { (points[a] - points[b]).length <= near }
        /// The nearest point before each (`step` -1) or after it (1) that stands
        /// somewhere else.
        func neighbors(_ step: Int) -> [Int?] {
            var found = [Int?](repeating: nil, count: n)
            let order = step < 0 ? Array(0..<n) : Array((0..<n).reversed())
            for (k, i) in order.enumerated() {
                let beside = i + step
                if k == 0 {
                    guard closed else { continue }
                    var j = (beside + n) % n
                    while j != i, same(i, j) { j = (j + step + n) % n }
                    found[i] = j == i ? nil : j
                } else {
                    found[i] = same(i, beside) ? found[beside] : beside
                }
            }
            return found
        }
        let before = neighbors(-1), after = neighbors(1)
        var tangents = [Vector3?](repeating: nil, count: n)
        var corners: [Int: Corner] = [:]
        for i in 0..<n {
            // A point given again is the one before it, corner and all.
            if i > 0, same(i, i - 1) {
                corners[i] = corners[i - 1]
                tangents[i] = tangents[i - 1]
                continue
            }
            if let b = before[i], let a = after[i] {
                let arriving = (points[i] - points[b]).normalized, leaving = (points[a] - points[i]).normalized
                let corner = Corner(arriving: arriving, leaving: leaving)
                if arriving.dot(leaving) < Shape.creaseCosine - 1e-9 {
                    corners[i] = corner
                    tangents[i] = corner.middle
                    continue
                }
            }
            let d = points[after[i] ?? i] - points[before[i] ?? i]
            let length = d.length
            if length > 0, length.isFinite { tangents[i] = d / length }
        }
        guard let firstGood = tangents.firstIndex(where: { $0 != nil }) else {
            return ([Vector3](repeating: .unitZ, count: n), [:])
        }
        var out = [Vector3](repeating: .unitZ, count: n)
        var last = tangents[firstGood]!
        for i in 0..<n {
            if let t = tangents[i] { last = t }
            out[i] = last
        }
        return (out, corners)
    }

    /// Rotation-minimizing frames along `points` by double reflection (Wang,
    /// Jüttler, Zheng, and Liu, 2008): each frame is reflected across the
    /// plane bisecting the segment to the next point, then across the plane
    /// that brings its reflected tangent onto the next tangent. Two
    /// reflections make a rotation, and this one turns the frame with the
    /// path without spinning it about the path. At a corner the frame turns with
    /// the corner, about its axis, so it runs unturned along a straight leg
    /// however the corners at its two ends lie. `startNormal` picks the first
    /// frame's normal from the first tangent. On a closed path the turn left
    /// over after one trip round is undone gradually, in proportion to the
    /// walked length, so the last frame leads smoothly back into the first.
    static func rotationMinimizingFrames(_ points: [Vector3], tangents t: [Vector3],
                                         corners: [Int: Corner], closed: Bool,
                                         walked: [Double], length: Double,
                                         startNormal: (Vector3) -> Vector3) -> [Frame] {
        let n = points.count
        guard n > 0 else { return [] }
        var r = [Vector3](repeating: .zero, count: n)
        r[0] = perpendicular(startNormal(t[0]), to: t[0])
        let near = length.isFinite ? length * samePlace : 0
        /// The normal at point `i` carried along the leg to point `j`.
        func carried(_ normal: Vector3, from i: Int, to j: Int) -> Vector3 {
            // A point given twice is one place, with one frame.
            if (points[j] - points[i]).length <= near { return perpendicular(normal, to: t[j]) }
            let start = corners[i].map { perpendicular(Mesh.rotate(normal, around: $0.axis, by: $0.turn / 2), to: $0.leaving) }
            let end = reflected(start ?? normal, corners[i]?.leaving ?? t[i], from: points[i], to: points[j],
                                toward: corners[j]?.arriving ?? t[j])
            return corners[j].map { perpendicular(Mesh.rotate(end, around: $0.axis, by: $0.turn / 2), to: t[j]) } ?? end
        }
        for i in 0..<(n - 1) { r[i + 1] = carried(r[i], from: i, to: i + 1) }
        if closed, n > 2, length > 0 {
            // Carry the last frame across the closing segment and read how far
            // it has turned from the first one, about the first tangent.
            let back = carried(r[n - 1], from: n - 1, to: 0)
            let s0 = t[0].cross(r[0])
            let theta = atan2(back.dot(s0), back.dot(r[0]))
            for i in 1..<n {
                let turn = -theta * walked[i] / length
                r[i] = perpendicular(Mesh.rotate(r[i], around: t[i], by: turn), to: t[i])
            }
        }
        return (0..<n).map { i in
            Frame(position: points[i], tangent: t[i], normal: r[i], binormal: t[i].cross(r[i]).normalized)
        }
    }

    // MARK: The rings a solid is laid on

    /// One ring of a solid carried along the path: where a flat shape is laid,
    /// and which way its walls face there.
    struct Ring {
        /// How far along the path, by walked length.
        let fraction: Double
        /// The plane the shape is laid in.
        let frame: Frame
        /// The frame square to the leg this ring belongs to. Away from a corner
        /// it is `frame`.
        let leg: Frame
        /// The direction a corner stretches the shape along, and by how much.
        var bend = Vector3.zero
        var stretch = 1.0
        /// How far the shape leans along the path, for each unit it reaches
        /// across it: beside a corner a ring leans toward the corner's plane.
        var lean = Vector3.zero
        /// Whether the surface begins here, or ends here, rather than running
        /// on: a corner is a ring that closes and one that opens in its place,
        /// so the two legs keep a hard edge between them.
        var opens = false
        var closes = false

        /// A vector in the shape's plane, laid across the path here.
        func lay(_ d: Vector2) -> Vector3 {
            let across = frame.normal * d.x + frame.binormal * d.y
            if stretch != 1 { return across + bend * (across.dot(bend) * (stretch - 1)) }
            return lean == .zero ? across : across + frame.tangent * across.dot(lean)
        }

        /// The shape's point `p` on this ring.
        func place(_ p: Vector2) -> Vector3 { frame.position + lay(p) }
    }

    /// The sharpest corner whose legs meet in a miter: past a stretch of 4, the
    /// limit a stroke's miter has, the corner is cut off square to each leg.
    static let miterLimit = 4.0

    /// The rings a solid is laid on: one for each point of the path, a closed
    /// path's first again at its end, and at a corner one for each leg.
    ///
    /// The ring at a corner lies in the plane that halves it, where a leg's
    /// section is wider across the bend than it is square to the leg, so the
    /// shape is stretched by exactly that and both legs keep their width. Past
    /// `miterLimit` each leg instead ends square to itself, and a band joins
    /// the two ends.
    func rings() -> [Ring] {
        let n = points.count
        guard length > 0, length.isFinite else {
            let plain = (0..<n).map { i in Ring(fraction: Double(i) / Double(max(n - 1, 1)), frame: frames[i], leg: frames[i]) }
            return isClosed ? plain + [Ring(fraction: 1, frame: frames[0], leg: frames[0])] : plain
        }
        var out: [Ring] = []
        out.reserveCapacity(n + corners.count * 3 + 1)
        let near = length * Curve3D.samePlace
        var last = -Double.infinity
        for i in 0..<n {
            // A point given twice is one ring, and a closed path's last point
            // given on its first is the end.
            if walked[i] - last <= near || (isClosed && i > 0 && length - walked[i] <= near) { continue }
            last = walked[i]
            out += rings(at: i, fraction: walked[i] / length, arriving: !isClosed || i > 0, leaving: true)
        }
        if isClosed { out += rings(at: 0, fraction: 1, arriving: true, leaving: false) }
        return out
    }

    private func rings(at i: Int, fraction: Double, arriving: Bool, leaving: Bool) -> [Ring] {
        let frame = frames[i]
        guard let corner = corners[i] else { return [Ring(fraction: fraction, frame: frame, leg: frame)] }
        let into = legFrame(i, leaving: false), out = legFrame(i, leaving: true)
        var rings: [Ring] = []
        let stretch = 1 / corner.width
        if stretch <= Curve3D.miterLimit {
            if arriving {
                rings.append(Ring(fraction: fraction, frame: frame, leg: into, bend: corner.bend, stretch: stretch, closes: true))
            }
            if leaving {
                rings.append(Ring(fraction: fraction, frame: frame, leg: out, bend: corner.bend, stretch: stretch, opens: true))
            }
        } else {
            if arriving {
                rings.append(Ring(fraction: fraction, frame: into, leg: into, closes: true))
                rings.append(Ring(fraction: fraction, frame: into, leg: frame, opens: true))
                rings.append(Ring(fraction: fraction, frame: out, leg: frame, closes: true))
            }
            if leaving { rings.append(Ring(fraction: fraction, frame: out, leg: out, opens: true)) }
        }
        return rings
    }

    /// The frame square to the leg that arrives at point `i`, or leaves it: the
    /// point's own frame, and at a corner that frame turned half the corner's
    /// turn back or on.
    private func legFrame(_ i: Int, leaving: Bool) -> Frame {
        let frame = frames[i]
        guard let corner = corners[i] else { return frame }
        let turn = corner.turn / (leaving ? 2 : -2)
        let tangent = leaving ? corner.leaving : corner.arriving
        let normal = Curve3D.perpendicular(Mesh.rotate(frame.normal, around: corner.axis, by: turn), to: tangent)
        return Frame(position: frame.position, tangent: tangent, normal: normal,
                     binormal: tangent.cross(normal).normalized)
    }

    /// The ring at a fraction between two points. It turns from one point's
    /// frame to the next like `frame(at:)`, and beside a corner it starts from
    /// the leg, so a straight leg is square to itself along its whole length.
    func ring(at t: Double) -> Ring {
        var frame = frame(at: t)
        if !corners.isEmpty, let place = locate(t), place.weight > 0 {
            let next = (place.index + 1) % points.count
            if corners[place.index] != nil || corners[next] != nil {
                frame = Curve3D.between(legFrame(place.index, leaving: true), legFrame(next, leaving: false),
                                        place.weight, position: frame.position)
            }
        }
        return Ring(fraction: t, frame: frame, leg: frame)
    }

    /// `rings` with the ones that stand close to a mitered corner leaned toward
    /// the corner's plane, `reach[i]` how far from the path the shape goes at
    /// ring `i`. On the inside of the bend a leg is cut short, by as much as the
    /// shape reaches that way, and a ring square to the leg there would stand
    /// beyond the cut, so the surface would fold back over itself. The lean
    /// fades out over twice the most the leg is cut, and keeps the leg's own
    /// cross-section as it is. Where that is more than the leg has room for, as
    /// between two corners close together, it fades evenly from one end of the
    /// leg to the other, so the rings keep their order as long as the two cuts
    /// do not cross.
    func leaned(_ rings: [Ring], reach: [Double]) -> [Ring] {
        guard !corners.isEmpty else { return rings }
        // The legs: the rings from one corner, or an end, to the next.
        var legs: [[Int]] = []
        for i in rings.indices {
            if i == 0 || rings[i].opens || rings[i - 1].closes { legs.append([]) }
            legs[legs.count - 1].append(i)
        }
        // A closed path that starts away from a corner runs on through its first
        // point, where its last ring lies on its first.
        if isClosed, legs.count > 1, !rings[0].opens { legs[0] = legs.removeLast() + legs[0] }

        var out = rings
        for leg in legs where leg.count > 2 {
            let first = rings[leg[0]], last = rings[leg[leg.count - 1]]
            var walk = [0.0]
            for k in 1..<leg.count {
                walk.append(walk[k - 1] + max(rings[leg[k]].fraction - rings[leg[k - 1]].fraction, 0) * length)
            }
            let run = walk[walk.count - 1], most = leg.reduce(0) { max($0, reach[$1]) }
            /// The tangent of half the turn: how far along the leg the cut runs
            /// for each unit across it.
            func slope(_ ring: Ring) -> Double { (ring.stretch * ring.stretch - 1).squareRoot() }
            let opening = first.opens && first.stretch > 1 ? slope(first) : 0
            let closing = last.closes && last.stretch > 1 ? slope(last) : 0
            let crowded = !(2 * (opening + closing) * most <= run)
            for (slope, cut, back) in [(opening, first, false), (closing, last, true)] where slope > 0 {
                let fade = crowded ? run : 2 * slope * most
                let inside = Curve3D.perpendicular(cut.bend, to: cut.leg.tangent)
                for k in 1..<(leg.count - 1) {
                    let away = back ? run - walk[k] : walk[k]
                    guard away < fade else { continue }
                    out[leg[k]].lean = out[leg[k]].lean + inside * (slope * (1 - away / fade) * (back ? -1 : 1))
                }
            }
        }
        return out
    }

    private static func between(_ a: Frame, _ b: Frame, _ weight: Double, position: Vector3) -> Frame {
        let turn = a.rotation.interpolated(to: b.rotation, weight)
        return Frame(position: position, tangent: Vector3.unitZ.rotated(by: turn),
                     normal: Vector3.unitX.rotated(by: turn), binormal: Vector3.unitY.rotated(by: turn))
    }

    /// The double reflection's step: `normal` (square to `tangent` at `from`)
    /// carried to `to`, where the path runs along `next`.
    private static func reflected(_ normal: Vector3, _ tangent: Vector3,
                                  from: Vector3, to: Vector3, toward next: Vector3) -> Vector3 {
        var rL = normal, tL = tangent
        let v1 = to - from
        let c1 = v1.dot(v1)
        if c1 > 0, c1.isFinite {
            rL = normal - v1 * (2 / c1 * v1.dot(normal))
            tL = tangent - v1 * (2 / c1 * v1.dot(tangent))
        }
        let v2 = next - tL
        let c2 = v2.dot(v2)
        var out = rL
        if c2 > 1e-24, c2.isFinite {
            out = rL - v2 * (2 / c2 * v2.dot(rL))
        }
        return perpendicular(out, to: next)
    }

    /// `v` with its part along the unit `axis` removed, at unit length; any
    /// direction square to `axis` when nothing is left.
    static func perpendicular(_ v: Vector3, to axis: Vector3) -> Vector3 {
        let p = v - axis * v.dot(axis)
        let length = p.length
        if length > 1e-12, length.isFinite { return p / length }
        let pick = abs(axis.x) < 0.9 ? Vector3.unitX : Vector3.unitY
        return (pick - axis * pick.dot(axis)).normalized
    }

    /// The curve `spline` names through `anchors`, flattened to points including
    /// the first anchor. Each span takes `segments` steps scaled by its
    /// length against the mean span, at least one and at most eight times
    /// `segments`, and past `mostPoints` in all every span gives up the same
    /// share. A closed loop leaves out the step that lands back on the start.
    static func threaded(through anchors: [Vector3], closed: Bool, spline: Spline3D, segments: Int) -> [Vector3] {
        let centripetal = spline.kind == .centripetal
        // Two anchors in one place are no time apart.
        func size(_ v: Vector3) -> Double { hypot(hypot(v.x, v.y), v.z) }
        let anchors = centripetal ? CurveSampling.distinct(anchors, closed: closed) { size($0 - $1) } : anchors
        let n = anchors.count
        guard n >= 3 else { return anchors }
        func at(_ index: Int) -> Vector3 {
            closed ? anchors[((index % n) + n) % n] : anchors[Swift.min(Swift.max(index, 0), n - 1)]
        }
        let spans = closed ? n : n - 1
        let lengths = (0..<spans).map { (at($0 + 1) - at($0)).length }
        let mean = lengths.reduce(0, +) / Double(spans)
        let wanted = lengths.map { length in
            let steps = mean > 0 ? (Double(segments) * length / mean).rounded() : 1
            return steps.isFinite ? Swift.min(Swift.max(steps, 1), Double(segments) * 8) : 1
        }
        // One step each is kept back, since a share is rounded down to at least
        // one; the first anchor is a point as well.
        let total = wanted.reduce(0, +), most = Double(mostPoints - 1)
        let share = total > most ? Swift.max(most - Double(spans), 0) / total : 1
        var out = [anchors[0]]
        out.reserveCapacity(Int(Swift.min(total, Swift.max(most, Double(spans)))) + 1)
        for i in 0..<spans {
            let p0 = at(i - 1), p1 = at(i), p2 = at(i + 1), p3 = at(i + 2)
            let steps = share < 1 ? Swift.max(Int(wanted[i] * share), 1) : Int(wanted[i])
            let top = (closed && i == spans - 1) ? steps - 1 : steps
            guard top >= 1 else { continue }
            if centripetal {
                let chord = p2 - p1
                // An open path's ends go on straight for a span.
                let before = closed || i > 0 ? p1 - p0 : chord, after = closed || i < spans - 1 ? p3 - p2 : chord
                let length = size(chord), behind = size(before), beyond = size(after), along = chord / length
                let into = CurveSampling.centripetalReach(behind: behind, ahead: length)
                let outOf = CurveSampling.centripetalReach(behind: beyond, ahead: length)
                let c1 = p1 + (along + before / behind) * into
                let c2 = p2 - (along + after / beyond) * outOf
                for s in 1...top {
                    let t = Double(s) / Double(steps), u = 1 - t
                    let near = p1 * (u * u * u) + c1 * (3 * u * u * t)
                    out.append(near + c2 * (3 * u * t * t) + p2 * (t * t * t))
                }
                continue
            }
            for s in 1...top {
                let u = Double(s) / Double(steps)
                let u2 = u * u, u3 = u2 * u
                out.append((p1 * 2
                            + (p2 - p0) * u
                            + (p0 * 2 - p1 * 5 + p2 * 4 - p3) * u2
                            + (p1 * 3 - p0 - p2 * 3 + p3) * u3) * 0.5)
            }
        }
        return out
    }
}

/// Which curve threads a list of points in space when you ask for a smooth path
/// through them (`Curve3D(curveThrough:closed:spline:segments:up:)`). The two go
/// by the same names as their twins in the plane, on `Spline`.
///
/// - `.catmullRom` sets each point's tangent from its two neighbors and nothing
///   else, and is the default.
/// - `.centripetal` is the same curve paced by the distance between the points,
///   so it takes a short gap slowly and a long one fast. It bends less where the
///   points bunch up, and never loops or comes to a cusp between two of them.
public struct Spline3D: Equatable, Sendable {
    enum Kind: Equatable, Sendable { case catmullRom, centripetal }
    let kind: Kind

    /// Tangents from the neighbors, one point at a time.
    public static let catmullRom = Spline3D(kind: .catmullRom)

    /// Tangents from the neighbors and how far away each of them is: the curve to
    /// choose where some points stand close together and others far apart.
    public static let centripetal = Spline3D(kind: .centripetal)
}

extension Rotation3D {
    /// The turn whose matrix has these three columns: the directions the x,
    /// y, and z axes are turned onto. They are taken to be unit length and
    /// square to each other, standing the way x, y, and z do.
    init(columns x: Vector3, _ y: Vector3, _ z: Vector3) {
        let m00 = x.x, m10 = x.y, m20 = x.z
        let m01 = y.x, m11 = y.y, m21 = y.z
        let m02 = z.x, m12 = z.y, m22 = z.z
        let trace = m00 + m11 + m22
        if trace > 0 {
            let s = (trace + 1).squareRoot() * 2
            self.init(x: (m21 - m12) / s, y: (m02 - m20) / s, z: (m10 - m01) / s, w: s / 4)
        } else if m00 > m11 && m00 > m22 {
            let s = (1 + m00 - m11 - m22).squareRoot() * 2
            self.init(x: s / 4, y: (m01 + m10) / s, z: (m02 + m20) / s, w: (m21 - m12) / s)
        } else if m11 > m22 {
            let s = (1 + m11 - m00 - m22).squareRoot() * 2
            self.init(x: (m01 + m10) / s, y: s / 4, z: (m12 + m21) / s, w: (m02 - m20) / s)
        } else {
            let s = (1 + m22 - m00 - m11).squareRoot() * 2
            self.init(x: (m02 + m20) / s, y: (m12 + m21) / s, z: s / 4, w: (m10 - m01) / s)
        }
    }
}
