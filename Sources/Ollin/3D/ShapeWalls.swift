import Foundation

// The outlines a solid made from a flat shape stands its walls on, shared by
// `Mesh.extrude`, `Mesh.sweep`, and `Mesh.loft`.

extension Shape {

    /// Corners turning more than this (30°) keep a hard edge, on an outline and
    /// along a path alike.
    static let creaseCosine = cos(Double.pi / 6)

    /// Whether two unit directions meet at a corner that keeps a hard edge.
    static func turnsSharply(_ a: Vector2, _ b: Vector2) -> Bool { a.dot(b) < creaseCosine - 1e-9 }

    /// The closed outlines of this shape that bound its fill, each running with
    /// the fill on its left, and the triangles of the fill itself, which run
    /// counterclockwise.
    ///
    /// Which way an outline was drawn says nothing: the shape's own fill rule
    /// says where its inside is, and an outline drawn the other way round is
    /// turned, keeping its first point first. An outline with fill on both its
    /// sides (one square inside another, both counted in) bounds nothing and is
    /// left out. Outlines that cross each other or themselves change sides on
    /// the way round, and ones that lie along each other have the fill on both
    /// sides there, so those are resolved into the outlines of the region they
    /// fill.
    func walls() -> (outlines: [[Vector2]], fill: [Vector2]) {
        let rings = contours.compactMap { $0.isClosed ? Shape.cleanRing($0.points) : nil }
        let fill = Shape.counterclockwise(triangulatedFill())
        let facing = Shape.facing(rings, winding: winding)
        if Shape.bounds(facing, fill), !Shape.runAlongEachOther(rings) { return (facing, fill) }
        let resolved = union(Shape(contours: []))
        let outlines = resolved.contours.compactMap { Shape.cleanRing($0.points) }
        // Nothing is left of outlines that cancel each other out. A shape too
        // small to resolve still has its fill, and stays as it was drawn.
        guard !outlines.isEmpty else { return Shape.covered(by: fill) > 0 ? (facing, fill) : ([], []) }
        return (Shape.facing(outlines, winding: resolved.winding), Shape.counterclockwise(resolved.triangulatedFill()))
    }

    /// A fill's triangles turned over when they run clockwise. A fill goes round
    /// one way throughout, whichever way its outline was drawn, so the whole of
    /// it is asked: a triangle of no area has no side of its own.
    static func counterclockwise(_ fill: [Vector2]) -> [Vector2] {
        var area = 0.0
        for k in stride(from: 0, to: fill.count - 2, by: 3) {
            area += (fill[k + 1] - fill[k]).cross(fill[k + 2] - fill[k])
        }
        guard area < 0 else { return fill }
        var turned = fill
        for k in stride(from: 0, to: fill.count - 2, by: 3) { turned.swapAt(k + 1, k + 2) }
        return turned
    }

    /// A closed outline's points with repeats and the repeated closing point
    /// dropped, or `nil` when fewer than three are left.
    static func cleanRing(_ points: [Vector2]) -> [Vector2]? {
        var ring: [Vector2] = []
        ring.reserveCapacity(points.count)
        for p in points where p.x.isFinite && p.y.isFinite && p != ring.last { ring.append(p) }
        while ring.count > 1, ring[0] == ring[ring.count - 1] { ring.removeLast() }
        return ring.count >= 3 ? ring : nil
    }

    /// `ring` run the other way round, its first point still first.
    static func turned(_ ring: [Vector2]) -> [Vector2] { [ring[0]] + ring.dropFirst().reversed() }

    /// Whether the outlines enclose as much as the fill covers, which they do
    /// when none crosses another or itself.
    private static func bounds(_ outlines: [[Vector2]], _ fill: [Vector2]) -> Bool {
        var enclosed = 0.0, reach = 0.0, length = 0.0
        for ring in outlines {
            let origin = ring[0]
            for i in ring.indices {
                let a = ring[i], b = ring[(i + 1) % ring.count]
                enclosed += (a - origin).cross(b - origin) / 2
                reach = Swift.max(reach, abs(a.x), abs(a.y))
                length += (b - a).length
            }
        }
        let covered = Shape.covered(by: fill)
        // The fill's corners may carry single precision, which moves an edge by
        // that much of its distance from the origin.
        return abs(enclosed - covered) <= 1e-5 * Swift.max(abs(enclosed), covered) + 1e-6 * reach * length
    }

    /// The area a fill's triangles cover.
    private static func covered(by fill: [Vector2]) -> Double {
        var area = 0.0
        for k in stride(from: 0, to: fill.count - 2, by: 3) {
            let across = fill[k + 1] - fill[k], up = fill[k + 2] - fill[k]
            area += abs(across.cross(up)) / 2
        }
        return area
    }

    /// Whether two straight edges lie along each other for some of their length:
    /// of two outlines that stand side by side, or of one that runs out and back
    /// along a slit. The edges are read from left to right, each against those
    /// it overlaps that way.
    private static func runAlongEachOther(_ outlines: [[Vector2]]) -> Bool {
        struct Edge {
            let from: Vector2, to: Vector2
            let along: Vector2, length: Double
            let low: Double, high: Double
            init(_ p: Vector2, _ q: Vector2) {
                (from, to) = p.x < q.x ? (p, q) : (q, p)
                length = (to - from).length
                along = length > 0 ? (to - from) / length : .zero
                low = Swift.min(p.y, q.y)
                high = Swift.max(p.y, q.y)
            }

            /// Whether `other`, the shorter of the two, lies on this one.
            func carries(_ other: Edge) -> Bool {
                let near = length * 1e-9, a = other.from - from, b = other.to - from
                guard abs(along.cross(a)) <= near, abs(along.cross(b)) <= near else { return false }
                let p = along.dot(a), q = along.dot(b)
                return Swift.min(Swift.max(p, q), length) - Swift.max(Swift.min(p, q), 0) > near
            }
        }
        let edges = outlines.flatMap { ring in ring.indices.map { Edge(ring[$0], ring[($0 + 1) % ring.count]) } }
            .sorted { $0.from.x < $1.from.x }
        var open: [Edge] = []
        for edge in edges {
            open.removeAll { $0.to.x < edge.from.x }
            for other in open where other.low <= edge.high && edge.low <= other.high {
                if other.length >= edge.length ? other.carries(edge) : edge.carries(other) { return true }
            }
            open.append(edge)
        }
        return false
    }

    private struct Box {
        var low: Vector2, high: Vector2
        init(_ points: [Vector2]) {
            low = points[0]; high = points[0]
            for p in points {
                low = Vector2(Swift.min(low.x, p.x), Swift.min(low.y, p.y))
                high = Vector2(Swift.max(high.x, p.x), Swift.max(high.y, p.y))
            }
        }
    }

    /// Each outline turned to run with the fill on its left, and left out when
    /// the fill is on both its sides or on neither (`keepingAll` keeps those as
    /// they were drawn).
    static func facing(_ rings: [[Vector2]], winding: FillWinding, keepingAll: Bool = false) -> [[Vector2]] {
        let boxes = rings.map(Box.init)
        return rings.indices.compactMap { r in
            let (left, right) = sides(of: r, in: rings, boxes: boxes, winding: winding)
            if left == right { return keepingAll ? rings[r] : nil }
            return left ? rings[r] : turned(rings[r])
        }
    }

    /// Whether the fill is on the left and on the right of `rings[r]`, read at
    /// the middle of its longest edge.
    ///
    /// A ray from that point toward one side counts every other edge it crosses,
    /// which is the winding number just off the edge on that side; the number on
    /// the other side differs by the edge itself, and by any other outline's that
    /// lies on it. Nothing steps off the edge by a small amount, so an outline
    /// may be as thin as it likes.
    private static func sides(of r: Int, in rings: [[Vector2]], boxes: [Box],
                              winding: FillWinding) -> (left: Bool, right: Bool) {
        let ring = rings[r]
        var longest = 0, most = -1.0
        for i in ring.indices {
            let length = (ring[(i + 1) % ring.count] - ring[i]).lengthSquared
            if length > most { most = length; longest = i }
        }
        let a = ring[longest], b = ring[(longest + 1) % ring.count]
        let from = (a + b) * 0.5, along = b - a
        // Along +x from a steep edge, along +y from a shallow one.
        let steep = abs(along.y) >= abs(along.x)
        var count = 0, here = 0
        for (k, other) in rings.enumerated() {
            let box = boxes[k]
            if steep ? (from.y < box.low.y || from.y > box.high.y || from.x > box.high.x)
                     : (from.x < box.low.x || from.x > box.high.x || from.y > box.high.y) { continue }
            for i in other.indices {
                let p = other[i], q = other[(i + 1) % other.count]
                if p == a && q == b { here += 1; continue }
                if p == b && q == a { here -= 1; continue }
                if steep {
                    guard (p.y > from.y) != (q.y > from.y) else { continue }
                    let x = p.x + (q.x - p.x) * (from.y - p.y) / (q.y - p.y)
                    if x > from.x { count += q.y > p.y ? 1 : -1 }
                } else {
                    guard (p.x > from.x) != (q.x > from.x) else { continue }
                    let y = p.y + (q.y - p.y) * (from.x - p.x) / (q.x - p.x)
                    if y > from.y { count += q.x < p.x ? 1 : -1 }
                }
            }
        }
        // The left of an edge counts one more than its right, for each time it
        // is walked this way.
        let rayIsLeft = steep ? along.y < 0 : along.x > 0
        let left = rayIsLeft ? count : count + here
        func filled(_ number: Int) -> Bool { winding == .nonZero ? number != 0 : number % 2 != 0 }
        return (filled(left), filled(left - here))
    }
}
