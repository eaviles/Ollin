import Foundation

// MARK: - Sweeping a profile along a path

public extension Mesh {

    /// A 2D `shape` carried along a 3D `path`: the shape is laid across the
    /// path at every point and the copies are joined into a surface, a
    /// picture frame's molding run round a corner, a rope of any section, a
    /// horn that tapers and turns. The shape's origin rides on the path, its
    /// x along each frame's `normal` and its y along the `binormal`, so a
    /// path running straight along `+z` gives what `extrude(_:depth:)` gives.
    ///
    /// `scale` and `twist` are read at each point with the fraction of the way
    /// along the path by walked length (`0...1`): `scale` multiplies the
    /// shape's size there, and `twist` turns it by that many radians about the
    /// path, counterclockwise as the path comes toward you. Left out, the
    /// shape keeps its size and does not turn, because the path's frames never
    /// twist on their own (see `Curve3D`).
    ///
    /// ```swift
    /// let rail = Curve3D(curveThrough: anchors)
    /// drawMesh(.sweep(Profile.star(points: 4, outerRadius: 0.3, innerRadius: 0.12), along: rail,
    ///                 scale: { 1 - 0.8 * $0 }, twist: { $0 * .pi }))
    /// ```
    ///
    /// Every closed contour of the shape becomes a wall, holes included, and
    /// its walls face out of the solid whichever way the contour was drawn;
    /// an open contour becomes a sheet. A corner of the shape sharper than
    /// 30° keeps a hard edge down the whole sweep, and a gentler one is
    /// smoothed, so a square stays square and a circle reads round.
    /// `capped` closes the two ends of an open path with the shape's fill.
    ///
    /// The mesh carries uvs, laid so a picture reads the right way round from
    /// outside. `v` runs along the path, 0 at its start and 1 at its end by
    /// walked length. `u` runs round each contour by walked length, 0 and 1
    /// meeting at the contour's first point, left to right as you face the
    /// wall with the path's start at the top. So a picture's top edge lies at
    /// the path's start, and it stands upright on a path that runs downward;
    /// on a path that climbs, give the uvs a half turn
    /// (`Vector2(1 - u, 1 - v)`). A cap maps the shape's bounds, the shape's
    /// `+y` as the picture's top, read from outside at either end.
    ///
    /// On a closed path the last copy joins the first, so `scale` should come
    /// back to its starting value and `twist` to its start plus a whole number
    /// of turns, or the join shows.
    ///
    /// A sweep is a loft of one section: to change the shape on the way, see
    /// `loft(_:along:at:smoothed:scale:twist:capped:)`.
    static func sweep(_ shape: Shape, along path: Curve3D,
                      scale: (Double) -> Double = { _ in 1 },
                      twist: (Double) -> Double = { _ in 0 },
                      capped: Bool = true) -> Mesh {
        SweepBuilder.loft([shape], along: path, stations: [0], smoothed: false,
                          scale: scale, twist: twist, capped: capped)
    }

    /// A closed outline carried along a 3D `path` (the `Shape` form, for the
    /// `Profile` helpers' point lists).
    static func sweep(_ outline: [Vector2], along path: Curve3D,
                      scale: (Double) -> Double = { _ in 1 },
                      twist: (Double) -> Double = { _ in 0 },
                      capped: Bool = true) -> Mesh {
        sweep(Shape(outline, closed: true), along: path, scale: scale, twist: twist, capped: capped)
    }

    /// A surface through several 2D `sections` laid across a 3D `path`, one
    /// after another: a bottle that runs from a square foot to a round neck,
    /// a hull from its ribs, a horn whose section changes on the way. Each
    /// section sits at its fraction of the path's walked length in `at`
    /// (`0...1`; left out, the sections are spaced evenly from the start to
    /// the end, or round a closed path), placed in the path's frame the way
    /// `sweep(_:along:scale:twist:capped:)` places one shape, and the surface
    /// between two sections blends one into the next.
    ///
    /// ```swift
    /// let spine = Curve3D([Vector3(0, -1, 0), Vector3(0, 1, 0)])
    /// drawMesh(.loft([Shape(Profile.rectangle(width: 0.8, height: 0.8)),
    ///                 Shape(Profile.ellipse(radiusX: 0.5, radiusY: 0.5)),
    ///                 Shape(Profile.ellipse(radiusX: 0.15, radiusY: 0.15))],
    ///                along: spine, at: [0, 0.5, 1]))
    /// ```
    ///
    /// Every section is laid exactly where it was asked for, its own corners
    /// and all, and the outlines between are blends of their neighbors. The
    /// sections' outlines are matched point for point by the fraction of
    /// their length, every corner of every section kept as a point on all of
    /// them, and each closed outline's seam is turned to where it sits
    /// nearest the section before it, so the surface does not twist on its
    /// own. `smoothed` (the default) runs the surface as a smooth curve
    /// through three or more sections; off, it runs straight from each
    /// section to the next, like planks over ribs. Between two sections the
    /// blend is straight either way, and a section that is the halfway blend
    /// of its neighbors changes nothing.
    ///
    /// The walls follow the sweep's rules: a closed contour becomes a wall
    /// facing out and an open one a sheet; a corner sharper than 30° on any
    /// section keeps a hard edge down the whole loft, which softens where the
    /// other sections round it off; `v` runs along the path from its start
    /// and `u` round each outline by walked length, left to right as you
    /// face the wall with the path's start at the top; `scale` and `twist`
    /// are read at the fraction along the path; and `capped` closes an open
    /// path with the first and last section's fill. Sections are matched contour by
    /// contour in order, closed with closed and open with open, and a contour
    /// some section lacks is left out of the loft. On a closed path the last
    /// section blends back into the first, which keeps its seam where it was
    /// drawn.
    ///
    /// The sections keep their order along the path, whatever `at` says, so
    /// stations that move can be let run: one that reaches the station before it
    /// is held just past it, and one that leaves the path is held at its end.
    /// Two sections that meet make a step, the surface going from one outline to
    /// the other in place. An `at` of another count than the sections spaces
    /// them evenly, as if it were left out.
    static func loft(_ sections: [Shape], along path: Curve3D, at stations: [Double]? = nil,
                     smoothed: Bool = true,
                     scale: (Double) -> Double = { _ in 1 },
                     twist: (Double) -> Double = { _ in 0 },
                     capped: Bool = true) -> Mesh {
        let count = sections.count
        let placed: [Double]
        if let stations, stations.count == count {
            placed = SweepBuilder.heldInOrder(stations, closedPath: path.isClosed)
        } else {
            if let stations {
                Image.noteOnce("a loft of \(count) sections was given \(stations.count) stations in `at`; the sections were spaced evenly.",
                               key: "loft stations count")
            }
            let gaps = path.isClosed ? count : max(count - 1, 1)
            placed = (0..<count).map { Double($0) / Double(gaps) }
        }
        return SweepBuilder.loft(sections, along: path, stations: placed, smoothed: smoothed,
                                 scale: scale, twist: twist, capped: capped)
    }

    /// A surface through several closed outlines laid along a 3D `path` (the
    /// `Shape` form, for the `Profile` helpers' point lists). See
    /// `loft(_:along:at:smoothed:scale:twist:capped:)`.
    static func loft(_ outlines: [[Vector2]], along path: Curve3D, at stations: [Double]? = nil,
                     smoothed: Bool = true,
                     scale: (Double) -> Double = { _ in 1 },
                     twist: (Double) -> Double = { _ in 0 },
                     capped: Bool = true) -> Mesh {
        loft(outlines.map { Shape($0, closed: true) }, along: path, at: stations, smoothed: smoothed,
             scale: scale, twist: twist, capped: capped)
    }
}

/// One station of a sweep: where the shape is laid, how big, how turned.
private struct SweepPlacement {
    let ring: Curve3D.Ring
    let cosine: Double
    let sine: Double
    let size: Double
    /// -1 where the shape is turned half round by a negative size, else 1. A
    /// size of exactly 0 has no side of its own and takes its neighbor's.
    let side: Double

    init(ring: Curve3D.Ring, size: Double, side: Double, twist: Double) {
        self.ring = ring
        self.size = size
        self.side = side
        self.cosine = cos(twist)
        self.sine = sin(twist)
    }

    /// The shape's point `p` placed at this station.
    func place(_ p: Vector2) -> Vector3 { ring.place(laid(p)) }

    /// The shape's point `p` in its own plane, turned and sized for this station.
    func laid(_ p: Vector2) -> Vector2 { turned(p) * size }

    /// A direction in the shape's plane turned and laid across the path here.
    /// It keeps its length whatever the shape's size, so a shape shrunk to a
    /// point still has sides that face.
    func direction(_ d: Vector2) -> Vector3 { ring.lay(turned(d) * side) }

    private func turned(_ d: Vector2) -> Vector2 {
        Vector2(d.x * cosine - d.y * sine, d.x * sine + d.y * cosine)
    }
}

/// The grid a sweep or a loft is built on: one row per point of the path
/// (plus one per section that sits between points), and per contour the same
/// columns on every row, each row's outline the blend of the sections there.
private enum SweepBuilder {

    /// Two fractions along a path this close are one place.
    static let sameFraction = 1e-9

    /// The least two stations of a loft are kept apart: past `sameFraction`, so
    /// each section keeps a row of its own, and far under anything that shows.
    static let leastApart = 1e-8

    /// `stations` in ascending order along the path, each held at least
    /// `leastApart` from its neighbors and inside the path's own range (a closed
    /// path's 1 is its 0). A station that is not a number waits on the one
    /// before it. Stations already in order come back as they are.
    static func heldInOrder(_ stations: [Double], closedPath: Bool) -> [Double] {
        var held = stations
        var least = 0.0
        for k in held.indices {
            held[k] = held[k] > least ? held[k] : least
            least = held[k] + leastApart
        }
        var most = closedPath ? 1 - leastApart : 1
        for k in held.indices.reversed() {
            held[k] = min(held[k], most)
            most = held[k] - leastApart
        }
        return held
    }

    /// The path's own rings, with one inserted at each station that is not a
    /// point's own place, so a section lands exactly where it was asked for.
    /// Both lists ascend, so they are read once together.
    static func rows(of path: Curve3D, stations: [Double]) -> [Curve3D.Ring] {
        var waiting = path.length > 0 ? stations.filter { $0 > 0 && $0 < 1 }[...] : []
        var rows: [Curve3D.Ring] = []
        for ring in path.rings() {
            while let s = waiting.first, s < ring.fraction {
                waiting.removeFirst()
                if ring.fraction - s < sameFraction { continue }
                if let last = rows.last, s - last.fraction < sameFraction { continue }
                rows.append(path.ring(at: s))
            }
            rows.append(ring)
        }
        return rows
    }

    /// The fewest rows a stretch between two sections is cut into where the
    /// surface curves from one to the other.
    static let blendSteps = 16.0

    /// `rows` with more laid between the sections wherever the surface curves
    /// and the path's own points are too far apart to show it: a bottle lofted
    /// along two points would otherwise run straight from section to section.
    static func curved(_ rows: [Curve3D.Ring], of path: Curve3D, by blend: LoftBlend,
                       through outlines: [[[Vector2]]]) -> [Curve3D.Ring] {
        guard path.length > 0 else { return rows }
        let sizes = outlines.map { $0.reduce(0) { $1.reduce($0) { max($0, $1.length) } } }
        let bends = blend.stations.indices.map { k in
            zip(outlines, sizes).contains { blend.bends($0, after: k, size: $1) }
        }
        guard bends.contains(true) else { return rows }
        var out: [Curve3D.Ring] = []
        for (r, row) in rows.enumerated() {
            out.append(row)
            guard r + 1 < rows.count, !row.closes else { continue }
            let gap = rows[r + 1].fraction - row.fraction
            guard let (k, width) = blend.stretch(at: row.fraction + gap / 2), bends[k] else { continue }
            let steps = (gap / width * blendSteps - 1e-6).rounded(.up)
            guard steps > 1 else { continue }
            for j in 1..<Int(steps) { out.append(path.ring(at: row.fraction + gap * Double(j) / steps)) }
        }
        return out
    }

    /// The most vertices one sweep or loft lays, sixteen million.
    static let mostVertices = 1 << 24

    /// The side each row's shape is on: -1 where a negative size turns it half
    /// round, else 1. Where the size passes through 0 on the way, the solid
    /// closes to a point and opens again, as two cones do tip to tip, so the
    /// point is laid as two rows: one that ends the first cone, facing as it
    /// does, and one that begins the second. A crossing between two rows is
    /// given a point of its own.
    static func tipped(_ rows: inout [Curve3D.Ring], sizes: inout [Double], turns: inout [Double],
                       along path: Curve3D) -> [Double] {
        let from = (rows: rows, sizes: sizes, turns: turns), n = rows.count
        func side(_ size: Double) -> Double { size < 0 ? -1 : 1 }
        // A size of exactly 0 has no side of its own and takes its neighbor's.
        var before = [Double](repeating: 1, count: n), after = before
        if let sized = sizes.firstIndex(where: { $0 != 0 }) {
            var last = side(sizes[sized])
            for r in 0..<n { if sizes[r] != 0 { last = side(sizes[r]) }; before[r] = last }
            for r in (0..<n).reversed() { if sizes[r] != 0 { last = side(sizes[r]) }; after[r] = last }
        }
        func crosses(_ r: Int) -> Bool { r + 1 < n && !from.rows[r].closes && from.sizes[r] * from.sizes[r + 1] < 0 }
        func tip(_ r: Int) -> Bool { r > 0 && r + 1 < n && from.sizes[r] == 0 && !from.rows[r].closes && !from.rows[r].opens }
        let own = (0..<n).map { from.rows[$0].opens ? after[$0] : before[$0] }
        guard (0..<n).contains(where: { crosses($0) || tip($0) }) else { return own }

        rows = []; sizes = []; turns = []
        var sides: [Double] = []
        func lay(_ ring: Curve3D.Ring, _ size: Double, _ turn: Double, _ side: Double) {
            rows.append(ring); sizes.append(size); turns.append(turn); sides.append(side)
        }
        func layTip(_ ring: Curve3D.Ring, _ turn: Double, from: Double, to: Double) {
            var ending = ring, beginning = ring
            ending.closes = true
            beginning.opens = true
            lay(ending, 0, turn, from)
            lay(beginning, 0, turn, to)
        }
        for r in 0..<n {
            if tip(r) { layTip(from.rows[r], from.turns[r], from: before[r], to: after[r]); continue }
            lay(from.rows[r], from.sizes[r], from.turns[r], own[r])
            if crosses(r) {
                let t = from.sizes[r] / (from.sizes[r] - from.sizes[r + 1])
                let a = from.rows[r].fraction, b = from.rows[r + 1].fraction
                layTip(path.ring(at: a + (b - a) * t), from.turns[r] + (from.turns[r + 1] - from.turns[r]) * t,
                       from: before[r], to: after[r + 1])
            }
        }
        return sides
    }

    static func loft(_ sections: [Shape], along path: Curve3D, stations: [Double], smoothed: Bool,
                     scale: (Double) -> Double, twist: (Double) -> Double, capped: Bool) -> Mesh {
        guard path.points.count >= 2, !sections.isEmpty, sections.count == stations.count else {
            return Mesh(positions: [], indices: [])
        }
        // Every section's outlines, cleaned the way a sweep lays them, matched
        // in order: as many closed and as many open as every section has.
        let closedRings = SweepProfile.closedOutlines(of: sections).map { $0.map { LoftRing(points: $0, isClosed: true) } }
        let openRings = sections.map { SweepProfile.openOutlines(of: $0).map { LoftRing(points: $0, isClosed: false) } }
        let closedCount = closedRings.map(\.count).min() ?? 0
        let openCount = openRings.map(\.count).min() ?? 0
        guard closedCount + openCount > 0 else { return Mesh(positions: [], indices: []) }
        // The columns are counted before they are laid out, over all the outlines.
        var contours: [(closed: Bool, columns: LoftColumns)] = []
        var room = Mesh.mostVertices
        for (closed, rings) in (0..<closedCount).map({ c in (true, closedRings.map { $0[c] }) })
            + (0..<openCount).map({ c in (false, openRings.map { $0[c] }) }) {
            guard let columns = LoftColumns(rings, atMost: room) else {
                Image.noteOnce("a loft of \(sections.count) sections has more outline points than a mesh holds; nothing was laid.",
                               key: "loft too large")
                return Mesh(positions: [], indices: [])
            }
            room -= columns.sharp.count * sections.count
            contours.append((closed, columns))
        }

        let blend = LoftBlend(stations: stations, closedPath: path.isClosed, smoothed: smoothed)
        var rows = curved(rows(of: path, stations: stations), of: path, by: blend,
                          through: contours.map(\.columns.points))
        // A sharp corner is two columns, and a closed outline's first comes again.
        let width = contours.reduce(0) { $0 + $1.columns.sharp.count + $1.columns.sharp.count(where: { $0 }) + 1 }
        guard rows.count * width <= mostVertices else {
            Image.noteOnce("a sweep of \(width) outline points along \(rows.count) places is more than a mesh holds; nothing was laid.",
                           key: "sweep too large")
            return Mesh(positions: [], indices: [])
        }
        // The rings of one corner are one place, asked about once.
        var sizes: [Double] = [], turns: [Double] = []
        for (r, row) in rows.enumerated() {
            let again = r > 0 && rows[r - 1].fraction == row.fraction
            sizes.append(again ? sizes[r - 1] : scale(row.fraction))
            turns.append(again ? turns[r - 1] : twist(row.fraction))
        }
        let sides = tipped(&rows, sizes: &sizes, turns: &turns, along: path)
        let reach = contours.reduce(0) { $1.columns.points.reduce($0) { $1.reduce($0) { max($0, $1.length) } } }
        let placements = zip(path.leaned(rows, reach: sizes.map { abs($0) * reach }).enumerated(), sides).map { row, side in
            SweepPlacement(ring: row.element, size: sizes[row.offset], side: side, twist: turns[row.offset])
        }

        var positions: [Vector3] = []
        var normals: [Vector3] = []
        var uvs: [Vector2] = []
        var indices: [UInt32] = []
        // The closed outlines at the first and the last row, for the caps.
        var endRings: [[[Vector2]]] = [[], []]
        var skins: [Skin] = []
        for (closed, columns) in contours {
            var prepared: [SweepProfile.Prepared] = []
            prepared.reserveCapacity(rows.count)
            // One section is the same outline on every row.
            if sections.count == 1 {
                let only = columns.points[0]
                let ready = closed ? SweepProfile.closedColumns(only, sharp: columns.sharp)
                                   : SweepProfile.openColumns(only, sharp: columns.sharp)
                prepared = [SweepProfile.Prepared](repeating: ready, count: rows.count)
                if closed { endRings[0].append(only); endRings[1].append(only) }
            }
            for (r, row) in rows.enumerated() where sections.count > 1 {
                let points = blend.points(columns.points, at: row.fraction)
                if closed && (r == 0 || r == rows.count - 1) {
                    endRings[r == 0 ? 0 : 1].append(points)
                }
                prepared.append(closed ? SweepProfile.closedColumns(points, sharp: columns.sharp)
                                       : SweepProfile.openColumns(points, sharp: columns.sharp))
            }
            skins.append(Skin(prepared, placements: placements, closed: closed))
        }
        let joins = path.isClosed ? joins(skins, placements: placements) : nil
        for c in skins.indices {
            appendWalls(skins, c, placements: placements, joins: joins,
                        positions: &positions, normals: &normals, uvs: &uvs, indices: &indices)
        }

        var sealed = openCount == 0 && closedCount > 0
        if capped && !path.isClosed && closedCount > 0 {
            for (end, outward) in [(0, -1.0), (1, 1.0)] {
                let place = placements[end == 0 ? 0 : rows.count - 1]
                // A sweep that ends in a point is closed by its walls.
                if place.size == 0 { continue }
                let winding = sections[end == 0 ? 0 : sections.count - 1].winding
                let fill = SweepProfile.capTriangles(of: endRings[end], winding: winding)
                guard fill.count >= 3 else { sealed = false; continue }
                let box = SweepProfile.CapMap(fill)
                let normal = place.ring.frame.tangent * outward
                // Facing the far cap from outside, the shape's x runs to the
                // right; facing the near one, to the left.
                let leftToRight = outward > 0
                // Counterclockwise in the shape's plane faces along the path,
                // so the far cap wants it and the near one not. The fill goes
                // round one way throughout, so the whole of it says which: a
                // triangle of no area, its corners in a line, has no side of
                // its own to ask.
                var area = 0.0
                for k in stride(from: 0, to: fill.count - 2, by: 3) {
                    area += (fill[k + 1] - fill[k]).cross(fill[k + 2] - fill[k])
                }
                let turned = (area > 0) != (outward > 0)
                for k in stride(from: 0, to: fill.count - 2, by: 3) {
                    let first = UInt32(positions.count)
                    for p in [fill[k], fill[turned ? k + 2 : k + 1], fill[turned ? k + 1 : k + 2]] {
                        positions.append(place.place(p))
                        normals.append(normal)
                        uvs.append(box.map(p, leftToRight: leftToRight))
                    }
                    indices.append(first); indices.append(first + 1); indices.append(first + 2)
                }
            }
        } else if !path.isClosed {
            sealed = false
        } else if joins == nil {
            // The size or the turn ends elsewhere than it began, which leaves a
            // step where the loop closes.
            sealed = false
        }
        var mesh = Mesh(positions: positions, normals: normals, indices: indices, uvs: uvs)
        mesh.isClosed = sealed
        return mesh
    }

    /// One outline's walls before they are laid: its columns at every row, and
    /// where each of them stands.
    struct Skin {
        let prepared: [SweepProfile.Prepared]
        let closed: Bool
        /// `grid[row * width + column]`.
        let grid: [Vector3]
        var width: Int { prepared[0].columns.count }

        init(_ prepared: [SweepProfile.Prepared], placements: [SweepPlacement], closed: Bool) {
            self.prepared = prepared
            self.closed = closed
            var grid: [Vector3] = []
            grid.reserveCapacity(placements.count * prepared[0].columns.count)
            for (place, row) in zip(placements, prepared) {
                for column in row.columns { grid.append(place.place(column.point)) }
            }
            self.grid = grid
        }

        /// For each of these columns, the one of `other` that stands `shift`
        /// outline points further round.
        func columns(of other: Skin, shift: Int) -> [Int] {
            let there = other.prepared[0], points = there.outline.count
            var first = [Int](repeating: 0, count: points)
            for c in there.columns.indices.reversed() { first[there.columns[c].place] = c }
            return prepared[0].columns.map { first[(($0.place + shift) % points + points) % points] }
        }
    }

    /// Where an outline of a closed path's last ring lies on the first ring: on
    /// which outline, and by how many of its points round.
    struct Join { let onto: Int; let shift: Int }

    /// How a closed path's last ring lies on its first, for each outline in
    /// turn. An outline lies on itself when the size and turn come back as they
    /// were, some points further round when it looks the same after the turn it
    /// made (a square after a quarter), and on another when the two changed
    /// places (a pair after a half). `nil` when one lies nowhere, which leaves a
    /// step where the loop closes.
    static func joins(_ skins: [Skin], placements: [SweepPlacement]) -> [Join]? {
        guard let first = placements.first, let last = placements.last else { return nil }
        let begins = skins.map { $0.prepared[0].outline.map(first.laid) }
        let ends = skins.map { $0.prepared[$0.prepared.count - 1].outline.map(last.laid) }
        let near = 1e-9 * (begins + ends).reduce(0) { $1.reduce($0) { max($0, $1.length) } }
        var free = Set(skins.indices), found: [Join] = []
        for c in skins.indices {
            func shift(onto k: Int) -> Int? {
                let n = begins[k].count
                guard n == ends[c].count, skins[k].closed == skins[c].closed else { return nil }
                return (0..<(skins[c].closed ? n : 1)).first { s in
                    ends[c].indices.allSatisfy { (begins[k][($0 + s) % n] - ends[c][$0]).length <= near }
                }
            }
            guard let join = ([c] + skins.indices.filter { $0 != c }).lazy.filter({ free.contains($0) })
                .compactMap({ k in shift(onto: k).map { Join(onto: k, shift: $0) } }).first else { return nil }
            free.remove(join.onto)
            found.append(join)
        }
        return found
    }

    /// The walls of outline `c`: every row has the same columns and edges, and
    /// `joins` is how a closed path's last ring lies on its first.
    static func appendWalls(_ skins: [Skin], _ c: Int, placements: [SweepPlacement], joins: [Join]?,
                            positions: inout [Vector3], normals: inout [Vector3],
                            uvs: inout [Vector2], indices: inout [UInt32]) {
        let skin = skins[c], prepared = skin.prepared, grid = skin.grid
        let rows = placements.count
        let width = skin.width
        let base = positions.count
        positions.reserveCapacity(base + rows * width)
        normals.reserveCapacity(base + rows * width)
        uvs.reserveCapacity(base + rows * width)
        indices.reserveCapacity(indices.count + (rows - 1) * prepared[0].edges.count * 6)
        // Neighboring rows for the direction along the path: a path whose last
        // ring lies on its first reads past the join, on the outline it lies on
        // there, and any other is one-sided at its ends, as each leg is at a
        // corner.
        var past: [Vector3]?, ahead: [Vector3]?
        if let joins, !placements[0].ring.opens, rows > 2, let from = joins.firstIndex(where: { $0.onto == c }) {
            let behind = skins[from], on = skins[joins[c].onto]
            past = skin.columns(of: behind, shift: -joins[from].shift).map { behind.grid[(rows - 2) * behind.width + $0] }
            ahead = skin.columns(of: on, shift: joins[c].shift).map { on.grid[on.width + $0] }
        }
        for row in 0..<rows {
            let place = placements[row]
            for c in 0..<width {
                let column = prepared[row].columns[c]
                let here = grid[row * width + c]
                let before = place.ring.opens ? here : (row > 0 ? grid[(row - 1) * width + c] : past?[c] ?? here)
                let after = place.ring.closes ? here : (row + 1 < rows ? grid[(row + 1) * width + c] : ahead?[c] ?? here)
                let along = after - before
                var normal = place.direction(column.direction).cross(along)
                if !(normal.lengthSquared > 1e-16 * along.lengthSquared) || !normal.lengthSquared.isFinite {
                    // Nowhere to go along the path from here: the outline's own
                    // outward direction.
                    normal = place.direction(Vector2(column.direction.y, -column.direction.x))
                }
                positions.append(here)
                normals.append(normal.direction(or: place.ring.frame.normal))
                // The wall faces across × along. With `v` counting along the
                // path, a picture reads the right way round from that side
                // only when `u` counts against the outline's walk.
                uvs.append(Vector2(1 - column.walked, place.ring.fraction))
            }
        }
        for row in 0..<(rows - 1) where !placements[row].ring.closes {
            for edge in prepared[0].edges {
                let a = UInt32(base + row * width + edge.from)
                let b = UInt32(base + row * width + edge.to)
                let c = UInt32(base + (row + 1) * width + edge.to)
                let d = UInt32(base + (row + 1) * width + edge.from)
                indices.append(a); indices.append(b); indices.append(c)
                indices.append(a); indices.append(c); indices.append(d)
            }
        }
    }
}

/// One outline of one section, read by the fraction of its walked length.
private struct LoftRing {
    let points: [Vector2]
    let isClosed: Bool
    /// The length walked to each point, and for a closed ring one more entry,
    /// the walk back to the start.
    let walked: [Double]
    let total: Double

    init(points: [Vector2], isClosed: Bool) {
        self.points = points
        self.isClosed = isClosed
        let m = points.count
        var walked = [0.0]
        let steps = isClosed ? m : m - 1
        if steps > 0 {
            for i in 1...steps { walked.append(walked[i - 1] + (points[i % m] - points[i - 1]).length) }
        }
        self.walked = walked
        self.total = walked[walked.count - 1]
    }

    /// Each point's fraction of the walk, in order; a closed ring's first
    /// point is 0 and no point reaches 1.
    var fractions: [Double] {
        let m = points.count
        return (0..<m).map { i in
            total > 0 ? walked[i] / total : Double(i) / Double(max(isClosed ? m : m - 1, 1))
        }
    }

    /// The point a fraction `f` of the way round (wrapped on a closed ring,
    /// clamped on an open one).
    func point(at f: Double) -> Vector2 {
        let m = points.count
        guard m >= 2, total > 0, f.isFinite else { return points[0] }
        let t = isClosed ? f - f.rounded(.down) : min(max(f, 0), 1)
        let target = t * total
        let segments = isClosed ? m : m - 1
        var lo = 0, hi = segments - 1
        while lo < hi {
            let mid = (lo + hi + 1) / 2
            if walked[mid] <= target { lo = mid } else { hi = mid - 1 }
        }
        let a = points[lo], b = points[(lo + 1) % m]
        let span = walked[lo + 1] - walked[lo]
        let w = span > 0 ? min(max((target - walked[lo]) / span, 0), 1) : 0
        return a + (b - a) * w
    }
}

/// The columns a set of matched rings share: the union of every ring's
/// points by their fraction of its length (each closed ring read from the
/// seam that keeps it nearest the ring before), every ring read at every
/// column, and which columns turn sharply on some ring.
private struct LoftColumns {
    /// `points[ring][column]`.
    let points: [[Vector2]]
    /// Whether the outline turns more than 30° at that column on any ring.
    let sharp: [Bool]

    /// The seam of each closed ring in turn is tried at this many even steps
    /// round it, against the ring before read from its own seam.
    static let seamSteps = 256

    /// `nil` when the rings ask for more than `most` points between them.
    init?(_ rings: [LoftRing], atMost most: Int) {
        let closed = rings[0].isClosed
        var seams = [Double](repeating: 0, count: rings.count)
        if closed {
            for k in 1..<rings.count {
                seams[k] = LoftColumns.seam(of: rings[k], nearest: rings[k - 1], from: seams[k - 1])
            }
        }
        // Every ring's points as fractions past its seam, merged into
        // columns: a point joins a column within the tolerance that no point
        // of its own ring already holds, and otherwise opens a new one.
        struct Entry { let fraction: Double; let ring: Int; let point: Int }
        var entries: [Entry] = []
        for (k, ring) in rings.enumerated() {
            for (i, f) in ring.fractions.enumerated() {
                var a = f - seams[k]
                if closed {
                    a -= a.rounded(.down)
                    if a > 1 - SweepBuilder.sameFraction { a = 0 }
                }
                entries.append(Entry(fraction: a, ring: k, point: i))
            }
        }
        entries.sort { $0.fraction != $1.fraction ? $0.fraction < $1.fraction : ($0.ring != $1.ring ? $0.ring < $1.ring : $0.point < $1.point) }
        var fractions: [Double] = []
        var own: [[Int: Int]] = Array(repeating: [:], count: rings.count)   // own[ring][column] = the ring's point there
        for e in entries {
            if let last = fractions.last, abs(e.fraction - last) < SweepBuilder.sameFraction,
               own[e.ring][fractions.count - 1] == nil {
                own[e.ring][fractions.count - 1] = e.point
            } else {
                own[e.ring][fractions.count] = e.point
                fractions.append(e.fraction)
            }
        }
        guard fractions.count * rings.count <= most else { return nil }
        var points: [[Vector2]] = []
        for (k, ring) in rings.enumerated() {
            points.append(fractions.indices.map { c in
                if let mine = own[k][c] { return ring.points[mine] }
                return ring.point(at: fractions[c] + seams[k])
            })
        }
        self.points = points
        var sharp = [Bool](repeating: false, count: fractions.count)
        for ring in points {
            for c in SweepProfile.sharpCorners(of: ring, closed: closed) { sharp[c] = true }
        }
        self.sharp = sharp
    }

    /// The fraction of `ring`'s walk at which to start it so that, read from
    /// there, it sits nearest `previous` read from `previousSeam`: the best of
    /// `seamSteps` even starts round the ring by summed squared distance (ties
    /// keep the earliest), and then the exact start beside it, so a section
    /// that turns a little turns its seam by as much and not by a step.
    static func seam(of ring: LoftRing, nearest previous: LoftRing, from previousSeam: Double) -> Double {
        let n = seamSteps
        let a = (0..<n).map { previous.point(at: previousSeam + Double($0) / Double(n)) }
        let b = (0..<n).map { ring.point(at: Double($0) / Double(n)) }
        var best = 0
        var bestSum = Double.infinity
        for offset in 0..<n {
            var sum = 0.0
            for j in 0..<n {
                sum += (a[j] - b[(j + offset) % n]).lengthSquared
                if sum >= bestSum { break }
            }
            if sum < bestSum { bestSum = sum; best = offset }
        }
        let start = Double(best) / Double(n)
        // The two outlines already lie on each other from there.
        if bestSum <= 1e-24 * a.reduce(0, { $0 + $1.lengthSquared }) { return start }

        // The distance is least where the two outlines agree most, and how much
        // more they agree as the start moves on is a sum over `ring`'s straight
        // edges: each edge's direction against the stretch of `previous` that
        // lies beside it, taken from that outline's running integral.
        let fractions = ring.fractions + [1]
        let m = ring.points.count
        let slopes = (0..<m).map { i -> Vector2 in
            let span = fractions[i + 1] - fractions[i]
            return span > 0 ? (ring.points[(i + 1) % m] - ring.points[i]) * (1 / span) : .zero
        }
        let integral = RunningIntegral(previous)
        func gain(_ s: Double) -> Double {
            var sum = 0.0
            var from = integral.value(to: previousSeam - s)
            for i in 0..<m {
                let to = integral.value(to: previousSeam - s + fractions[i + 1])
                sum += slopes[i].dot(to - from)
                from = to
            }
            return sum
        }
        var low = start - 1 / Double(n), high = start + 1 / Double(n)
        guard gain(low) > 0, gain(high) < 0 else { return start }
        while high - low > 1e-13 {
            let middle = (low + high) / 2
            if gain(middle) > 0 { low = middle } else { high = middle }
        }
        let exact = (low + high) / 2
        return exact - exact.rounded(.down)
    }

    /// The integral of a closed outline's points over its walk, from its start
    /// to any fraction, laps included.
    private struct RunningIntegral {
        let ring: LoftRing
        let fractions: [Double]
        let sums: [Vector2]

        init(_ ring: LoftRing) {
            self.ring = ring
            fractions = ring.fractions + [1]
            let m = ring.points.count
            var sums = [Vector2.zero]
            for i in 0..<m {
                let middle = (ring.points[i] + ring.points[(i + 1) % m]) * 0.5
                sums.append(sums[i] + middle * (fractions[i + 1] - fractions[i]))
            }
            self.sums = sums
        }

        func value(to f: Double) -> Vector2 {
            let laps = f.rounded(.down), t = f - laps, m = ring.points.count
            var low = 0, high = m - 1
            while low < high {
                let middle = (low + high + 1) / 2
                if fractions[middle] <= t { low = middle } else { high = middle - 1 }
            }
            let a = ring.points[low], b = ring.points[(low + 1) % m]
            let span = fractions[low + 1] - fractions[low], into = t - fractions[low]
            let here = span > 0 ? a + (b - a) * (into / span) : a
            return sums[m] * laps + sums[low] + (a + here) * (0.5 * into)
        }
    }
}

/// How a fraction along the path blends the sections: straight from one to
/// the next, or as a smooth curve through them.
private struct LoftBlend {
    let stations: [Double]
    let closedPath: Bool
    let smoothed: Bool

    /// The outline at `fraction`, blended column by column from
    /// `sections[section][column]`. A fraction at a station (within
    /// `sameFraction`) is that section exactly; before the first or past the
    /// last on an open path, the end section holds.
    func points(_ sections: [[Vector2]], at fraction: Double) -> [Vector2] {
        let n = sections.count
        guard n >= 2 else { return sections[0] }
        let near = SweepBuilder.sameFraction
        guard let (k, width) = stretch(at: fraction) else { return sections[fraction < stations[0] ? 0 : n - 1] }
        let next = (k + 1) % n
        var walked = fraction - stations[k]
        if walked < 0 { walked += 1 }
        if walked < near { return sections[k] }
        if width - walked < near { return sections[next] }
        let t = walked / width
        let from = sections[k], to = sections[next]
        if !curves { return from.indices.map { from[$0] + (to[$0] - from[$0]) * t } }
        // A cubic through the sections, written from the start section and
        // differences so equal sections blend to themselves exactly.
        let t2 = t * t, t3 = t2 * t
        let h01 = -2 * t3 + 3 * t2
        let h10 = t3 - 2 * t2 + t
        let h11 = t3 - t2
        return from.indices.map { c in
            from[c] + (to[c] - from[c]) * h01
                + slope(sections, k, c) * (h10 * width) + slope(sections, next, c) * (h11 * width)
        }
    }

    /// Whether the sections are joined by curves at all: two on an open path
    /// have nothing to curve toward.
    private var curves: Bool { smoothed && (stations.count > 2 || (stations.count == 2 && closedPath)) }

    /// The stretch between two stations that `fraction` falls in, by the one it
    /// starts from, and how much of the path it takes; `nil` before the first
    /// or past the last on an open path.
    func stretch(at fraction: Double) -> (from: Int, width: Double)? {
        let n = stations.count
        guard fraction >= stations[0], fraction < stations[n - 1] else {
            return closedPath ? (n - 1, gap(after: n - 1)) : nil
        }
        // The last station at or before the fraction.
        var k = 0, past = n - 1
        while past - k > 1 {
            let middle = (k + past) / 2
            if stations[middle] <= fraction { k = middle } else { past = middle }
        }
        return (k, gap(after: k))
    }

    /// How much of the path lies between a station and the next, round the join
    /// after the last.
    private func gap(after k: Int) -> Double {
        k + 1 < stations.count ? stations[k + 1] - stations[k] : 1 - stations[k] + stations[0]
    }

    /// How fast a column moves along the path as it passes section `j`: from
    /// the section before to the one after, over the path between them, so the
    /// surface leaves a section the way it arrived however unevenly the
    /// sections are spaced. An open end takes the run to its one neighbor.
    private func slope(_ sections: [[Vector2]], _ j: Int, _ c: Int) -> Vector2 {
        let n = sections.count
        if !closedPath, j == 0 { return (sections[1][c] - sections[0][c]) * (1 / gap(after: 0)) }
        if !closedPath, j == n - 1 { return (sections[n - 1][c] - sections[n - 2][c]) * (1 / gap(after: n - 2)) }
        let before = (j - 1 + n) % n
        return (sections[(j + 1) % n][c] - sections[before][c]) * (1 / (gap(after: before) + gap(after: j)))
    }

    /// Whether any column curves on its way from section `k` to the next: its
    /// speed at either end is not the straight run's.
    func bends(_ sections: [[Vector2]], after k: Int, size: Double) -> Bool {
        let n = sections.count
        guard curves, closedPath || k + 1 < n else { return false }
        let next = (k + 1) % n, width = gap(after: k)
        return sections[k].indices.contains { c in
            let run = sections[next][c] - sections[k][c]
            return max((slope(sections, k, c) * width - run).length, (slope(sections, next, c) * width - run).length) > 1e-9 * size
        }
    }
}

/// A shape's contours prepared for sweeping: walls facing out of the solid,
/// corners split where they are sharp, and every column's place along the
/// outline's walk.
private enum SweepProfile {

    /// One column of the sweep's grid: a point of the outline, the direction
    /// the outline runs there (for the surface normal), and the fraction of
    /// the outline's length walked to it (the wall's `u` is one minus that).
    struct Column {
        let point: Vector2
        let direction: Vector2
        let walked: Double
        /// Which of the outline's points it is.
        let place: Int
    }

    struct Prepared {
        var columns: [Column]
        /// Each segment of the outline as the two columns it joins.
        var edges: [(from: Int, to: Int)]
        /// The outline's points, each once.
        let outline: [Vector2]
    }

    /// The closed outlines of each section, each running with the fill on its
    /// left so its wall faces out of the solid (see `Shape.walls`). Where the
    /// sections would then differ in how many they have, because one of them
    /// crosses itself or counts an outline twice over, they are matched as they
    /// were drawn and only turned.
    static func closedOutlines(of sections: [Shape]) -> [[[Vector2]]] {
        let walls = sections.map { $0.walls().outlines }
        if walls.allSatisfy({ $0.count == walls[0].count }) { return walls }
        return sections.map { shape in
            let rings = shape.contours.compactMap { $0.isClosed ? Shape.cleanRing($0.points) : nil }
            return Shape.facing(rings, winding: shape.winding, keepingAll: true)
        }
    }

    /// A shape's open contours as plain point runs, repeats dropped and one too
    /// short to sweep left out.
    static func openOutlines(of shape: Shape) -> [[Vector2]] {
        shape.contours.compactMap { contour in
            guard !contour.isClosed else { return nil }
            var points: [Vector2] = []
            for p in contour.points where p.x.isFinite && p.y.isFinite && p != points.last { points.append(p) }
            return points.count >= 2 ? points : nil
        }
    }

    /// The indices where `points` turns more than 30°: round a closed
    /// outline, or inside an open one (its ends never split).
    static func sharpCorners(of points: [Vector2], closed: Bool) -> [Int] {
        let m = points.count
        func edge(_ i: Int) -> Vector2 { (points[(i + 1) % m] - points[i]).normalized }
        var sharp: [Int] = []
        let range = closed ? 0..<m : (m > 2 ? 1..<(m - 1) : 0..<0)
        for i in range where Shape.turnsSharply(edge((i - 1 + m) % m), edge(i)) {
            sharp.append(i)
        }
        return sharp
    }

    /// A closed outline's columns, `sharp[i]` saying which points keep a hard
    /// edge (two columns, one for each side).
    static func closedColumns(_ points: [Vector2], sharp: [Bool]) -> Prepared {
        let m = points.count
        var walked = [0.0]
        for i in 1...m { walked.append(walked[i - 1] + (points[i % m] - points[i - 1]).length) }
        let total = walked[m]
        func fraction(_ i: Int) -> Double { total > 0 ? walked[i] / total : Double(i) / Double(m) }
        func edge(_ i: Int) -> Vector2 { (points[(i + 1) % m] - points[i]).normalized }
        func smooth(_ i: Int) -> Vector2 {
            let d = points[(i + 1) % m] - points[(i - 1 + m) % m]
            return d.lengthSquared > 0 ? d.normalized : edge(i)
        }
        var columns: [Column] = []
        var edges: [(from: Int, to: Int)] = []
        // The seam at point 0 opens the walk (its outgoing side) and closes it
        // again a whole walk later (its incoming side), one column each.
        columns.append(Column(point: points[0], direction: sharp[0] ? edge(0) : smooth(0), walked: 0, place: 0))
        for i in 1..<m {
            let incoming = columns.count - 1
            if sharp[i] {
                columns.append(Column(point: points[i], direction: edge(i - 1), walked: fraction(i), place: i))
                edges.append((incoming, columns.count - 1))
                columns.append(Column(point: points[i], direction: edge(i), walked: fraction(i), place: i))
            } else {
                columns.append(Column(point: points[i], direction: smooth(i), walked: fraction(i), place: i))
                edges.append((incoming, columns.count - 1))
            }
        }
        let last = columns.count - 1
        columns.append(Column(point: points[0], direction: sharp[0] ? edge(m - 1) : smooth(0), walked: 1, place: 0))
        edges.append((last, columns.count - 1))
        return Prepared(columns: columns, edges: edges, outline: points)
    }

    /// An open outline's columns, `sharp[i]` as for a closed one (the two
    /// ends are never sharp).
    static func openColumns(_ points: [Vector2], sharp: [Bool]) -> Prepared {
        let m = points.count
        var walked = [0.0]
        for i in 1..<m { walked.append(walked[i - 1] + (points[i] - points[i - 1]).length) }
        let total = walked[m - 1]
        func fraction(_ i: Int) -> Double { total > 0 ? walked[i] / total : Double(i) / Double(m - 1) }
        func edge(_ i: Int) -> Vector2 { (points[i + 1] - points[i]).normalized }
        var columns: [Column] = []
        var edges: [(from: Int, to: Int)] = []
        for i in 0..<m {
            if i == 0 {
                columns.append(Column(point: points[0], direction: edge(0), walked: 0, place: 0))
                continue
            }
            let incoming = columns.count - 1
            if i == m - 1 {
                columns.append(Column(point: points[i], direction: edge(i - 1), walked: 1, place: i))
                edges.append((incoming, columns.count - 1))
            } else if sharp[i] {
                columns.append(Column(point: points[i], direction: edge(i - 1), walked: fraction(i), place: i))
                edges.append((incoming, columns.count - 1))
                columns.append(Column(point: points[i], direction: edge(i), walked: fraction(i), place: i))
            } else {
                let d = points[i + 1] - points[i - 1]
                columns.append(Column(point: points[i], direction: d.normalized, walked: fraction(i), place: i))
                edges.append((incoming, columns.count - 1))
            }
        }
        return Prepared(columns: columns, edges: edges, outline: points)
    }

    /// The triangles that fill the closed outlines `rings` (one cap), every
    /// corner one of the rings' own points. The outlines are triangulated
    /// with each straight run of points reduced to its two ends, since the
    /// triangulator fills a run of points on one line with slivers of no
    /// area; a triangle's edge along such a run is then split back at the
    /// run's points and fanned from the corner opposite (or, when more than
    /// one edge is split, from the triangle's center), so the cap meets the
    /// walls point for point.
    static func capTriangles(of rings: [[Vector2]], winding: FillWinding) -> [Vector2] {
        struct Key: Hashable { let x: Float; let y: Float }
        var corners: [[Int]] = []
        var lookup: [Key: (ring: Int, slot: Int)] = [:]
        var contours: [Contour] = []
        for (r, ring) in rings.enumerated() {
            let m = ring.count
            var kept: [Int] = []
            for i in 0..<m where !onSegment(ring[i], from: ring[(i - 1 + m) % m], to: ring[(i + 1) % m]) {
                kept.append(i)
            }
            corners.append(kept)
            guard kept.count >= 3 else { continue }
            for (slot, i) in kept.enumerated() {
                lookup[Key(x: Float(ring[i].x), y: Float(ring[i].y))] = (r, slot)
            }
            contours.append(Contour(kept.map { ring[$0] }, closed: true))
        }
        guard !contours.isEmpty else { return [] }
        let fill = Shape(contours: contours, winding: winding).triangulatedFill()

        /// The ring's points strictly between two of its indices, forward.
        func dropped(_ ring: [Vector2], from i: Int, to j: Int) -> [Vector2] {
            var out: [Vector2] = []
            var k = (i + 1) % ring.count
            while k != j { out.append(ring[k]); k = (k + 1) % ring.count }
            return out
        }

        var out: [Vector2] = []
        var k = 0
        while k + 2 < fill.count {
            let ids = (0..<3).map { lookup[Key(x: Float(fill[k + $0].x), y: Float(fill[k + $0].y))] }
            let exact = (0..<3).map { e in ids[e].map { rings[$0.ring][corners[$0.ring][$0.slot]] } ?? fill[k + e] }
            k += 3
            var polygon: [Vector2] = []
            var split: [Int] = []
            for e in 0..<3 {
                polygon.append(exact[e])
                guard let u = ids[e], let v = ids[(e + 1) % 3], u.ring == v.ring else { continue }
                let kept = corners[u.ring], ring = rings[u.ring], n = kept.count
                var between: [Vector2] = []
                if v.slot == (u.slot + 1) % n {
                    between = dropped(ring, from: kept[u.slot], to: kept[v.slot])
                } else if u.slot == (v.slot + 1) % n {
                    between = dropped(ring, from: kept[v.slot], to: kept[u.slot]).reversed()
                }
                if !between.isEmpty { split.append(e); polygon += between }
            }
            if split.isEmpty {
                out += exact
            } else if split.count == 1 {
                // Fan from the corner opposite the split edge: the polygon
                // turned to start there, its two edges at that corner skipped.
                let apex = (split[0] + 2) % 3
                let start = polygon.firstIndex { $0 == exact[apex] } ?? 0
                let turned = Array(polygon[start...]) + Array(polygon[..<start])
                for i in 1..<(turned.count - 1) { out += [turned[0], turned[i], turned[i + 1]] }
            } else {
                let center = (exact[0] + exact[1] + exact[2]) * (1.0 / 3)
                for i in polygon.indices { out += [center, polygon[i], polygon[(i + 1) % polygon.count]] }
            }
        }
        return out
    }

    /// Whether `p` lies on the segment from `a` to `b` (within a trillionth
    /// of its length).
    static func onSegment(_ p: Vector2, from a: Vector2, to b: Vector2) -> Bool {
        let ab = b - a, ap = p - a
        let len2 = ab.lengthSquared
        guard len2 > 0 else { return ap.lengthSquared == 0 }
        let t = ap.dot(ab) / len2
        guard t >= 0 && t <= 1 else { return false }
        return (ap - ab * t).lengthSquared <= 1e-24 * len2
    }

    /// The box a cap's uvs map: the bounds of `points`, read as `0...1` with
    /// the shape's `+y` as the picture's top.
    struct CapMap {
        let low: Vector2
        let size: Vector2

        init(_ points: [Vector2]) {
            var lo = points[0], hi = points[0]
            for p in points {
                lo = Vector2(min(lo.x, p.x), min(lo.y, p.y))
                hi = Vector2(max(hi.x, p.x), max(hi.y, p.y))
            }
            low = lo
            size = hi - lo
        }

        /// The uv of the shape's point `p`. `leftToRight` says whether the
        /// shape's x runs to the viewer's right on this cap, seen from
        /// outside, or to the left.
        func map(_ p: Vector2, leftToRight: Bool) -> Vector2 {
            let across = size.x > 0 ? (p.x - low.x) / size.x : 0
            let up = size.y > 0 ? (p.y - low.y) / size.y : 0
            return Vector2(leftToRight ? across : 1 - across, 1 - up)
        }
    }
}

// MARK: - A strip between two lines

public extension Mesh {

    /// A ribbon between two lines in space: rung `i` joins `first[i]` to
    /// `second[i]`, and each rung is joined to the next with two triangles.
    /// It is a loft between two rails, the surface a moving segment sweeps,
    /// the band a pair of hands traces through the air.
    ///
    /// `colors`, one per rung, paints both ends of each rung (the mesh's
    /// vertex colors, which multiply the `fill`); any other count is ignored.
    /// The normals come from the strip itself: at each end of a rung, the
    /// direction its line runs crossed with the rung, so a ribbon that twists
    /// shades with its twist. The front is the side from which `first` runs
    /// left to right beneath `second`.
    ///
    /// The uvs run `u` from 0 at the first rung to 1 at the last, by rung
    /// rather than by distance, so rungs spaced evenly (a `Pace` hands out
    /// even spacing) lay a texture evenly, and `v` from 0 on `second` to 1 on
    /// `first`. So a picture's top edge lies on `second`, and from the front
    /// it reads as the image does: hand the lower rail first.
    ///
    /// `closed` joins the last rung back to the first (the closing rung is
    /// the first one again, so `u` can reach 1). When the two lines have
    /// different counts, the one with more points sets the rungs, and each
    /// rung meets the other line at the same fraction of its walked length;
    /// a line of one point makes a fan.
    ///
    /// ```swift
    /// let pace = Pace(byAreaBetween: lower, and: upper, period: .tau)
    /// let ts = (0..<240).map { pace.parameter(at: Double($0) / 240) }
    /// drawMesh(.strip(between: ts.map(lower), and: ts.map(upper),
    ///                 colors: ts.map { Color(hue: $0 / .tau, saturation: 0.7, brightness: 1) },
    ///                 closed: true))
    /// ```
    static func strip(between first: [Vector3], and second: [Vector3],
                      colors: [Color] = [], closed: Bool = false) -> Mesh {
        guard !first.isEmpty, !second.isEmpty else { return Mesh(positions: [], indices: []) }
        var a = first, b = second
        if a.count < b.count {
            a = StripRails.resampled(a, atFractionsOf: b, closed: closed)
        } else if b.count < a.count {
            b = StripRails.resampled(b, atFractionsOf: a, closed: closed)
        }
        let n = a.count
        guard n >= 2 else { return Mesh(positions: [], indices: []) }
        let rows = closed ? n + 1 : n
        let rungColors = colors.count == n

        var positions: [Vector3] = []
        var normals: [Vector3] = []
        var uvs: [Vector2] = []
        var vertexColors: [Color] = []
        positions.reserveCapacity(rows * 2)
        normals.reserveCapacity(rows * 2)
        uvs.reserveCapacity(rows * 2)
        func along(_ line: [Vector3], _ i: Int) -> Vector3 {
            if closed { return line[(i + 1) % n] - line[(i - 1 + n) % n] }
            return line[min(i + 1, n - 1)] - line[max(i - 1, 0)]
        }
        for row in 0..<rows {
            let i = row % n
            let rung = b[i] - a[i]
            let u = Double(row) / Double(rows - 1)
            positions.append(a[i]); positions.append(b[i])
            normals.append(along(a, i).cross(rung)); normals.append(along(b, i).cross(rung))
            // The front faces along × rung, so the picture's top is the far
            // end of the rung: `v` counts from `second`.
            uvs.append(Vector2(u, 1)); uvs.append(Vector2(u, 0))
            if rungColors { vertexColors.append(colors[i]); vertexColors.append(colors[i]) }
        }
        var indices: [UInt32] = []
        indices.reserveCapacity((rows - 1) * 6)
        for row in 0..<(rows - 1) {
            let a0 = UInt32(row * 2), b0 = a0 + 1, a1 = a0 + 2, b1 = a0 + 3
            indices += [a0, a1, b1, a0, b1, b0]
        }
        // A rung of no width, or a line standing still, has no direction to
        // cross: take the triangles' own facing there instead.
        if normals.contains(where: { !($0.lengthSquared > 1e-24) || !$0.lengthSquared.isFinite }) {
            var faces = [Vector3](repeating: .zero, count: positions.count)
            var k = 0
            while k + 2 < indices.count {
                let i0 = Int(indices[k]), i1 = Int(indices[k + 1]), i2 = Int(indices[k + 2])
                let f = (positions[i1] - positions[i0]).cross(positions[i2] - positions[i0])
                faces[i0] += f; faces[i1] += f; faces[i2] += f
                k += 3
            }
            for v in normals.indices where !(normals[v].lengthSquared > 1e-24) || !normals[v].lengthSquared.isFinite {
                normals[v] = faces[v]
            }
        }
        normals = normals.map { $0.lengthSquared > 0 && $0.lengthSquared.isFinite ? $0.normalized : .unitZ }
        var mesh = Mesh(positions: positions, normals: normals, indices: indices, uvs: uvs, colors: vertexColors)
        mesh.isClosed = false
        return mesh
    }
}

private enum StripRails {
    /// `line` read at the walked-length fractions of `guide`'s points.
    static func resampled(_ line: [Vector3], atFractionsOf guide: [Vector3], closed: Bool) -> [Vector3] {
        guard line.count >= 2 else { return [Vector3](repeating: line[0], count: guide.count) }
        let rail = Curve3D(line, closed: closed)
        var walked = [0.0]
        for i in 1..<guide.count { walked.append(walked[i - 1] + (guide[i] - guide[i - 1]).length) }
        var total = walked[guide.count - 1]
        if closed { total += (guide[0] - guide[guide.count - 1]).length }
        return walked.enumerated().map { i, w in
            rail.point(at: total > 0 ? w / total : Double(i) / Double(guide.count - 1))
        }
    }
}
