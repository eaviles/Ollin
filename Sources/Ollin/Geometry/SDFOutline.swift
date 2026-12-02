import Foundation

// Vector outlines for the analytic SDF shapes, for the SVG exporter (which has no
// access to the GPU fragment that normally evaluates them). The polygonal shapes
// build their corners directly; the curved ones are traced with marching squares
// over the *same* signed-distance functions the shader uses (ported to Swift in
// this file, mirroring ShaderShapes.metal), so the exported outline matches the render.
//
// All builders return points in the shape's *local* space, centered on the same
// point the draw call anchors at; the `Drawer` offsets them into user space and
// the CTM is written as the SVG element transform. Polygonal builders return one
// point list; traced builders return every boundary loop the zero contour has
// (usually one; the Drawer records multi-loop traces as an even-odd path).

enum SDFOutline {

    // MARK: Polygonal shapes (exact)

    /// A regular n-gon, circumradius `radius`, one vertex pointing up (−y).
    static func ngon(radius: Double, sides: Int) -> [Vector2] {
        (0..<sides).map { k in
            let a = 2 * Double.pi * Double(k) / Double(sides)
            return Vector2(radius * sin(a), -radius * cos(a))
        }
    }

    /// A star, `points` tips at `outer`, valleys at `inner`, one tip pointing up.
    static func star(outer: Double, inner: Double, points: Int) -> [Vector2] {
        (0..<(2 * points)).map { j in
            let r = j % 2 == 0 ? outer : inner
            let a = Double.pi * Double(j) / Double(points)
            return Vector2(r * sin(a), -r * cos(a))
        }
    }

    /// An equilateral triangle, circumradius `radius`, point up; centroid at origin.
    static func triangleEquilateral(radius: Double) -> [Vector2] {
        let halfBase = radius * 0.8660254037844386   // r·√3/2
        return [Vector2(0, -radius),
                Vector2(halfBase, radius / 2),
                Vector2(-halfBase, radius / 2)]
    }

    /// An isosceles triangle, apex at origin, opening +y (down) by `height`.
    static func triangleIsosceles(base: Double, height: Double) -> [Vector2] {
        [Vector2(0, 0), Vector2(base / 2, height), Vector2(-base / 2, height)]
    }

    /// A rhombus with full diagonals `width`×`height` (sharp; corners via marching).
    static func rhombus(width: Double, height: Double) -> [Vector2] {
        [Vector2(width / 2, 0), Vector2(0, height / 2),
         Vector2(-width / 2, 0), Vector2(0, -height / 2)]
    }

    /// A plus-sign cross, `length` tip-to-tip both axes, arms `thickness` wide (sharp).
    static func cross(length: Double, thickness: Double) -> [Vector2] {
        let l = length / 2, w = min(thickness, length) / 2
        return [Vector2(-w, -l), Vector2(w, -l), Vector2(w, -w), Vector2(l, -w),
                Vector2(l, w), Vector2(w, w), Vector2(w, l), Vector2(-w, l),
                Vector2(-w, w), Vector2(-l, w), Vector2(-l, -w), Vector2(-w, -w)]
    }

    /// An isosceles trapezoid, `topWidth`/`bottomWidth` across, `height` tall.
    static func trapezoid(topWidth: Double, bottomWidth: Double, height: Double) -> [Vector2] {
        let he = height / 2
        return [Vector2(-topWidth / 2, -he), Vector2(topWidth / 2, -he),
                Vector2(bottomWidth / 2, he), Vector2(-bottomWidth / 2, he)]
    }

    /// A parallelogram, `width`×`height`, top edge sheared `skew` toward +x.
    static func parallelogram(width: Double, height: Double, skew: Double) -> [Vector2] {
        let wi = width / 2, he = height / 2
        return [Vector2(-wi + skew, -he), Vector2(wi + skew, -he),
                Vector2(wi - skew, he), Vector2(-wi - skew, he)]
    }

    /// A staircase of `steps`, each `stepWidth`×`stepHeight`, ascending to the right.
    static func stairs(stepWidth: Double, stepHeight: Double, steps: Int) -> [Vector2] {
        let n = steps
        let bx = stepWidth * Double(n), by = stepHeight * Double(n)
        var native: [Vector2] = [Vector2(0, 0), Vector2(bx, 0)]
        for i in stride(from: n - 1, through: 0, by: -1) {
            native.append(Vector2(Double(i + 1) * stepWidth, Double(i + 1) * stepHeight))
            native.append(Vector2(Double(i) * stepWidth, Double(i + 1) * stepHeight))
        }
        // Fragment recenter + Y-flip: screen = (ux − bx/2, by/2 − uy).
        return native.map { Vector2($0.x - bx / 2, by / 2 - $0.y) }
    }

    /// A closed circle outline, used for the ring's two contours and point dots.
    static func circle(radius: Double, segments: Int = 64) -> [Vector2] {
        (0..<segments).map { k in
            let a = 2 * Double.pi * Double(k) / Double(segments)
            return Vector2(radius * cos(a), radius * sin(a))
        }
    }

    /// A closed ellipse outline, `segments` points around, starting at +x. The
    /// outline a dashed circle or ellipse strokes, on screen and in a file.
    static func ellipse(radiusX: Double, radiusY: Double, segments: Int = 64) -> [Vector2] {
        let count = max(3, segments)
        return (0..<count).map { k in
            let a = 2 * Double.pi * Double(k) / Double(count)
            return Vector2(radiusX * cos(a), radiusY * sin(a))
        }
    }

    /// A rectangle outline from its corner, with the corners rounded when
    /// `radius` is positive (clamped to half the shorter side). Unlike the rest of
    /// this file it is already in user space, since a rectangle is placed by its
    /// corner. The outline starts at the top edge, and the outline a dashed
    /// rectangle strokes and the fill a hatched one covers both come from here.
    static func roundedRect(corner: Vector2, width w: Double, height h: Double, radius r: Double) -> [Vector2] {
        roundedRect(corner: corner, width: w, height: h, radii: CornerRadii(min(r, min(w, h) / 2)))
    }

    /// The outline of a rectangle with a radius per corner, each rounded corner
    /// an eight-segment arc and a square corner one point, walked clockwise
    /// from the top-right corner (a rectangle with no rounding starts at its
    /// top-left, the order the sharp form always had). `radii` is read as
    /// given; fit it to the rectangle first (`CornerRadii.fitted`).
    static func roundedRect(corner: Vector2, width w: Double, height h: Double, radii: CornerRadii) -> [Vector2] {
        let x0 = corner.x, y0 = corner.y, x1 = corner.x + w, y1 = corner.y + h
        let tl = max(0, radii.topLeft), tr = max(0, radii.topRight)
        let br = max(0, radii.bottomRight), bl = max(0, radii.bottomLeft)
        guard tl > 0 || tr > 0 || br > 0 || bl > 0 else {
            return [Vector2(x0, y0), Vector2(x1, y0), Vector2(x1, y1), Vector2(x0, y1)]
        }
        let seg = 8
        func arc(cx: Double, cy: Double, radius rr: Double, from: Double, to: Double) -> [Vector2] {
            guard rr > 0 else { return [Vector2(cx, cy)] }
            return (0...seg).map { k -> Vector2 in
                let a = from + (to - from) * Double(k) / Double(seg)
                return Vector2(cx + cos(a) * rr, cy + sin(a) * rr)
            }
        }
        var pts: [Vector2] = []
        pts += arc(cx: x1 - tr, cy: y0 + tr, radius: tr, from: -.pi / 2, to: 0)        // top-right
        pts += arc(cx: x1 - br, cy: y1 - br, radius: br, from: 0, to: .pi / 2)         // bottom-right
        pts += arc(cx: x0 + bl, cy: y1 - bl, radius: bl, from: .pi / 2, to: .pi)       // bottom-left
        pts += arc(cx: x0 + tl, cy: y0 + tl, radius: tl, from: .pi, to: 3 * .pi / 2)   // top-left
        return pts
    }

    // MARK: Point markers (exact)

    static func markerSquare(_ h: Double) -> [Vector2] {
        [Vector2(-h, -h), Vector2(h, -h), Vector2(h, h), Vector2(-h, h)]
    }

    static func markerDiamond(_ h: Double) -> [Vector2] {
        [Vector2(h, 0), Vector2(0, h), Vector2(-h, 0), Vector2(0, -h)]
    }

    /// The filled plus marker: arms reach ±h, half-width `t` (= 0.28·h on the point path).
    static func markerCross(_ h: Double, _ t: Double) -> [Vector2] {
        cross(length: 2 * h, thickness: 2 * t)
    }

    /// The X marker: the sharp plus (arm half-length h√2 − t, half-width t) rotated −45°.
    static func markerX(_ h: Double, _ t: Double) -> [Vector2] {
        let plus = cross(length: 2 * (h * 1.4142135623730951 - t), thickness: 2 * t)
        let k = 0.7071067811865476
        return plus.map { Vector2($0.x * k + $0.y * k, -$0.x * k + $0.y * k) }
    }

    // MARK: Curved shapes (marching squares over the ported SDF)

    static func rhombusRounded(width: Double, height: Double, cornerRadius r: Double) -> [[Vector2]] {
        let b = Vector2(width / 2, height / 2)
        let core = Vector2(max(b.x - r, 1e-4), max(b.y - r, 1e-4))
        return trace(halfX: width / 2, halfY: height / 2) { sdRhombus($0, core) - r }
    }

    static func crossRounded(length: Double, thickness: Double, cornerRadius r: Double) -> [[Vector2]] {
        let l = length / 2, w = min(thickness, length) / 2
        return trace(halfX: l, halfY: l) {
            min(sdRoundBox($0, Vector2(l, w), r), sdRoundBox($0, Vector2(w, l), r))
        }
    }

    static func vesica(width: Double, height: Double, cornerRadius rr: Double) -> [[Vector2]] {
        let horizontal = width > height
        let a = (horizontal ? width : height) / 2
        let w = max((horizontal ? height : width) / 2, 1e-4)
        let rCircle = (w + a * a / w) / 2
        let dOff = (a * a - w * w) / (2 * w)
        return trace(halfX: width / 2 + rr, halfY: height / 2 + rr) { p in
            let q = horizontal ? Vector2(p.y, p.x) : p
            return sdVesica(q, rCircle, dOff) - rr
        }
    }

    /// The oriented vesica in its own frame: tips on the local x-axis at
    /// `(±halfLength, 0)`, bulging to `halfWidth` across the y-axis. The Drawer
    /// rotates these into place between the two tip points.
    static func orientedVesica(halfLength a: Double, halfWidth w: Double) -> [[Vector2]] {
        let ww = max(w, 1e-4)
        let rCircle = (ww + a * a / ww) / 2
        let dOff = (a * a - ww * ww) / (2 * ww)
        return trace(halfX: a, halfY: ww) { sdVesica(Vector2($0.y, $0.x), rCircle, dOff) }
    }

    static func moon(outerRadius: Double, innerRadius: Double, offset: Double, cornerRadius rr: Double) -> [[Vector2]] {
        trace(halfX: outerRadius + rr, halfY: outerRadius + rr) {
            sdMoon($0, offset, outerRadius, innerRadius) - rr
        }
    }

    static func cutDisk(radius: Double, cut: Double) -> [[Vector2]] {
        trace(halfX: radius, halfY: radius) { sdCutDisk(Vector2($0.x, -$0.y), radius, cut) }
    }

    static func unevenCapsule(a: Vector2, b: Vector2, ra: Double, rb: Double) -> [[Vector2]] {
        // Local frame centered on (a+b)/2; replicate the fragment's rotation/shift.
        let d = b - a
        let len = d.length
        let dir = d / len
        let c = dir.y, s = dir.x   // param1 = (dir.y, dir.x)
        let bound = len / 2 + max(ra, rb)
        return trace(halfX: bound, halfY: bound) { p in
            var q = Vector2(p.x * c - p.y * s, p.x * s + p.y * c)
            q = Vector2(q.x, q.y + len * 0.5)
            return sdUnevenCapsule(q, ra, rb, len)
        }
    }

    static func horseshoe(radius: Double, thickness: Double, gap: Double) -> [[Vector2]] {
        let an = min(max(gap / 2, 1e-3), Double.pi - 1e-3)
        let c = Vector2(cos(an), sin(an))
        let w = Vector2(thickness / 2, thickness / 2)
        let bound = radius + thickness
        return trace(halfX: bound, halfY: bound) {
            sdHorseshoe(Vector2($0.x, -$0.y), c, radius, w)
        }
    }

    static func parabola(width: Double, height: Double) -> [[Vector2]] {
        let wi = width / 2, he = height
        return trace(halfX: width / 2, halfY: height / 2) { p in
            let u = Vector2(p.x, he * 0.5 - p.y)
            return max(sdParabolaSegment(u, wi, he), -u.y)
        }
    }

    static func egg(bottomRadius ra: Double, topRadius rb: Double) -> [[Vector2]] {
        let apex = 1.7320508075688772 * (ra - rb) + rb
        let yc = (apex - ra) * 0.5
        let halfHeight = (apex + ra) / 2
        return trace(halfX: ra, halfY: halfHeight) { sdEgg(Vector2($0.x, -$0.y + yc), ra, rb) }
    }

    static func heart(size: Double) -> [[Vector2]] {
        let s = size / 1.2036
        return trace(halfX: 0.6018 * s, halfY: 0.54925 * s) { p in
            let u = Vector2(p.x / s, -p.y / s + 0.5538)
            return sdHeart(u) * s
        }
    }

    static func roundedX(length: Double, thickness: Double) -> [[Vector2]] {
        let r = thickness / 2
        let w = max(length - thickness * 0.7071067811865476, 0)
        return trace(halfX: length / 2 + r, halfY: length / 2 + r) { sdRoundedX($0, w, r) }
    }

    static func blobbyCross(radius: Double, blobbiness: Double) -> [[Vector2]] {
        let he = min(max(blobbiness, 0.3), 0.6)
        let tipUnit = min(1 / (he * 1.4142135623730951) - 1, 1)
        let s = radius / tipUnit
        return trace(halfX: radius * 1.08, halfY: radius * 1.08) { sdBlobbyCross($0 / s, he) * s }
    }

    static func tunnel(width: Double, height: Double) -> [[Vector2]] {
        let whx = width / 2, why = height - whx
        let yc = (whx - why) * 0.5
        return trace(halfX: width / 2, halfY: height / 2) {
            sdTunnel(Vector2($0.x, yc - $0.y), Vector2(whx, why))
        }
    }

    static func coolS(size: Double) -> [[Vector2]] {
        let s = size / 2.1
        return trace(halfX: size / 2 + s * 0.1, halfY: size / 2 + s * 0.1) { sdCoolS($0 / s) * s }
    }

    /// The Cool S's interior line work: the zero-distance valleys strictly inside
    /// the region. The raster stroke shows them (the stroke band renders
    /// |distance| ≤ w/2 regardless of sign), but the field only touches zero there
    /// without crossing, so the marching trace can't see them. They're exact
    /// straight segments of the SDF's construction: per half, a diagonal from the
    /// waist point into the center vertical.
    static func coolSInteriorLines(size: Double) -> [[Vector2]] {
        let s = size / 2.1
        return [1.0, -1.0].map { h in
            [Vector2(0.2 * s * h, 0), Vector2(0, 0.2 * s * h), Vector2(0, 0.6 * s * h)]
        }
    }
}

// MARK: - Marching-squares contour tracer

extension SDFOutline {
    /// Trace the zero contour of a field over the box from `lo` to `hi`, in
    /// cells about `cell` across, returning every closed boundary loop. For a
    /// merged field, which may span the canvas while its outline passes
    /// through a small part of it: the field is read at the middle of a large
    /// block of cells first, and inside the block only when the outline can be
    /// there. A distance field changes by no more than the distance moved, so
    /// a block whose middle is farther from zero than its own corner holds no
    /// outline; `steepness` is how many times faster than that the field may
    /// change (1 for a true distance). The box is grown a little so the
    /// contour stays inside it and closes.
    static func trace(lo: Vector2, hi: Vector2, cell: Double, steepness: Double = 1,
                      sdf: (Vector2) -> Double) -> [[Vector2]] {
        guard hi.x > lo.x, hi.y > lo.y, cell > 0, cell.isFinite else { return [] }
        let margin = 2 * cell
        let from = Vector2(lo.x - margin, lo.y - margin), to = Vector2(hi.x + margin, hi.y + margin)
        // A field wider than the limit is read in larger cells rather than refused.
        let resX = min(max(Int(((to.x - from.x) / cell).rounded(.up)), 8), 1024)
        let resY = min(max(Int(((to.y - from.y) / cell).rounded(.up)), 8), 1024)
        let across = (to.x - from.x) / Double(resX)
        return contours(lo: from, hi: to, resX: resX, resY: resY, steepness: max(steepness, 1),
                        keysPerUnit: 1500 / across, sdf: sdf)
    }
}

private extension SDFOutline {
    /// Trace the zero contour of `sdf` over a box around the origin, returning
    /// every closed boundary loop (most shapes have one; a region cut by interior
    /// sign flips has several). The box is grown a little past the footprint so
    /// the contour stays interior (and thus closes cleanly).
    static func trace(halfX: Double, halfY: Double, sdf: (Vector2) -> Double) -> [[Vector2]] {
        let mx = halfX * 1.06 + 1, my = halfY * 1.06 + 1
        let resX = min(max(Int((mx * 2 / 1.5).rounded(.up)), 24), 360)
        let resY = min(max(Int((my * 2 / 1.5).rounded(.up)), 24), 360)
        return contours(lo: Vector2(-mx, -my), hi: Vector2(mx, my), resX: resX, resY: resY,
                        steepness: nil, keysPerUnit: 1000, sdf: sdf)
    }

    /// The marching-squares walk both traces share, over a grid of `resX` by
    /// `resY` cells from `lo` to `hi`. With a `steepness` the walk is sparse:
    /// it reads the field only in the cells its outline can pass through, and
    /// a cell with a corner left unread is passed over.
    static func contours(lo: Vector2, hi: Vector2, resX: Int, resY: Int, steepness: Double?,
                         keysPerUnit: Double, sdf: (Vector2) -> Double) -> [[Vector2]] {
        let mx = (hi.x - lo.x) / 2, my = (hi.y - lo.y) / 2
        let nx = resX + 1, ny = resY + 1
        let isSparse = steepness != nil
        func gx(_ i: Int) -> Double { lo.x + 2 * mx * Double(i) / Double(resX) }
        func gy(_ j: Int) -> Double { lo.y + 2 * my * Double(j) / Double(resY) }
        var vals = [Double](repeating: isSparse ? .nan : 0, count: nx * ny)
        if let steepness {
            // Blocks of cells, halved while the outline can still be inside:
            // a block is kept when the field at its middle is no farther from
            // zero than the field can fall on the way to the block's corner.
            // A block of one cell that is kept has its four corners read. The
            // blocks still to look at are held on a list, largest first.
            var pending: [(i: Int, j: Int, size: Int)] = []
            let top = 64
            for j in stride(from: 0, to: resY, by: top) { for i in stride(from: 0, to: resX, by: top) {
                pending.append((i, j, top))
            } }
            while let block = pending.popLast() {
                let i1 = min(block.i + block.size, resX), j1 = min(block.j + block.size, resY)
                let spanX = gx(i1) - gx(block.i), spanY = gy(j1) - gy(block.j)
                let middle = sdf(Vector2(gx(block.i) + spanX / 2, gy(block.j) + spanY / 2))
                guard abs(middle) <= steepness * 0.5 * (spanX * spanX + spanY * spanY).squareRoot() else { continue }
                if block.size == 1 {
                    for (i, j) in [(block.i, block.j), (i1, block.j), (i1, j1), (block.i, j1)] where vals[j * nx + i].isNaN {
                        vals[j * nx + i] = sdf(Vector2(gx(i), gy(j)))
                    }
                    continue
                }
                let half = block.size / 2
                for (i, j) in [(block.i, block.j), (block.i + half, block.j), (block.i, block.j + half), (block.i + half, block.j + half)]
                where i < resX && j < resY {
                    pending.append((i, j, half))
                }
            }
        } else {
            for j in 0..<ny { for i in 0..<nx { vals[j * nx + i] = sdf(Vector2(gx(i), gy(j))) } }
        }

        func interp(_ ax: Double, _ ay: Double, _ av: Double, _ bx: Double, _ by: Double, _ bv: Double) -> Vector2 {
            let t = av / (av - bv)
            return Vector2(ax + t * (bx - ax), ay + t * (by - ay))
        }
        // A cell that holds a sharp corner (the chord meeting the circle on a cut
        // disk, a horseshoe's square arm ends) would be traced as one straight
        // segment between its two edge crossings, chamfering the corner by up to the
        // cell's diagonal (about 2.4 px on the cut disk), and a plotter draws it
        // rounded. So where the field's normals at the two crossings disagree, the
        // corner is placed where the two tangent lines meet, the way dual contouring
        // snaps a feature, and the segment is bent through it; a smooth curve, a
        // corner that lands outside the cell, or a meeting point off the edge keeps
        // the straight segment.
        let cell = 2 * mx / Double(resX)
        let step = cell * 0.05
        func normal(at p: Vector2) -> Vector2? {
            let g = Vector2(sdf(Vector2(p.x + step, p.y)) - sdf(Vector2(p.x - step, p.y)),
                            sdf(Vector2(p.x, p.y + step)) - sdf(Vector2(p.x, p.y - step)))
            let len = g.length
            return len > 1e-12 ? g / len : nil
        }
        var segments: [(Vector2, Vector2)] = []
        // A sparse walk looks for a corner only in a cell where the field
        // bends: over a cell it crosses flat (a straight edge, a wide arc) its
        // four corner values lie in one plane, and there is no corner to find.
        var isFlat = false
        func add(_ a: Vector2, _ b: Vector2, x0: Double, x1: Double, y0: Double, y1: Double) {
            if isFlat { segments.append((a, b)); return }
            guard let na = normal(at: a), let nb = normal(at: b), dot(na, nb) < 0.94 else {
                segments.append((a, b)); return
            }
            let det = na.x * nb.y - na.y * nb.x
            let ca = dot(na, a), cb = dot(nb, b)
            let slack = 0.5 * cell
            guard abs(det) > 1e-9 else { segments.append((a, b)); return }
            let corner = Vector2((ca * nb.y - cb * na.y) / det, (na.x * cb - nb.x * ca) / det)
            guard corner.x >= x0 - slack, corner.x <= x1 + slack,
                  corner.y >= y0 - slack, corner.y <= y1 + slack,
                  abs(sdf(corner)) < 0.25 * cell else { segments.append((a, b)); return }
            segments.append((a, corner))
            segments.append((corner, b))
        }
        for j in 0..<resY { for i in 0..<resX {
            let x0 = gx(i), x1 = gx(i + 1), y0 = gy(j), y1 = gy(j + 1)
            let v0 = vals[j * nx + i], v1 = vals[j * nx + i + 1]
            let v2 = vals[(j + 1) * nx + i + 1], v3 = vals[(j + 1) * nx + i]
            if isSparse {
                if v0.isNaN || v1.isNaN || v2.isNaN || v3.isNaN { continue }
                isFlat = abs(v0 + v2 - v1 - v3) < 0.02 * cell
            }
            var code = 0
            if v0 < 0 { code |= 1 }; if v1 < 0 { code |= 2 }
            if v2 < 0 { code |= 4 }; if v3 < 0 { code |= 8 }
            if code == 0 || code == 15 { continue }
            func e0() -> Vector2 { interp(x0, y0, v0, x1, y0, v1) }   // bottom
            func e1() -> Vector2 { interp(x1, y0, v1, x1, y1, v2) }   // right
            func e2() -> Vector2 { interp(x0, y1, v3, x1, y1, v2) }   // top
            func e3() -> Vector2 { interp(x0, y0, v0, x0, y1, v3) }   // left
            switch code {
            case 1: add(e3(), e0(), x0: x0, x1: x1, y0: y0, y1: y1)
            case 2: add(e0(), e1(), x0: x0, x1: x1, y0: y0, y1: y1)
            case 3: add(e3(), e1(), x0: x0, x1: x1, y0: y0, y1: y1)
            case 4: add(e1(), e2(), x0: x0, x1: x1, y0: y0, y1: y1)
            case 5: add(e3(), e0(), x0: x0, x1: x1, y0: y0, y1: y1); add(e1(), e2(), x0: x0, x1: x1, y0: y0, y1: y1)
            case 6: add(e0(), e2(), x0: x0, x1: x1, y0: y0, y1: y1)
            case 7: add(e3(), e2(), x0: x0, x1: x1, y0: y0, y1: y1)
            case 8: add(e2(), e3(), x0: x0, x1: x1, y0: y0, y1: y1)
            case 9: add(e2(), e0(), x0: x0, x1: x1, y0: y0, y1: y1)
            case 10: add(e0(), e1(), x0: x0, x1: x1, y0: y0, y1: y1); add(e2(), e3(), x0: x0, x1: x1, y0: y0, y1: y1)
            case 11: add(e2(), e1(), x0: x0, x1: x1, y0: y0, y1: y1)
            case 12: add(e1(), e3(), x0: x0, x1: x1, y0: y0, y1: y1)
            case 13: add(e1(), e0(), x0: x0, x1: x1, y0: y0, y1: y1)
            case 14: add(e0(), e3(), x0: x0, x1: x1, y0: y0, y1: y1)
            default: break
            }
        }}
        return stitch(segments, keysPerUnit: keysPerUnit)
    }

    /// Walk marching-squares segments into ordered closed loops, one walk per
    /// unvisited segment until every segment is consumed. Endpoints on a shared
    /// cell edge are computed identically by both cells, so quantized keys match
    /// exactly.
    static func stitch(_ segments: [(Vector2, Vector2)], keysPerUnit: Double = 1000) -> [[Vector2]] {
        guard !segments.isEmpty else { return [] }
        func key(_ v: Vector2) -> Int64 {
            Int64((v.x * keysPerUnit).rounded()) &* 2_000_003 &+ Int64((v.y * keysPerUnit).rounded())
        }
        var adjacency: [Int64: [Int]] = [:]
        for (i, s) in segments.enumerated() {
            adjacency[key(s.0), default: []].append(i)
            adjacency[key(s.1), default: []].append(i)
        }
        var used = [Bool](repeating: false, count: segments.count)
        var loops: [[Vector2]] = []
        for start in segments.indices where !used[start] {
            used[start] = true
            let startKey = key(segments[start].0)
            var loop = [segments[start].0, segments[start].1]
            var current = segments[start].1
            while true {
                let k = key(current)
                guard let candidates = adjacency[k],
                      let next = candidates.first(where: { !used[$0] }) else { break }
                used[next] = true
                let seg = segments[next]
                let other = key(seg.0) == k ? seg.1 : seg.0
                if key(other) == startKey { break }
                loop.append(other)
                current = other
            }
            if loop.count >= 3 { loops.append(loop) }   // drop degenerate fragments
        }
        return loops
    }
}

// MARK: - Ported signed-distance functions (mirroring ShaderShapes.metal).
// CPU copies used only to trace outlines for SVG export.

private func dot(_ a: Vector2, _ b: Vector2) -> Double { a.x * b.x + a.y * b.y }
private func dot2(_ v: Vector2) -> Double { v.x * v.x + v.y * v.y }
private func ndot(_ a: Vector2, _ b: Vector2) -> Double { a.x * b.x - a.y * b.y }
private func clampd(_ x: Double, _ lo: Double, _ hi: Double) -> Double { min(max(x, lo), hi) }
private func signd(_ x: Double) -> Double { x < 0 ? -1 : (x > 0 ? 1 : 0) }

private func sdRoundBox(_ p: Vector2, _ b: Vector2, _ r: Double) -> Double {
    let q = Vector2(abs(p.x) - b.x + r, abs(p.y) - b.y + r)
    return min(max(q.x, q.y), 0) + Vector2(max(q.x, 0), max(q.y, 0)).length - r
}

private func sdRhombus(_ p: Vector2, _ b: Vector2) -> Double {
    let q = Vector2(abs(p.x), abs(p.y))
    let h = clampd(ndot(Vector2(b.x - 2 * q.x, b.y - 2 * q.y), b) / dot(b, b), -1, 1)
    let d = Vector2(q.x - 0.5 * b.x * (1 - h), q.y - 0.5 * b.y * (1 + h)).length
    return d * signd(q.x * b.y + q.y * b.x - b.x * b.y)
}

private func sdVesica(_ p: Vector2, _ r: Double, _ d: Double) -> Double {
    let q = Vector2(abs(p.x), abs(p.y))
    let b = (r * r - d * d).squareRoot()
    if (q.y - b) * d > q.x * b {
        return Vector2(q.x, q.y - b).length * signd(d)
    }
    return Vector2(q.x + d, q.y).length - r
}

private func sdMoon(_ p: Vector2, _ d: Double, _ ra: Double, _ rb: Double) -> Double {
    let q = Vector2(p.x, abs(p.y))
    let a = (ra * ra - rb * rb + d * d) / (2 * d)
    let b = max(ra * ra - a * a, 0).squareRoot()
    if d * (q.x * b - q.y * a) > d * d * max(b - q.y, 0) {
        return Vector2(q.x - a, q.y - b).length
    }
    return max(q.length - ra, -(Vector2(q.x - d, q.y).length - rb))
}

private func sdCutDisk(_ p: Vector2, _ r: Double, _ h: Double) -> Double {
    let w = (r * r - h * h).squareRoot()
    let px = abs(p.x)
    let s = max((h - r) * px * px + w * w * (h + r - 2 * p.y), h * px - w * p.y)
    if s < 0 { return Vector2(px, p.y).length - r }
    if px < w { return h - p.y }
    return Vector2(px - w, p.y - h).length
}

private func sdUnevenCapsule(_ p: Vector2, _ r1: Double, _ r2: Double, _ h: Double) -> Double {
    let px = abs(p.x)
    let b = (r1 - r2) / h
    let a = (1 - b * b).squareRoot()
    let k = dot(Vector2(px, p.y), Vector2(-b, a))
    if k < 0 { return Vector2(px, p.y).length - r1 }
    if k > a * h { return Vector2(px, p.y - h).length - r2 }
    return dot(Vector2(px, p.y), Vector2(a, b)) - r1
}

private func sdHorseshoe(_ p: Vector2, _ c: Vector2, _ r: Double, _ w: Vector2) -> Double {
    let px = abs(p.x)
    let l = Vector2(px, p.y).length
    // mat2(col0=(-c.x,c.y), col1=(c.y,c.x)) * (px, p.y)
    var q = Vector2(-c.x * px + c.y * p.y, c.y * px + c.x * p.y)
    q = Vector2((q.y > 0 || q.x > 0) ? q.x : l * signd(-c.x),
                (q.x > 0) ? q.y : l)
    q = Vector2(q.x - w.x, abs(q.y - r) - w.y)
    return Vector2(max(q.x, 0), max(q.y, 0)).length + min(0, max(q.x, q.y))
}

private func sdParabolaSegment(_ pos: Vector2, _ wi: Double, _ he: Double) -> Double {
    let px = abs(pos.x)
    let ik = wi * wi / he
    let p = ik * (he - pos.y - 0.5 * ik) / 3
    let q = px * ik * ik / 4
    let h = q * q - p * p * p
    var x: Double
    if h > 0 {
        let r = pow(q + h.squareRoot(), 1.0 / 3.0)
        x = r + p / r
    } else {
        let r = p.squareRoot()
        x = 2 * r * cos(acos(q / (p * r)) / 3)
    }
    x = min(x, wi)
    return Vector2(px - x, pos.y - (he - x * x / ik)).length * signd(ik * (pos.y - he) + px * px)
}

private func sdEgg(_ p: Vector2, _ ra: Double, _ rb: Double) -> Double {
    let k = 1.7320508075688772
    let px = abs(p.x)
    let r = ra - rb
    let base: Double
    if p.y < 0 {
        base = Vector2(px, p.y).length - r
    } else if k * (px + r) < p.y {
        base = Vector2(px, p.y - k * r).length
    } else {
        base = Vector2(px + r, p.y).length - 2 * r
    }
    return base - rb
}

private func sdHeart(_ p: Vector2) -> Double {
    let px = abs(p.x)
    if p.y + px > 1 {
        return dot2(Vector2(px - 0.25, p.y - 0.75)).squareRoot() - 0.35355339
    }
    let m = 0.5 * max(px + p.y, 0)
    return min(dot2(Vector2(px, p.y - 1)), dot2(Vector2(px - m, p.y - m))).squareRoot() * signd(px - p.y)
}

private func sdRoundedX(_ p: Vector2, _ w: Double, _ r: Double) -> Double {
    let px = abs(p.x), py = abs(p.y)
    let m = min(px + py, w) * 0.5
    return Vector2(px - m, py - m).length - r
}

private func sdBlobbyCross(_ pos: Vector2, _ he: Double) -> Double {
    let a = Vector2(abs(pos.x), abs(pos.y))
    let p = Vector2(abs(a.x - a.y), 1 - a.x - a.y) / 2.0.squareRoot()
    let pp = (he - p.y - 0.25 / he) / (6 * he)
    let q = p.x / (he * he * 16)
    let h = q * q - pp * pp * pp
    var x: Double
    if h > 0 {
        let r = h.squareRoot()
        x = pow(q + r, 1.0 / 3.0) - pow(abs(q - r), 1.0 / 3.0) * signd(r - q)
    } else {
        let r = pp.squareRoot()
        x = 2 * r * cos(acos(q / (pp * r)) / 3)
    }
    x = min(x, 2.0.squareRoot() / 2)
    let z = Vector2(x - p.x, he * (1 - 2 * x * x) - p.y)
    let d = z.length * signd(z.y)
    // The diamond through the four tips as a floor past them (the shader's rule).
    let tip = min(1 / (he * 2.0.squareRoot()) - 1, 1)
    return max(d, sdRhombus(a, Vector2(tip, tip)))
}

private func sdTunnel(_ p: Vector2, _ wh: Vector2) -> Double {
    let px = abs(p.x), py = -p.y
    var q = Vector2(px - wh.x, py - wh.y)
    let d1 = dot2(Vector2(max(q.x, 0), q.y))
    q = Vector2((py > 0) ? q.x : Vector2(px, py).length - wh.x, q.y)
    let d2 = dot2(Vector2(q.x, max(q.y, 0)))
    let d = min(d1, d2).squareRoot()
    return (max(q.x, q.y) < 0) ? -d : d
}

private func sdCoolS(_ p: Vector2) -> Double {
    let six = (p.y < 0) ? -p.x : p.x
    let px = abs(p.x)
    let py = abs(p.y) - 0.2
    let rex = px - min((px / 0.4).rounded(), 0.4)
    let aby = abs(py - 0.2) - 0.6
    let c1 = clampd(0.5 * (six - py), 0, 0.2)
    var d = dot2(Vector2(six - c1, -py - c1))
    let c2 = clampd(0.5 * (px - aby), 0, 0.4)
    d = min(d, dot2(Vector2(px - c2, -aby - c2)))
    d = min(d, dot2(Vector2(rex, py - clampd(py, 0, 0.4))))
    let s = 2 * px + aby + abs(aby + 0.4) - 0.4
    return d.squareRoot() * signd(s)
}
