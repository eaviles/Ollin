import Foundation
import simd
import COllinShaders

// A merged field on the CPU, for a vector export.
//
// On the canvas a merged field (the shapes of a combine block folded under a
// union, a subtraction, a smooth blend, tiled or mirrored) is one quad whose
// fragment evaluates every leaf at the pixel and combines the distances
// (ShaderCombinator.metal). A vector file has no fragment, so the export
// traces the field's outline instead, and to trace it has to evaluate it: this
// file runs the same node program, the one `SDF.flatten` writes for the shader,
// in Swift.
//
// A leaf here is an outline, never a shader's slots: inside a combine block
// every shape arrives as the outline it would be written with, and a leaf of a
// field built by hand is turned into the same outline its `draw…` call
// records. Its distance is the distance to that outline, signed by its fill
// rule, which is the shape's own distance wherever the shader's is exact.

/// A closed outline (one loop or several, under a fill rule) prepared for
/// distance queries: its edges in flat arrays, which is what keeps a query
/// cheap in a debug build.
struct VectorOutline {
    private var ax: [Double] = [], ay: [Double] = [], bx: [Double] = [], by: [Double] = []
    private let isEvenOdd: Bool
    /// The box around the outline.
    private var loX = Double.infinity, loY = Double.infinity, hiX = -Double.infinity, hiY = -Double.infinity

    init(loops: [[Vector2]], winding: FillWinding) {
        isEvenOdd = winding == .evenOdd
        for loop in loops where loop.count >= 3 {
            for i in loop.indices {
                let a = loop[i], b = loop[(i + 1) % loop.count]
                ax.append(a.x); ay.append(a.y); bx.append(b.x); by.append(b.y)
                loX = min(loX, a.x); loY = min(loY, a.y); hiX = max(hiX, a.x); hiY = max(hiY, a.y)
            }
        }
    }

    var isEmpty: Bool { ax.isEmpty }

    /// The distance from `(px, py)` to the outline, negative inside. A point
    /// farther than `far` from the outline's box is answered with its distance
    /// to the box: no more than the true distance, and all a field needs of a
    /// shape that far away (see `VectorField.far`).
    func distance(_ px: Double, _ py: Double, far: Double = .infinity) -> Double {
        let outX = max(loX - px, 0, px - hiX), outY = max(loY - py, 0, py - hiY)
        let outside = outX * outX + outY * outY
        if outside > far * far { return outside.squareRoot() }
        var best = Double.infinity
        var turns = 0, crossings = 0
        for i in ax.indices {
            let x0 = ax[i], y0 = ay[i], x1 = bx[i], y1 = by[i]
            let ex = x1 - x0, ey = y1 - y0
            let wx = px - x0, wy = py - y0
            let length2 = ex * ex + ey * ey
            let t = length2 > 0 ? min(max((wx * ex + wy * ey) / length2, 0), 1) : 0
            let dx = wx - ex * t, dy = wy - ey * t
            best = min(best, dx * dx + dy * dy)
            // The winding number, by the edges that cross the point's row.
            if y0 <= py {
                if y1 > py, ex * wy - ey * wx > 0 { turns += 1; crossings += 1 }
            } else if y1 <= py, ex * wy - ey * wx < 0 {
                turns -= 1; crossings += 1
            }
        }
        let isInside = isEvenOdd ? crossings % 2 == 1 : turns != 0
        return isInside ? -best.squareRoot() : best.squareRoot()
    }
}

/// A flattened field (`SDF.flatten`) with an outline for each of its leaves,
/// evaluated the way the fragment evaluates it: a value stack for the leaves,
/// the combines, and the modifiers, and a point stack for the transform scopes.
struct VectorField {
    private let nodes: [SDFNode]
    /// The outline of the leaf at each node, or -1 where the node is no leaf.
    private let leaf: [Int]
    private let outlines: [VectorOutline]
    private let scratch = Scratch()
    /// Past this distance from a leaf's box, the leaf's distance is read as
    /// its distance to the box (`VectorOutline.distance`). A leaf that far from
    /// a point cannot move the field's outline near it: a hard boolean keeps
    /// the nearer operand, and a smooth or shaped joint reaches no farther
    /// than its own size, so the distance is twice the sum of those sizes plus
    /// what `margin` adds. A morph blends its operands at any distance, so a
    /// field with one reads every leaf exactly.
    private(set) var far = Double.infinity

    /// Set `far` for a trace whose cells are `cell` across.
    mutating func setFar(cell: Double) {
        var reach = 0.0, smallest = 1.0
        for node in nodes {
            switch node.kind {
            case 1:
                if node.sel == 6 { far = .infinity; return }
                reach += Double(max(abs(node.k), abs(node.extra)))
            case 2: reach += Double(abs(node.k))
            case 4: smallest = min(smallest, Double(node.k))
            default: break
            }
        }
        far = (2 * reach + 8 * cell) / max(smallest, 1e-4)
    }

    private final class Scratch {
        var values = [Double](repeating: 0, count: SDF.maxValueDepth)
        var pointsX = [Double](repeating: 0, count: SDF.maxPointDepth)
        var pointsY = [Double](repeating: 0, count: SDF.maxPointDepth)
    }

    /// `captured` holds the outlines a combine block's shapes arrived as, which
    /// an outline leaf names by index. `segments` gives the number of sides a
    /// circle of a radius is cut into. `nil` when a leaf has no outline to
    /// stand for it.
    init?(nodes: [SDFNode], captured: [VectorOutline], segments: (Double) -> Int) {
        var outlines: [VectorOutline] = []
        var leaf = [Int](repeating: -1, count: nodes.count)
        for (i, node) in nodes.enumerated() where node.kind == 0 {
            let outline: VectorOutline
            if node.sel == SDF.outlineLeaf {
                let index = Int(node.extra)
                guard captured.indices.contains(index) else { return nil }
                outline = captured[index]
            } else {
                guard let (loops, winding) = Self.loops(of: node, segments: segments) else { return nil }
                outline = VectorOutline(loops: loops, winding: winding)
            }
            leaf[i] = outlines.count
            outlines.append(outline)
        }
        self.nodes = nodes
        self.leaf = leaf
        self.outlines = outlines
    }

    /// The outline of a leaf made by one of the field constructors, from the
    /// slots the constructor wrote: the outline its `draw…` call records.
    private static func loops(of node: SDFNode, segments: (Double) -> Int) -> (loops: [[Vector2]], winding: FillWinding)? {
        let size = Vector2(Double(node.geo0.x), Double(node.geo0.y))
        let p0 = Vector2(Double(node.geo0.z), Double(node.geo0.w))
        let p1 = Vector2(Double(node.geo1.x), Double(node.geo1.y))
        let extra = Double(node.extra)
        switch SDFShape(rawValue: node.sel) {
        case .ellipse:
            return ([SDFOutline.ellipse(radiusX: size.x, radiusY: size.y, segments: segments(max(size.x, size.y)))], .nonZero)
        case .box:
            // One radius in `extra`, or a radius per corner in the two slots.
            let hasCorners = p0.x != 0 || p0.y != 0 || p1.x != 0 || p1.y != 0
            let radii = hasCorners ? CornerRadii(topLeft: p0.x, topRight: p0.y, bottomRight: p1.x, bottomLeft: p1.y)
                                   : CornerRadii(extra)
            return ([SDFOutline.roundedRect(corner: Vector2(-size.x, -size.y), width: size.x * 2, height: size.y * 2,
                                            radii: radii)], .nonZero)
        case .star:
            // The fold angles back to a count and an inner radius.
            guard extra > 0, p1.y != 0 else { return nil }
            let points = Int((Double.pi / extra).rounded())
            let inner = size.x * (cos(extra) - sin(extra) * p1.x / p1.y)
            return ([SDFOutline.star(outer: size.x, inner: inner, points: points)], .nonZero)
        case .rhombus:
            return (extra > 0 ? SDFOutline.rhombusRounded(width: size.x * 2, height: size.y * 2, cornerRadius: extra)
                              : [SDFOutline.rhombus(width: size.x * 2, height: size.y * 2)], .evenOdd)
        case .ring:
            let outer = p0.x + p0.y, inner = p0.x - p0.y
            var loops = [SDFOutline.ellipse(radiusX: outer, radiusY: outer, segments: segments(outer))]
            if inner > 0 { loops.append(SDFOutline.ellipse(radiusX: inner, radiusY: inner, segments: segments(inner))) }
            return (loops, .evenOdd)
        case .triangle:
            return ([SDFOutline.triangleIsosceles(base: size.x * 2, height: size.y)], .nonZero)
        default:
            return nil
        }
    }

    /// How many times faster than a true distance the field may change, which
    /// a trace reads to know where the outline cannot be. The hard and smooth
    /// booleans keep a distance's slope; the beveled, stepped, ribbed, and
    /// beaded joints add the two operands' slopes together.
    var steepness: Double {
        let isSteep = nodes.contains { $0.kind == 1 && ((7...17).contains($0.sel)) }
        return isSteep ? 2 : 1
    }

    /// The colors the leaves carry, in program order.
    var leafColors: [Color] {
        nodes.filter { $0.kind == 0 }.map {
            Color(red: Double($0.color.x), green: Double($0.color.y), blue: Double($0.color.z), alpha: Double($0.color.w))
        }
    }

    /// The field's distance at `p`, negative inside the merged region.
    func distance(at p: Vector2) -> Double {
        var px = p.x, py = p.y
        var sp = 0, pp = 0
        for (i, node) in nodes.enumerated() {
            switch node.kind {
            case 0:     // a leaf: push its distance
                if sp < scratch.values.count {
                    scratch.values[sp] = outlines[leaf[i]].distance(px, py, far: far)
                    sp += 1
                }
            case 1:     // a combine: two values become one
                if sp >= 2 {
                    scratch.values[sp - 2] = Self.combine(node.sel, scratch.values[sp - 2], scratch.values[sp - 1],
                                                          Double(node.k), Double(node.extra))
                    sp -= 1
                }
            case 2:     // a modifier: round (d - r) or onion (|d| - t)
                if sp >= 1 {
                    let d = scratch.values[sp - 1]
                    scratch.values[sp - 1] = node.sel == 0 ? d - Double(node.k) : abs(d) - Double(node.k)
                }
            case 3:     // a transform scope opens: keep the point, move it
                if pp < scratch.pointsX.count {
                    scratch.pointsX[pp] = px; scratch.pointsY[pp] = py
                    pp += 1
                }
                (px, py) = Self.moved(px, py, node)
            default:    // the scope closes: the point comes back, a scale rescales the distance
                if pp > 0 {
                    pp -= 1
                    px = scratch.pointsX[pp]; py = scratch.pointsY[pp]
                }
                if node.k != 1, sp >= 1 { scratch.values[sp - 1] *= Double(node.k) }
            }
        }
        return sp >= 1 ? scratch.values[sp - 1] : 1e9
    }

    private static func mix(_ a: Double, _ b: Double, _ t: Double) -> Double { a + (b - a) * t }
    private static func clamp01(_ x: Double) -> Double { min(max(x, 0), 1) }
    /// The floored remainder, in `0 ..< y` for a positive `y`.
    private static func emod(_ x: Double, _ y: Double) -> Double { x - y * floor(x / y) }

    private static func stairs(_ a: Double, _ b: Double, _ r: Double, _ n: Double) -> Double {
        let s = max(r, 1e-5) / max(n, 1)
        let u = b - r
        return min(min(a, b), 0.5 * (u + a + abs(emod(u - a + s, 2 * s) - s)))
    }

    private static func columnsUnion(_ a: Double, _ b: Double, _ r: Double, _ n: Double) -> Double {
        guard a < r, b < r else { return min(a, b) }
        let radius = r * 1.41421356 / ((n - 1) * 2 + 1.41421356)
        var x = (a + b) * 0.70710678, y = (b - a) * 0.70710678
        x -= 0.70710678 * r
        x += radius * 1.41421356
        if emod(n, 2) >= 1 { y += radius }
        let size = radius * 2
        y = emod(y + size * 0.5, size) - size * 0.5
        var result = (x * x + y * y).squareRoot() - radius
        result = min(result, x)
        result = min(result, a)
        return min(result, b)
    }

    private static func columnsDifference(_ a0: Double, _ b: Double, _ r: Double, _ n: Double) -> Double {
        let a = -a0
        let m = min(a, b)
        guard a < r, b < r else { return -m }
        let radius = r * 1.41421356 / ((n - 1) * 2 + 1.41421356)
        var x = (a + b) * 0.70710678, y = (b - a) * 0.70710678
        y += radius
        x -= 0.70710678 * r
        x += -radius * 0.70710678
        if emod(n, 2) >= 1 { y += radius }
        let size = radius * 2
        y = emod(y + size * 0.5, size) - size * 0.5
        var result = -(x * x + y * y).squareRoot() + radius
        result = max(result, x)
        result = min(result, a)
        return -min(result, b)
    }

    /// Two distances into one, `a` below `b` in chain order: the arithmetic of
    /// the fragment's combine, op for op.
    private static func combine(_ op: UInt32, _ da: Double, _ db: Double, _ k: Double, _ n: Double) -> Double {
        let kk = max(k, 1e-5)
        switch op {
        case 0: return min(da, db)
        case 1:
            let h = clamp01(0.5 + 0.5 * (db - da) / kk)
            return mix(db, da, h) - kk * h * (1 - h)
        case 2: return max(da, -db)
        case 3:
            let h = clamp01(0.5 - 0.5 * (da + db) / kk)
            return mix(da, -db, h) + kk * h * (1 - h)
        case 4: return max(da, db)
        case 5:
            let h = clamp01(0.5 - 0.5 * (db - da) / kk)
            return mix(db, da, h) + kk * h * (1 - h)
        case 7: return min(min(da, db), (da + db - k) * 0.70710678)
        case 8: return max(max(da, -db), (da + k - db) * 0.70710678)
        case 9: return max(max(da, db), (da + k + db) * 0.70710678)
        case 10: return stairs(da, db, k, n)
        case 11: return -stairs(-da, db, k, n)
        case 12: return -stairs(-da, -db, k, n)
        case 13: return columnsUnion(da, db, k, n)
        case 14: return columnsDifference(da, db, k, n)
        case 15: return columnsDifference(da, -db, k, n)
        case 16: return (da * da + db * db).squareRoot() - k
        case 17: return max(da, (da + k - abs(db)) * 0.70710678)
        case 18: return max(da, min(da + k, n - abs(db)))
        case 19: return min(da, max(da - k, abs(db) - n))
        default: return mix(da, db, k)
        }
    }

    /// The query point moved for a transform scope: the inverse of what the
    /// shape gets, as in the fragment.
    private static func moved(_ px: Double, _ py: Double, _ node: SDFNode) -> (Double, Double) {
        let g0x = Double(node.geo0.x), g0y = Double(node.geo0.y)
        switch node.sel {
        case 0: return (px - g0x, py - g0y)
        case 1: return (px * g0x + py * g0y, -px * g0y + py * g0x)
        case 2:
            let s = max(Double(node.k), 1e-4)
            return (px / s, py / s)
        case 3: return (g0x > 0.5 ? abs(px) : px, g0y > 0.5 ? abs(py) : py)
        case 4:
            var qx = px, qy = py
            let limitX = Double(node.geo1.x), limitY = Double(node.geo1.y)
            if g0x > 0 { qx -= g0x * min(max((qx / g0x).rounded(), -limitX), limitX) }
            if g0y > 0 { qy -= g0y * min(max((qy / g0y).rounded(), -limitY), limitY) }
            return (qx, qy)
        case 5:
            let turn = 6.28318530718 / max(Double(node.geo1.x), 1)
            var a = atan2(py, px) + turn * 0.5
            let r = (px * px + py * py).squareRoot()
            a = a - turn * floor(a / turn) - turn * 0.5
            return (cos(a) * r, sin(a) * r)
        case 6: return (px / max(g0x, 1e-4), py / max(g0y, 1e-4))
        default: return (px - min(max(px, -g0x), g0x), py - min(max(py, -g0y), g0y))
        }
    }
}
