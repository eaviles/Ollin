// Drawer, the tessellation half: the CPU triangle emitters behind the
// non-SDF paths (polygon fans, stroked-path expansion, the fringe builder,
// arc fans) and the affine / 3D model-matrix builders.

import Foundation
import simd
import COllinShaders
import OllinExpander

extension Drawer {
    // MARK: Tessellation helpers

    /// The box a shader paint's uv spans: the painted shape's bounds in its own
    /// drawing space, so uv 0...1 runs across the shape and turns with it under a
    /// transform (the SDF path reads the same box from its instance `size`). An
    /// open stroke (a line, a polyline, a curve) has no interior, so its box is
    /// the stroke's footprint, its points inflated by half the width; a closed
    /// outline's box is the outline's, the box its fill reads too.
    struct PaintBox {
        var origin: Vector2
        var size: Vector2

        static func around(_ points: [Vector2], inflate: Double = 0) -> PaintBox {
            guard let first = points.first else { return PaintBox(origin: .zero, size: Vector2(1, 1)) }
            var lo = first, hi = first
            for p in points.dropFirst() {
                lo = Vector2(min(lo.x, p.x), min(lo.y, p.y))
                hi = Vector2(max(hi.x, p.x), max(hi.y, p.y))
            }
            lo = lo - Vector2(inflate, inflate)
            hi = hi + Vector2(inflate, inflate)
            // A flat axis keeps a finite span, so uv on it reads 0 rather than NaN.
            return PaintBox(origin: lo, size: Vector2(max(hi.x - lo.x, 1e-9), max(hi.y - lo.y, 1e-9)))
        }

        /// `p` in the box's 0...1 frame.
        func uv(_ p: Vector2) -> SIMD2<Float> {
            SIMD2(Float((p.x - origin.x) / size.x), Float((p.y - origin.y) / size.y))
        }
    }

    /// What a fill on this path reads as its edge distance: it has no measured
    /// edge (its vertices all sit on the outline), so a shader sees it far inside.
    static let farInside: Float = -1e6

    /// A paint resolved for CPU-side, per-vertex evaluation on the tessellated
    /// path. A solid paint returns its constant; a gradient samples its baked
    /// LUT row at the vertex position (linear/radial) or path parameter
    /// (along-path), so the tessellated path paints the same colors the SDF
    /// fragment derives analytically; a shader paint carries no color at all but
    /// the shape-local uv, the fraction along a stroke, and the edge distance,
    /// which the shader's own pipeline reads (see `OllinVertex`).
    enum VertexPaint {
        case solid(SIMD4<Float>)
        /// A shader paint over `box` (the shape's bounds; `nil` lets the stroke
        /// path work the box out from the run it expands).
        case shader(Shader, box: PaintBox?)
        case linear(origin: Vector2, dir: Vector2, invLen2: Double, baked: BakedGradient)
        case radial(center: Vector2, invRadius: Double, baked: BakedGradient)
        /// Along-path paint: stroked paths pass their arc-length fraction; fills
        /// (no path parameter) sweep once around `center`, matching the SDF
        /// fragment's conic fallback.
        case along(center: Vector2, baked: BakedGradient)
        /// Conic paint: a sweep once around `center` from `startAngle`, read
        /// by position on fills and strokes alike.
        case conic(center: Vector2, startAngle: Double, baked: BakedGradient)

        /// The center and start angle of a paint that sweeps around a point,
        /// which is where a triangle it colors may need splitting (see
        /// `emitTriangle`); `nil` for the paints that vary smoothly.
        var sweep: (center: Vector2, startAngle: Double)? {
            switch self {
            case .along(let center, _): return (center, -.pi / 2)
            case .conic(let center, let startAngle, _): return (center, startAngle)
            case .solid, .linear, .radial, .shader: return nil
            }
        }

        /// Whether the paint varies along a path and so wants the path subdivided
        /// (a shader's uv is affine in position, so it interpolates exactly as is).
        var isGradient: Bool {
            switch self {
            case .solid, .shader: return false
            default: return true
            }
        }

        /// The shader, for a shader paint.
        var shader: Shader? {
            if case .shader(let s, _) = self { return s }
            return nil
        }

        /// The paint color at a vertex position (a shader paint's uv and edge data).
        func color(at p: Vector2) -> SIMD4<Float> {
            switch self {
            case .solid(let c):
                return c
            case .shader(_, let box):
                let uv = (box ?? PaintBox(origin: p, size: Vector2(1, 1))).uv(p)
                return SIMD4<Float>(uv.x, uv.y, 0, Drawer.farInside)
            case .linear(let origin, let dir, let invLen2, let baked):
                return baked.sample(((p.x - origin.x) * dir.x + (p.y - origin.y) * dir.y) * invLen2)
            case .radial(let center, let invRadius, let baked):
                return baked.sample((p - center).length * invRadius)
            case .along(let center, let baked):
                // Conic sweep: 0 at 12 o'clock, increasing clockwise (y-down),
                // the same wrap the SDF fragment computes.
                let raw = atan2(p.x - center.x, -(p.y - center.y)) / Double.tau
                return baked.sample(raw - raw.rounded(.down))
            case .conic(let center, let startAngle, let baked):
                // The same sweep from the angle the sketch chose, measured
                // from three o'clock like every other angle.
                let raw = (atan2(p.y - center.y, p.x - center.x) - startAngle) / Double.tau
                return baked.sample(raw - raw.rounded(.down))
            }
        }

        /// The color at a point that sits on the seam of a sweeping paint,
        /// read from the side `before` says: the end of the ramp when the
        /// point closes the sweep, its start when the point opens it. Off the
        /// seam this is `color(at:)`.
        func color(at p: Vector2, seamBefore before: Bool?) -> SIMD4<Float> {
            guard let before, sweep != nil else { return color(at: p) }
            if case .along(_, let baked) = self { return baked.sample(before ? 1 : 0) }
            if case .conic(_, _, let baked) = self { return baked.sample(before ? 1 : 0) }
            return color(at: p)
        }

        /// The paint color for a stroked-path vertex: along-path paint reads the
        /// arc-length fraction `t`; the others read the position like a fill. A
        /// shader paint carries `t` as `along`, and the offset it sits from the
        /// path is zero here (the expander fills it in per emitted vertex).
        func color(at p: Vector2, pathT t: Double) -> SIMD4<Float> {
            if case .along(_, let baked) = self { return baked.sample(t) }
            if case .shader(_, let box) = self {
                let uv = (box ?? PaintBox(origin: p, size: Vector2(1, 1))).uv(p)
                return SIMD4<Float>(uv.x, uv.y, Float(t), 0)
            }
            return color(at: p)
        }
    }

    /// Resolve `paint` for per-vertex evaluation. `anchor` is the center an
    /// along-path gradient sweeps around when the geometry has no path parameter
    /// (a fill's conic fallback), and `bounds` the box a shader paint's uv spans;
    /// each is only evaluated for the paint that reads it.
    func vertexPaint(_ paint: Paint, anchor: @autoclosure () -> Vector2,
                     bounds: @autoclosure () -> PaintBox? = nil) -> VertexPaint {
        switch paint {
        case .color(let c):
            return .solid(c.simd4)
        case .shader(let s):
            return .shader(s, box: bounds())
        case .gradient(let g):
            let baked = gradientRow(for: g.ramp).baked
            switch g.geometry {
            case .linear(let start, let end):
                let d = end - start
                let len2 = max(d.x * d.x + d.y * d.y, 1e-12)
                return .linear(origin: start, dir: d, invLen2: 1 / len2, baked: baked)
            case .radial(let center, let radius):
                return .radial(center: center, invRadius: 1 / max(radius, 1e-6), baked: baked)
            case .conic(let center, let startAngle):
                return .conic(center: center, startAngle: startAngle, baked: baked)
            case .alongPath:
                return .along(center: anchor(), baked: baked)
            }
        }
    }

    /// Emit one fill triangle colored by `paint` at its corners. A paint that
    /// sweeps around a point (a conic, or an along-path fill) wraps from the
    /// ramp's end back to its start along one ray out of the center, and a
    /// triangle whose corners fall on both sides of that seam would shade
    /// through the whole ramp backwards across its face. Such a triangle is
    /// cut along the line the seam lies on; a corner on the seam takes the
    /// ramp end its own piece is on, and each piece fans out from the cut.
    /// Every other paint emits the three corners as they are.
    func emitTriangle(_ a: Vector2, _ b: Vector2, _ c: Vector2, paint: VertexPaint) {
        if case .shader(let shader, _) = paint {
            // The run this triangle joins carries the shader (see `ensureBatch`);
            // uv is affine in position, so the corners interpolate it exactly.
            let saved = currentPaintShader
            currentPaintShader = shader
            emit(a.simd2, color: paint.color(at: a))
            emit(b.simd2, color: paint.color(at: b))
            emit(c.simd2, color: paint.color(at: c))
            currentPaintShader = saved
            return
        }
        guard let (center, startAngle) = paint.sweep else {
            emit(a.simd2, color: paint.color(at: a))
            emit(b.simd2, color: paint.color(at: b))
            emit(c.simd2, color: paint.color(at: c))
            return
        }
        let dir = Vector2(cos(startAngle), sin(startAngle))
        // Which side of the seam's line a point is on: positive is the side the
        // sweep opens on (t near 0), negative the side it closes on (t near 1).
        func side(_ p: Vector2) -> Double { let d = p - center; return dir.x * d.y - dir.y * d.x }
        // Only the ray ahead of the center is the seam; behind it the line is
        // where the sweep passes its midpoint, and the color is continuous.
        func onRay(_ p: Vector2) -> Bool { let d = p - center; return dir.x * d.x + dir.y * d.y >= 0 }
        let corners = [a, b, c]
        let sides = corners.map(side)
        let eps = 1e-9
        let hasOpen = sides.contains { $0 > eps }
        let hasClose = sides.contains { $0 < -eps }
        guard hasOpen && hasClose else {
            // One side only, but a corner that sits on the seam ray still takes
            // this side's ramp end rather than whichever end atan2 lands on.
            for (p, s) in zip(corners, sides) {
                let onSeam = abs(s) <= eps && onRay(p)
                emit(p.simd2, color: paint.color(at: p, seamBefore: onSeam ? !hasOpen : nil))
            }
            return
        }
        // Clip the triangle into the two half-planes (a triangle or a quad
        // each), marking the corners that lie on the line.
        var opening: [(point: Vector2, onLine: Bool)] = []
        var closing: [(point: Vector2, onLine: Bool)] = []
        for i in 0..<3 {
            let p = corners[i], s = sides[i]
            let q = corners[(i + 1) % 3], sq = sides[(i + 1) % 3]
            if s >= -eps { opening.append((p, abs(s) <= eps)) }
            if s <= eps { closing.append((p, abs(s) <= eps)) }
            if (s > eps && sq < -eps) || (s < -eps && sq > eps) {
                let x = p + (q - p) * (s / (s - sq))
                opening.append((x, true))
                closing.append((x, true))
            }
        }
        func fan(_ piece: [(point: Vector2, onLine: Bool)], opens: Bool) {
            guard piece.count >= 3 else { return }
            func color(_ v: (point: Vector2, onLine: Bool)) -> SIMD4<Float> {
                let seam = v.onLine && onRay(v.point)
                return paint.color(at: v.point, seamBefore: seam ? !opens : nil)
            }
            let c0 = color(piece[0])
            for k in 1..<(piece.count - 1) {
                emit(piece[0].point.simd2, color: c0)
                emit(piece[k].point.simd2, color: color(piece[k]))
                emit(piece[k + 1].point.simd2, color: color(piece[k + 1]))
            }
        }
        fan(opening, opens: true)
        fan(closing, opens: false)
    }

    /// The center of `points`' bounding box — the conic anchor for an
    /// along-path fill on tessellated geometry.
    /// Twice the signed area of the polygon `points` close: positive when the
    /// points run clockwise on the screen (y down), the order most outlines are
    /// drawn in, which puts the left normal of travel on the inside.
    static func signedArea(_ points: [Vector2]) -> Double {
        var sum = 0.0
        for i in points.indices {
            let a = points[i], b = points[(i + 1) % points.count]
            sum += a.x * b.y - b.x * a.y
        }
        return sum
    }

    static func boundsCenter(_ points: [Vector2]) -> Vector2 {
        guard let first = points.first else { return .zero }
        var lo = first, hi = first
        for p in points.dropFirst() {
            lo = Vector2(min(lo.x, p.x), min(lo.y, p.y))
            hi = Vector2(max(hi.x, p.x), max(hi.y, p.y))
        }
        return (lo + hi) / 2
    }

    /// Append one tessellated vertex, transformed by the current CTM. Every
    /// triangle primitive funnels through here, so the transform applies
    /// uniformly and the vertex joins the current triangle batch. `aa` is left
    /// zero — the triangle pipeline ignores it (only the fringe pipeline reads it).
    func emit(_ position: SIMD2<Float>, color: SIMD4<Float>) {
        ensureBatch(.triangles)
        guard !transformIsIdentity else {
            vertices.append(OllinVertex(position: position, color: color))
            return
        }
        let p = transform * SIMD3<Float>(position.x, position.y, 1)
        vertices.append(OllinVertex(position: SIMD2<Float>(p.x, p.y), color: color))
    }

    /// The current CTM's average linear scale (canvas units → post-transform units),
    /// used to keep the AA fringe ~1px on screen regardless of zoom: a fringe of
    /// `1/ctmScale` local units becomes ~1px after the transform. Exact for
    /// uniform scale + rotation (the common case); approximate under non-uniform
    /// scale/skew (documented limitation).
    private var ctmScale: Double {
        guard !transformIsIdentity else { return 1 }
        let c0 = transform.columns.0, c1 = transform.columns.1
        let sx = (c0.x * c0.x + c0.y * c0.y).squareRoot()
        let sy = (c1.x * c1.x + c1.y * c1.y).squareRoot()
        return max(Double(sx + sy) / 2, 1e-6)
    }

    /// The stroke expander's fringe in local units: one pixel of what is being
    /// drawn into. That is a canvas pixel, or a texel of the layer where the
    /// layer is coarser than the canvas (a half-scale layer's texel is two
    /// canvas pixels), since the ribbon's rim has to reach past the edge by a
    /// pixel and a half of the surface it is rasterized on, and a hairline is
    /// held at that surface's pixel. A layer finer than the canvas keeps the
    /// canvas pixel, so a mark looks the same drawn into it and scaled back.
    private var fringeWidth: Double {
        let target = currentTarget.map { min(1, $0.scale) } ?? 1
        return 1.0 / (ctmScale * max(target, 1e-6))
    }

    /// How far a curve flattened for drawing now may stand from the curve
    /// itself, in local units: a tenth of a pixel of what is being drawn
    /// into, whatever the transform. A curve drawn enlarged is cut finer by
    /// it and one drawn reduced no coarser than its length asks.
    var curveTolerance: Double { CurveSampling.tolerance * fringeWidth }

    /// Append one fringe-stroke vertex (CTM-transformed) into `vertices`, which the
    /// caller has put under a `.fringe` batch (one check a stroke rather than one a
    /// vertex: nothing a batch is keyed on changes while a stroke expands). The AA
    /// coverage is stored in `aa` as the expander's two edge distances (`aa.x`
    /// toward the vertex's own edge, `aa.y` toward the opposite one; the fringe
    /// fragment takes the smaller, holds it to 0...1, and remaps it to perceptual
    /// alpha), while `color` carries the stroke's rgb and its own paint alpha, the
    /// two kept separate so a translucent stroke composites at its true opacity.
    private func emitFringe(_ position: SIMD2<Float>, cov: Float, far: Float,
                            color: SIMD4<Float>) {
        let aa = SIMD2<Float>(cov, far)
        if transformIsIdentity {
            vertices.append(OllinVertex(position: position, aa: aa, color: color))
        } else {
            let p = transform * SIMD3<Float>(position.x, position.y, 1)
            vertices.append(OllinVertex(position: SIMD2<Float>(p.x, p.y), aa: aa, color: color))
        }
    }

    /// Stroke a polyline (or closed loop) as edge-expanded triangles plus a
    /// screen-space ~1px anti-aliasing fringe — the technique behind the smooth
    /// `drawLine`/`drawBezier`/polyline lines (no SDF/fwidth, no supersampling: the
    /// AA is carried in the geometry). Each segment is its own butt-ended quad with
    /// a fringe band on each long edge whose coverage ramps 1→0, GPU-interpolated so
    /// the edge stays smooth at any angle. The fringe straddles the true edge so
    /// perceived width = `strokeWidth`, and is ~1px in screen space (`fw = 1/ctmScale`).
    /// Interior vertices fill the outer gap per `strokeJoin` (`.miter` — bevelling past
    /// the miter limit — / `.bevel` / `.round`); the inner side is covered by the
    /// segments' overlap. Open ends take the `strokeCap` style.
    ///
    /// The whole stroke path runs through here — solid, translucent, and gradient. The
    /// paint is sampled per path vertex (`cols[i]`) exactly like the tessellated path
    /// (along-path reads the arc-length fraction, the rest read position) and is stored in
    /// each vertex's `color` (rgb + paint alpha), constant across the stroke width; a
    /// gradient first splits long segments so the baked LUT is tracked. The AA coverage
    /// is stored separately in `aa.x`, so the fragment can keep the paint alpha linear while
    /// remapping only the coverage perceptually.
    ///
    /// The geometry itself (the ribbons, the joins, the caps, and the shared inner
    /// crossing) is `StrokeExpander.expand` in the `OllinExpander` module, which the
    /// web page's player part compiles to WebAssembly, so a stroke a page carries as
    /// its points expands there vertex for vertex as it does here.

    /// Where consecutive segments of a stroked path cross on the inside of each
    /// turn (see `StrokeExpander.innerCrossings`), for a path of `Vector2`.
    static func innerCrossings(_ pts: [Vector2], closed: Bool,
                               halfWidth: (Int) -> Double) -> [Vector2?] {
        StrokeExpander.innerCrossings(pts.map { Point2D($0.x, $0.y) }, closed: closed, halfWidth: halfWidth)
            .map { $0.map { Vector2($0.x, $0.y) } }
    }

    /// Split a segment's left normal into the two directions its cross-section
    /// spreads along at one end (see `StrokeExpander.spread`), for `Vector2`.
    static func spread(_ crossing: Vector2?, about perp: Vector2) -> (Vector2, Vector2) {
        let (a, b) = StrokeExpander.spread(crossing.map { Point2D($0.x, $0.y) }, about: Point2D(perp.x, perp.y))
        return (Vector2(a.x, a.y), Vector2(b.x, b.y))
    }

    func appendFringeStroke(_ points: [Vector2], closed: Bool, paint: VertexPaint) {
        // A brush replaces the ribbon with a row of stamps. It branches here, ahead
        // of `replicated`, because each stamp draws through an ordinary draw method
        // that replicates itself; wrapping them again would fold every copy twice.
        if let brush = strokeBrushShape {
            if strokeMediumShape != nil {
                noteOnce("strokeBrush(_:) replaces the ribbon with stamps, so strokeMedium(_:) has no ribbon to shade; the brush draws.")
            }
            appendBrushStamps(points, closed: closed, brush: brush)
            return
        }
        // A medium shades the ribbon in its own coordinates, one coat per stroke.
        if let medium = strokeMediumShape {
            if paint.shader == nil {
                appendMediumStroke(points, closed: closed, paint: paint, medium: medium)
                return
            }
            noteOnce("strokeMedium(_:) shades a color or gradient stroke; under stroke(_ shader:) the shader paints the ribbon.")
        }
        // One color at one width along the whole path: expanded into a list of
        // its own and laid into the frame in one pass.
        if case .solid(let color) = paint, strokeIsPlain {
            let expanded = expandedPlainStroke(points, closed: closed)
            replicated { appendExpandedStroke(expanded, color: color) }
            return
        }
        // A dash cuts the path into runs first. Each run expands on its own, with
        // the caps at its ends, and reads its place on the whole path, so a
        // profile or an along-path gradient runs on across the gaps. With no dash
        // on, the one run is the path itself, untouched.
        let runs = strokeRuns(points, closed: closed)
        // Emits only fringe vertices into one `.fringe` batch, so symmetry can
        // replicate the whole expansion as a range copy (see `replicated`).
        replicated {
            for run in runs {
                appendFringeStrokeSingle(run.points, closed: run.closed, paint: paint,
                                         fractions: run.fractions)
            }
        }
    }

    private func appendFringeStrokeSingle(_ points: [Vector2], closed: Bool, paint: VertexPaint,
                                          fractions: [Double]? = nil) {
        // Drop repeated points (a zero-length segment has no direction) and a
        // closed loop's closing duplicate, so every join is well-defined.
        var (pts, ts) = Drawer.deduplicated(points, fractions: fractions, closed: closed)
        // A gradient varies along the run, so split long segments first (like the
        // tessellated path): the per-vertex color samples the baked LUT densely
        // instead of interpolating straight through its stops. A width profile
        // varies along the run the same way, and is sampled per vertex, so it wants
        // the same split. Plain solid strokes are untouched, geometry unchanged.
        if paint.isGradient || !strokeProfileShape.isUniform || !strokeOpacityShape.isUniform {
            (pts, ts) = Drawer.subdivided(pts, fractions: ts, closed: closed, maxLength: 12)
        }
        let n = pts.count
        guard n >= 2 else { return }

        let fw = fringeWidth                    // ~1px AA fringe in screen space
        // Half-width per path vertex. A uniform stroke keeps one constant, which is
        // what makes its geometry and coverage identical to the pre-profile path.
        let profiled = strokeHalfWidths(for: pts, closed: closed, fractions: ts)
        let hws = profiled ?? [Double](repeating: strokeWidth / 2, count: n)

        // Per-vertex paint color (rgb + the paint's own alpha). Along-path reads the
        // arc-length fraction; the rest read the position — matching the tessellated
        // path. Constant across the stroke width (a stroke's gradient runs along it).
        // An opacity profile needs the same arc-length fraction a gradient does, so
        // the two share one measurement of the path.
        let varyingOpacity = !strokeOpacityShape.isUniform
        var cols = [SIMD4<Float>](repeating: .zero, count: n)
        // The opacity profile per path vertex, kept beside the color for a shader
        // paint, whose vertex has no alpha of its own to fold it into.
        var opacityAt = [Float](repeating: 1, count: n)
        if case .solid(let c) = paint, !varyingOpacity {
            for i in 0..<n { cols[i] = c }
        } else {
            var cum = [Double](repeating: 0, count: n)
            for i in 1..<n { cum[i] = cum[i - 1] + (pts[i] - pts[i - 1]).length }
            var total = cum[n - 1]
            if closed { total += (pts[0] - pts[n - 1]).length }
            for i in 0..<n {
                let t = ts?[i] ?? (total > 0 ? cum[i] / total : 0)
                var color = paint.color(at: pts[i], pathT: t)
                // The paint's own alpha stays whole and the recorded opacity scales
                // it, so a translucent brush and a faint moment multiply the way a
                // second pass of ink would.
                if varyingOpacity {
                    let opacity = Float(strokeOpacityShape(t))
                    color.w *= opacity
                    opacityAt[i] = opacity
                }
                cols[i] = color
            }
        }

        let join = expanderJoin, cap = expanderCap
        let scale = ctmScale
        let local = pts.map { Point2D($0.x, $0.y) }
        let start = vertices.count
        // Two or more points always expand to at least one ribbon, so the run is
        // opened here, once, in the state every vertex below would have asked for.
        if case .shader(let shader, _) = paint {
            // A shader stroke: each expanded vertex carries its own uv over the box
            // (the outline's, or this run's footprint), its path vertex's fraction
            // along the run, and its signed offset from the centerline, negative
            // inside a closed outline, with the opacity profile beside the coverage
            // in `aa.y`, and a second slot with the ribbon's own coordinates (see
            // `appendRibbon`).
            var list: [OllinVertex] = []
            var unused: [OllinVertex] = []
            appendRibbon(pts, fractions: ts, closed: closed, paint: paint, halfWidths: hws,
                         colors: cols, opacity: opacityAt, wholeLength: nil,
                         seed: Drawer.mediumSeed(pts[0], transform: transform), coreFirst: false,
                         cores: &list, fringes: &unused)
            let saved = currentPaintShader
            currentPaintShader = shader
            ensureBatch(.fringe)
            vertices.append(contentsOf: list)
            currentPaintShader = saved
        } else {
            ensureBatch(.fringe)
            StrokeExpander.expand(local, closed: closed,
                                  halfWidths: hws, colors: cols, fringe: fw, ctmScale: scale,
                                  join: join, cap: cap) { v in
                emitFringe(v.position, cov: v.coverage, far: v.far, color: v.color)
            }
        }
        if recordsWebSources, paint.shader == nil {
            // One color when the paint is solid and the opacity does not vary;
            // one half-width when no profile is on.
            var single: SIMD4<Float>? = nil
            if case .solid(let c) = paint, !varyingOpacity { single = c }
            webSources.append(WebSource(kind: .stroke(closed: closed, join: join, cap: cap, fringe: fw, ctmScale: scale,
                                                      halfWidths: profiled, halfWidth: strokeWidth / 2,
                                                      colors: single == nil ? cols : nil, color: single ?? cols[0]),
                                        points: local, transform: transformIsIdentity ? nil : transform,
                                        vertexRange: start ..< vertices.count))
        }
    }

    // MARK: Ribbons

    /// A stroke under a medium (`strokeMedium(_:)`): the path's runs (the whole
    /// path, or its dashes) expanded into one batch of its own, every core
    /// triangle ahead of every fringe triangle, so that the coat draw lays the
    /// stroke down once where it crosses itself (the first triangle to reach a
    /// sample claims it, and a core reaches first). Each vertex carries the
    /// ribbon's own coordinates in its second slot (see `appendRibbon`).
    ///
    /// An ink stroke is the exception: it lays a second coat where it crosses
    /// itself, as a pen does, so it asks for no stencil and no batch of its own
    /// (consecutive pen strokes share one). Its ribbon runs `ribbonSpread`
    /// wider each side and square past the ends, room for the feather, and the
    /// nib's own end keeps the stroke's cap, carried on the medium.
    private func appendMediumStroke(_ points: [Vector2], closed: Bool, paint: VertexPaint,
                                    medium given: StrokeMedium) {
        var medium = given
        let runs = strokeRuns(points, closed: closed)
        // A dash reads its place on the whole path, so its distance along does too.
        let whole: Double? = runs.contains { $0.fractions != nil }
            ? Contour(points, closed: closed).length : nil
        guard let first = points.first else { return }
        let seed = Drawer.mediumSeed(first, transform: transform)
        var cap = expanderCap
        if medium.kind == .ink {
            medium.cap = strokeCapStyle
            cap = .square
        }
        let savedMedium = currentPaintMedium, savedCoat = currentPaintCoat
        currentPaintMedium = medium
        currentPaintCoat = medium.laysOneCoat ? mediumStrokeCount : nil
        mediumStrokeCount += 1
        defer { currentPaintMedium = savedMedium; currentPaintCoat = savedCoat }
        if let target = currentTarget {
            if medium.laysOneCoat { target.needsStencil = true }
            if medium.readsGround {
                noteOnce("A wet stroke medium drags the canvas's ground; inside a layer it has no ground to drag and paints its pigment alone.")
            }
        } else if medium.laysOneCoat {
            usesCoatStencil = true
        }
        replicated {
            var cores: [OllinVertex] = []
            var fringes: [OllinVertex] = []
            var recorded: [WebRibbonRun] = []
            for run in runs {
                appendMediumRun(run.points, closed: run.closed, paint: paint, medium: medium, cap: cap,
                                fractions: run.fractions, wholeLength: whole, seed: seed,
                                cores: &cores, fringes: &fringes, recorded: &recorded)
            }
            guard !cores.isEmpty || !fringes.isEmpty else { return }
            ensureBatch(.fringe)
            let start = vertices.count
            vertices.append(contentsOf: cores)
            vertices.append(contentsOf: fringes)
            if recordsWebSources, paint.shader == nil {
                webSources.append(WebSource(kind: .ribbons(runs: recorded, join: expanderJoin, cap: cap,
                                                           fringe: fringeWidth, ctmScale: ctmScale,
                                                           wholeLength: whole, seed: seed),
                                            points: [], transform: transformIsIdentity ? nil : transform,
                                            vertexRange: start ..< vertices.count))
            }
        }
    }

    /// One run of a medium stroke, prepared as the plain expander path prepares
    /// it (de-duplicated, subdivided where a gradient or a profile asks, a
    /// half-width and a color per path vertex, and under ink the pen's pace per
    /// path vertex with the half-widths spread for the feather), into `cores`
    /// and `fringes`.
    private func appendMediumRun(_ points: [Vector2], closed: Bool, paint: VertexPaint,
                                 medium: StrokeMedium, cap: StrokeExpanderCap,
                                 fractions: [Double]?, wholeLength: Double?, seed: Float,
                                 cores: inout [OllinVertex], fringes: inout [OllinVertex],
                                 recorded: inout [WebRibbonRun]) {
        var (pts, ts) = Drawer.deduplicated(points, fractions: fractions, closed: closed)
        if paint.isGradient || !strokeProfileShape.isUniform || !strokeOpacityShape.isUniform {
            (pts, ts) = Drawer.subdivided(pts, fractions: ts, closed: closed, maxLength: 12)
        }
        let n = pts.count
        guard n >= 2 else { return }
        var hws = strokeHalfWidths(for: pts, closed: closed, fractions: ts)
            ?? [Double](repeating: strokeWidth / 2, count: n)
        let spread = medium.ribbonSpread
        if spread > 0 { hws = hws.map { $0 + spread } }
        let varyingOpacity = !strokeOpacityShape.isUniform
        let isInk = medium.kind == .ink
        var cols = [SIMD4<Float>](repeating: .zero, count: n)
        var paces: [Float]? = nil
        if case .solid(let c) = paint, !varyingOpacity, !isInk || strokePaceShape == nil {
            for i in 0..<n { cols[i] = c }
        } else {
            var cum = [Double](repeating: 0, count: n)
            for i in 1..<n { cum[i] = cum[i - 1] + (pts[i] - pts[i - 1]).length }
            var total = cum[n - 1]
            if closed { total += (pts[0] - pts[n - 1]).length }
            var pace = [Float](repeating: 1, count: n)
            for i in 0..<n {
                let t = ts?[i] ?? (total > 0 ? cum[i] / total : 0)
                var color = paint.color(at: pts[i], pathT: t)
                if varyingOpacity { color.w *= Float(strokeOpacityShape(t)) }
                cols[i] = color
                if let shape = strokePaceShape { pace[i] = Float(max(shape(t), 0)) }
            }
            if isInk, strokePaceShape != nil { paces = pace }
        }
        if isInk, paces == nil { paces = [Float](repeating: 1, count: n) }
        appendRibbon(pts, fractions: ts, closed: closed, paint: paint, halfWidths: hws, colors: cols,
                     opacity: nil, paces: paces, wholeLength: wholeLength, seed: seed, cap: cap,
                     coreFirst: true, cores: &cores, fringes: &fringes)
        if recordsWebSources {
            recorded.append(WebRibbonRun(points: pts.map { Point2D($0.x, $0.y) }, closed: closed,
                                         halfWidths: hws, colors: cols, fractions: ts, paces: paces))
        }
    }

    /// Expand one prepared run (points, half-widths, and colors per path vertex)
    /// into vertex pairs: the first slot the vertex a stroke always gets, the
    /// second the ribbon's own coordinates at the same position (see
    /// `OllinVertex`). A vertex's distance along is its path vertex's plus its
    /// offset along that vertex's tangent (the bisector of the two segments
    /// there), which is one affine map around each path vertex, so every triangle
    /// meeting there agrees on it and a cap carries it past the ends. Its place
    /// across is its offset over the local half-width, signed as the shader
    /// paint's distance is (negative inside a closed outline).
    ///
    /// With `coreFirst`, a triangle touching the outer edge (a fringe triangle:
    /// one of its corners has no coverage) goes to `fringes` and every other to
    /// `cores`; without it every triangle goes to `cores` in the expander's order.
    /// `opacity` is the shader paint's per-vertex opacity profile; `nil` writes
    /// the color as the plain fringe vertex does. A shader paint's first slot
    /// carries its uv, its fraction along (`colors[i].z`), and its offset.
    /// `paces` is a pen's pace per path vertex (an ink stroke), written to the
    /// first slot's `aa.y` where a shader paint writes its opacity; `nil` writes
    /// 0 there. `cap` overrides the stroke's cap for the expansion (an ink
    /// stroke runs square past its ends); `nil` is the stroke's own.
    func appendRibbon(_ pts: [Vector2], fractions ts: [Double]?, closed: Bool, paint: VertexPaint,
                      halfWidths hws: [Double], colors cols: [SIMD4<Float>], opacity: [Float]?,
                      paces: [Float]? = nil, wholeLength: Double?, seed: Float,
                      cap: StrokeExpanderCap? = nil, coreFirst: Bool,
                      cores: inout [OllinVertex], fringes: inout [OllinVertex]) {
        let n = pts.count
        guard n >= 2 else { return }
        let fw = fringeWidth
        let frame = RibbonFrame(pts.map { Point2D($0.x, $0.y) }, closed: closed, halfWidths: hws, fringe: fw,
                                fractions: ts, wholeLength: wholeLength)
        let box: PaintBox? = {
            guard case .shader(_, let given) = paint else { return nil }
            return given ?? PaintBox.around(pts, inflate: closed ? 0 : (hws.max() ?? 0) + fw / 2)
        }()
        let identity = transformIsIdentity, m = transform
        let lengthF = Float(frame.length)
        func write(_ v: StrokeVertex, _ src: Int, wraps: Bool, into list: inout [OllinVertex]) {
            let p = Vector2(Double(v.position.x), Double(v.position.y))
            let (a, across, along) = frame.coordinates(Point2D(p.x, p.y), offset: v.offset, source: src,
                                                       wraps: wraps)
            let hw = hws[src]
            let color: SIMD4<Float>
            let aaY: Float
            if let box, let opacity {
                let uv = box.uv(p)
                color = SIMD4<Float>(uv.x, uv.y, cols[src].z, v.offset * Float(frame.inward))
                aaY = opacity[src]
            } else {
                color = v.color
                aaY = paces?[src] ?? 0
            }
            var position = v.position
            if !identity {
                let q = m * SIMD3<Float>(position.x, position.y, 1)
                position = SIMD2<Float>(q.x, q.y)
            }
            list.append(OllinVertex(position: position, aa: SIMD2<Float>(v.coverage, aaY), color: color))
            list.append(OllinVertex(position: position, aa: SIMD2<Float>(Float(a), across),
                                    color: SIMD4<Float>(Float(hw), seed, along, lengthF)))
        }
        var tri: [(StrokeVertex, Int)] = []
        tri.reserveCapacity(3)
        StrokeExpander.expand(pts.map { Point2D($0.x, $0.y) }, closed: closed,
                              halfWidths: hws, colors: cols, fringe: fw, ctmScale: ctmScale,
                              join: expanderJoin, cap: cap ?? expanderCap) { v, source in
            tri.append((v, source))
            guard tri.count == 3 else { return }
            let wraps = frame.wraps(tri[0].1, tri[1].1, tri[2].1)
            let toFringe = coreFirst && tri.contains { $0.0.coverage <= 0 }
            for (u, src) in tri {
                if toFringe { write(u, src, wraps: wraps, into: &fringes) }
                else { write(u, src, wraps: wraps, into: &cores) }
            }
            tri.removeAll(keepingCapacity: true)
        }
    }

    /// A stroke's seed for a medium: its first point on the canvas, so a mark
    /// redrawn every frame keeps its bristles and two marks differ, whatever
    /// order they are drawn in.
    static func mediumSeed(_ p: Vector2, transform: matrix_float3x3) -> Float {
        let q = transform * SIMD3<Float>(Float(p.x), Float(p.y), 1)
        var h = UInt64(bitPattern: Int64((Double(q.x) * 16).rounded())) &* 0x9E37_79B9_7F4A_7C15
        h ^= UInt64(bitPattern: Int64((Double(q.y) * 16).rounded())) &* 0xC2B2_AE3D_27D4_EB4F
        h ^= h >> 29
        return Float(h % 4096)
    }

    /// The current join, as the expander names it.
    private var expanderJoin: StrokeExpanderJoin {
        switch strokeJoinStyle {
        case .miter: .miter
        case .bevel: .bevel
        case .round: .round
        }
    }

    /// The current cap, as the expander names it.
    private var expanderCap: StrokeExpanderCap {
        switch strokeCapStyle {
        case .butt: .butt
        case .square: .square
        case .round: .round
        }
    }

    /// Whether a stroke drawn now is one width along its whole length, with no
    /// dash, brush, or fading opacity, and no page recording its source: the
    /// stroke whose expansion carries nothing but positions and coverage, and
    /// so can be made once and colored as it is laid into the frame.
    var strokeIsPlain: Bool {
        strokeBrushShape == nil && strokeMediumShape == nil && (strokeDashPattern?.isSolid ?? true)
            && strokeProfileShape.isUniform && strokeOpacityShape.isUniform && !recordsWebSources
    }

    /// The settings a plain stroke's expansion depends on beyond its points,
    /// which a kept shape compares before reusing one.
    var plainStrokeKey: ShapeMemory.StrokeKey {
        ShapeMemory.StrokeKey(halfWidth: strokeWidth / 2, join: strokeJoinStyle, cap: strokeCapStyle,
                              ctmScale: ctmScale, fringe: fringeWidth)
    }

    /// A plain stroke (see `strokeIsPlain`) along `points`, expanded before the
    /// transform: the vertices `appendFringeStrokeSingle` lays down for a solid
    /// paint, without their color.
    func expandedPlainStroke(_ points: [Vector2], closed: Bool) -> [ExpandedStrokeVertex] {
        let (pts, _) = Drawer.deduplicated(points, fractions: nil, closed: closed)
        let n = pts.count
        guard n >= 2 else { return [] }
        var expanded: [ExpandedStrokeVertex] = []
        StrokeExpander.expand(pts.map { Point2D($0.x, $0.y) }, closed: closed,
                              halfWidths: [Double](repeating: strokeWidth / 2, count: n),
                              colors: [SIMD4<Float>](repeating: .zero, count: n),
                              fringe: fringeWidth, ctmScale: ctmScale,
                              join: expanderJoin, cap: expanderCap) { v in
            expanded.append(ExpandedStrokeVertex(position: v.position, coverage: v.coverage, far: v.far))
        }
        return expanded
    }

    /// Lay an expanded plain stroke into the frame under the current transform,
    /// every vertex in `color`.
    func appendExpandedStroke(_ expanded: [ExpandedStrokeVertex], color: SIMD4<Float>) {
        guard !expanded.isEmpty else { return }
        ensureBatch(.fringe)
        if transformIsIdentity {
            vertices.append(contentsOf: expanded.lazy.map {
                OllinVertex(position: $0.position, aa: SIMD2<Float>($0.coverage, $0.far), color: color)
            })
        } else {
            let t = transform
            vertices.append(contentsOf: expanded.lazy.map {
                let p = t * SIMD3<Float>($0.position.x, $0.position.y, 1)
                return OllinVertex(position: SIMD2<Float>(p.x, p.y), aa: SIMD2<Float>($0.coverage, $0.far), color: color)
            })
        }
    }

    /// Lay fill triangles (every three points one triangle) into the frame
    /// under the current transform, every vertex in `color`: what `emitTriangle`
    /// does for a solid paint, in one pass.
    func appendSolidTriangles(_ triangles: [Vector2], color: SIMD4<Float>) {
        let count = triangles.count / 3 * 3
        guard count > 0 else { return }
        ensureBatch(.triangles)
        if transformIsIdentity {
            vertices.append(contentsOf: triangles[..<count].lazy.map {
                OllinVertex(position: $0.simd2, color: color)
            })
        } else {
            let t = transform
            vertices.append(contentsOf: triangles[..<count].lazy.map {
                let p = t * SIMD3<Float>(Float($0.x), Float($0.y), 1)
                return OllinVertex(position: SIMD2<Float>(p.x, p.y), color: color)
            })
        }
    }

    /// Pick a vertex count that keeps each edge segment ≲ 8 points long, so big
    /// circles stay smooth and small ones stay cheap. With 4× MSAA smoothing the
    /// edges, an 8-point chord is visually indistinguishable from a finer one at
    /// these sizes, for roughly half the tessellated vertices.
    func circleSegments(for radius: Double) -> Int {
        StrokeExpander.circleSegments(for: radius)
    }

    /// One straight stroke segment as a rectangle (two triangles) of width
    /// `2 * half`, offset perpendicular to the segment direction. Each end takes
    /// its own color, so a gradient stroke shades across the quad; a solid
    /// stroke passes the same color twice.
    func appendSegment(from a: Vector2, to b: Vector2, half: Double,
                               colorA: SIMD4<Float>, colorB: SIMD4<Float>) {
        let d = b - a
        let len = d.length
        guard len > 0 else { return }   // skip zero-length (repeated) points
        // Perpendicular to the segment, scaled to the half-width.
        let n = Vector2(-d.y, d.x) / len * half
        let a0 = (a + n).simd2
        let a1 = (a - n).simd2
        let b0 = (b + n).simd2
        let b1 = (b - n).simd2
        // Quad (a0, b0, b1, a1) -> two triangles.
        emit(a0, color: colorA)
        emit(b0, color: colorB)
        emit(b1, color: colorB)
        emit(a0, color: colorA)
        emit(b1, color: colorB)
        emit(a1, color: colorA)
    }

    /// Stroke a polyline or closed contour as butt segment quads plus a join
    /// filler at each shared vertex, so corners close cleanly instead of leaving
    /// the gap two independent butt ends make. The join style (`strokeJoin`)
    /// decides each corner: `.miter` extends the outer edges to a point (bevel
    /// past `miterLimit` so an acute corner doesn't spike), `.bevel` always cuts
    /// it flat, `.round` fills it with an arc. Open paths finish their ends with
    /// the cap style (`strokeCap`); closed ones join every vertex and have no
    /// ends. Only the outer gap needs a filler: on the inner side the two segments
    /// end on their shared crossing (`innerCrossings`), which covers the turn
    /// exactly once so translucent ink lays down one coat. The filler fans from
    /// that crossing, which is the point both end edges run to.
    func appendStrokedPath(_ points: [Vector2], closed: Bool,
                                   half: Double, paint: VertexPaint) {
        // Emits only triangles into one batch; symmetry replicates the whole
        // stroke as a range copy (see `replicated`). A shader paint's run carries
        // its shader; its quads read the path vertex's uv at both ends, so across
        // a glyph outline's thin stroke the uv is the path's, and the offset zero.
        if strokeMediumShape != nil {
            noteOnce("strokeMedium(_:) shades the ribbon strokes; an outline glyph's stroke draws plain.")
        }
        let saved = currentPaintShader
        if let shader = paint.shader { currentPaintShader = shader }
        replicated { appendStrokedPathSingle(points, closed: closed, half: half, paint: paint) }
        currentPaintShader = saved
    }

    private func appendStrokedPathSingle(_ points: [Vector2], closed: Bool,
                                         half: Double, paint: VertexPaint) {
        guard half > 0 else { return }
        // Drop repeated points; a zero-length segment has no direction.
        var pts: [Vector2] = []
        for p in points where (pts.last.map { ($0 - p).length > 1e-9 } ?? true) {
            pts.append(p)
        }
        if closed, pts.count > 1, (pts[0] - pts[pts.count - 1]).length <= 1e-9 {
            pts.removeLast()
        }
        // A segment quad carries color only at its two ends, so a gradient
        // crossing a long straight run would interpolate straight through its
        // stops (and a radial sweep would corner instead of curve) — split long
        // segments first. The inserted points are collinear, so the join filler
        // below skips them. Solid strokes keep their geometry untouched.
        if paint.isGradient {
            pts = Drawer.subdivided(pts, closed: closed, maxLength: 12)
        }
        let n = pts.count
        guard n >= 2 else { return }

        // Arc-length fraction at each vertex (0…1 over the path, the closing
        // segment included), read by along-path paint.
        var ts: [Double] = []
        var solidColor: SIMD4<Float>? = nil
        if case .solid(let c) = paint { solidColor = c }
        if solidColor == nil {
            var cumulative: [Double] = [0]
            cumulative.reserveCapacity(n)
            for i in 1..<n { cumulative.append(cumulative[i - 1] + (pts[i] - pts[i - 1]).length) }
            var total = cumulative[n - 1]
            if closed { total += (pts[0] - pts[n - 1]).length }
            ts = total > 0 ? cumulative.map { $0 / total } : Array(repeating: 0, count: n)
        }
        func colorAt(_ i: Int) -> SIMD4<Float> {
            solidColor ?? paint.color(at: pts[i], pathT: ts[i])
        }

        // Consecutive segments end on their shared inner crossing rather than each
        // on its own perpendicular, so a turn is covered once and translucent ink
        // lays down one coat (see `innerCrossings`).
        let innerMiter = Drawer.innerCrossings(pts, closed: closed, halfWidth: { _ in half })
        let segments = closed ? n : n - 1
        for i in 0..<segments {
            // The closing segment runs back to the start: its far end is the
            // path's t = 1, not the first vertex's t = 0.
            let j = (i + 1) % n
            let colorB = (closed && j == 0 && solidColor == nil)
                ? paint.color(at: pts[0], pathT: 1) : colorAt(j)
            let d = pts[j] - pts[i]
            let len = d.length
            guard len > 0 else { continue }   // skip zero-length (repeated) points
            let perp = Vector2(-d.y, d.x) / len
            let (a0, b0) = Drawer.spread(innerMiter[i], about: perp)
            let (a1, b1) = Drawer.spread(innerMiter[j], about: perp)
            let colorA = colorAt(i)
            // Quad (start +side, end +side, end -side, start -side).
            let s0 = (pts[i] + a0 * half).simd2, s1 = (pts[i] + b0 * half).simd2
            let e0 = (pts[j] + a1 * half).simd2, e1 = (pts[j] + b1 * half).simd2
            emit(s0, color: colorA); emit(e0, color: colorB); emit(e1, color: colorB)
            emit(s0, color: colorA); emit(e1, color: colorB); emit(s1, color: colorA)
        }

        let miterLimit = 8.0
        let joins = closed ? Array(0..<n) : Array(1..<(n - 1))
        for v in joins {
            let curr = pts[v]
            let d0v = curr - pts[(v - 1 + n) % n]
            let d1v = pts[(v + 1) % n] - curr
            let l0 = d0v.length, l1 = d1v.length
            guard l0 > 1e-9, l1 > 1e-9 else { continue }
            let d0 = d0v / l0, d1 = d1v / l1
            let n0 = Vector2(-d0.y, d0.x)   // unit left normals
            let n1 = Vector2(-d1.y, d1.x)
            let cross = d0.x * d1.y - d0.y * d1.x
            guard abs(cross) > 1e-6 else { continue }   // collinear: no gap to fill
            // Fill on the outer side of the turn (where the two quads diverge).
            // The whole join takes the corner vertex's color (it spans no length).
            let color = colorAt(v)
            let side: Double = cross >= 0 ? -1 : 1
            let cornerA = curr + n0 * (side * half)
            let cornerB = curr + n1 * (side * half)
            // The gap is bounded by the two segments' end edges, and both of those
            // now run from their outer corner to the shared inner crossing, so the
            // fan starts there. Fanning from `curr` instead would put the apex in
            // the middle of each edge: a T-junction, whose hairline shows as a pale
            // tick on the outside of every turn. Where there is no usable crossing
            // the ends are square and `curr` is the point they share.
            let apex = innerMiter[v].map { curr + $0 * half } ?? curr
            let apexV = apex.simd2
            switch strokeJoinStyle {
            case .round:
                // Arc the outer gap from one corner to the other about `curr`,
                // sweeping the short (minor) way between them.
                let va = cornerA - curr, vb = cornerB - curr
                let startAngle = atan2(va.y, va.x)
                let sweep = atan2(va.x * vb.y - va.y * vb.x, va.x * vb.x + va.y * vb.y)
                appendArcFan(center: curr, radius: half, startAngle: startAngle,
                             sweep: sweep, color: color, apex: apex)
            case .bevel:
                emit(apexV, color: color); emit(cornerA.simd2, color: color); emit(cornerB.simd2, color: color)
            case .miter:
                let bisector = n0 + n1
                let bisectorLength = bisector.length
                let cosHalf = bisectorLength > 1e-6 ? (bisector.x * n0.x + bisector.y * n0.y) / bisectorLength : 0
                if cosHalf > 1e-4, 1 / cosHalf <= miterLimit {
                    let miter = (curr + bisector / bisectorLength * (side * half / cosHalf)).simd2
                    emit(apexV, color: color); emit(cornerA.simd2, color: color); emit(miter, color: color)
                    emit(apexV, color: color); emit(miter, color: color); emit(cornerB.simd2, color: color)
                } else {
                    emit(apexV, color: color); emit(cornerA.simd2, color: color); emit(cornerB.simd2, color: color)
                }
            }
        }

        // Cap the two open ends (closed paths have none). The cap direction points
        // outward — away from the path — along the end segment.
        guard !closed else { return }
        let dStart = pts[1] - pts[0]
        if dStart.length > 1e-9 {
            appendCap(at: pts[0], outward: dStart / dStart.length * -1, half: half, color: colorAt(0))
        }
        let dEnd = pts[n - 1] - pts[n - 2]
        if dEnd.length > 1e-9 {
            appendCap(at: pts[n - 1], outward: dEnd / dEnd.length, half: half, color: colorAt(n - 1))
        }
    }

    /// The region a profiled stroke along `points` covers, as one nonzero-wound
    /// `Shape`: a trapezoid per segment, a corner wedge per join, and the end caps,
    /// each wound the same way so the nonzero rule reads their union without any
    /// boolean work. `nil` when the stroke is the plain constant-width kind, which
    /// exports as a stroked path with a `stroke-width` instead.
    ///
    /// This is the vector counterpart of the fringe expander, minus the fringe: an
    /// exported document has no anti-aliasing to carry, so the outline is the true
    /// edge. Both are built from the same per-vertex half-widths, so what a plotter
    /// or a PDF draws is the mark the screen showed.
    func variableStrokeOutline(_ points: [Vector2], closed: Bool,
                               fractions: [Double]? = nil) -> Shape? {
        guard !strokeProfileShape.isUniform, strokeWidth > 0 else { return nil }
        var (pts, ts) = Drawer.deduplicated(points, fractions: fractions, closed: closed)
        (pts, ts) = Drawer.subdivided(pts, fractions: ts, closed: closed, maxLength: 12)
        let n = pts.count
        guard n >= 2, let hws = strokeHalfWidths(for: pts, closed: closed, fractions: ts) else { return nil }

        var contours: [Contour] = []
        /// Add one piece of the outline, wound counter-clockwise so every piece
        /// agrees and the nonzero rule fills their union.
        func piece(_ poly: [Vector2]) {
            guard poly.count >= 3 else { return }
            var area = 0.0
            for i in 0..<poly.count {
                let a = poly[i], b = poly[(i + 1) % poly.count]
                area += a.x * b.y - b.x * a.y
            }
            guard abs(area) > 1e-12 else { return }
            contours.append(Contour(area > 0 ? poly : poly.reversed(), closed: true))
        }
        func segDir(_ a: Vector2, _ b: Vector2) -> Vector2 {
            let d = b - a; let l = d.length
            return l > 1e-9 ? d / l : Vector2(1, 0)
        }
        func leftNormal(_ d: Vector2) -> Vector2 { Vector2(-d.y, d.x) }

        // Body: one trapezoid per segment, its two ends at their vertices' widths.
        for i in 0..<(closed ? n : n - 1) {
            let j = (i + 1) % n
            let perp = leftNormal(segDir(pts[i], pts[j]))
            piece([pts[i] + perp * hws[i], pts[j] + perp * hws[j],
                   pts[j] - perp * hws[j], pts[i] - perp * hws[i]])
        }

        // Corners: fill the outer gap between two segments, per `strokeJoin`.
        for v in closed ? Array(0..<n) : Array(1..<(n - 1)) {
            let curr = pts[v]
            let d0 = segDir(pts[(v - 1 + n) % n], curr), d1 = segDir(curr, pts[(v + 1) % n])
            let cross = d0.x * d1.y - d0.y * d1.x
            guard abs(cross) > 1e-9 else { continue }
            let p0 = leftNormal(d0), p1 = leftNormal(d1)
            let side: Double = cross >= 0 ? -1 : 1
            let half = hws[v]
            let a = curr + p0 * (side * half), b = curr + p1 * (side * half)
            switch strokeJoinStyle {
            case .bevel:
                piece([curr, a, b])
            case .miter:
                let bis = p0 + p1, bl = bis.length
                let cosHalf = bl > 1e-6 ? (bis.x * p0.x + bis.y * p0.y) / bl : 0
                if cosHalf > 1e-4, 1 / cosHalf <= 8 {
                    piece([curr, a, curr + bis / bl * (side * half / cosHalf), b])
                } else {
                    piece([curr, a, b])
                }
            case .round:
                let oa = p0 * side, ob = p1 * side
                let a0 = atan2(oa.y, oa.x)
                let sweep = atan2(oa.x * ob.y - oa.y * ob.x, oa.x * ob.x + oa.y * ob.y)
                let steps = max(1, Int((abs(sweep) / (2 * .pi)
                                        * Double(circleSegments(for: half))).rounded(.up)))
                var fan = [curr]
                for s in 0...steps {
                    let ang = a0 + sweep * Double(s) / Double(steps)
                    fan.append(curr + Vector2(cos(ang), sin(ang)) * half)
                }
                piece(fan)
            }
        }

        // Ends: the cap style, at the end vertex's own width.
        if !closed {
            func cap(at i: Int, _ outward: Vector2) {
                let p = pts[i], half = hws[i], perp = leftNormal(outward)
                switch strokeCapStyle {
                case .butt:
                    return
                case .square:
                    piece([p + perp * half, p + perp * half + outward * half,
                           p - perp * half + outward * half, p - perp * half])
                case .round:
                    let steps = max(4, circleSegments(for: half) / 2)
                    let base = atan2(perp.y, perp.x)
                    let rot90 = Vector2(-perp.y, perp.x)
                    let dir: Double = (outward.x * rot90.x + outward.y * rot90.y) >= 0 ? 1 : -1
                    var fan = [p]
                    for s in 0...steps {
                        let ang = base + .pi * (Double(s) / Double(steps)) * dir
                        fan.append(p + Vector2(cos(ang), sin(ang)) * half)
                    }
                    piece(fan)
                }
            }
            cap(at: 0, segDir(pts[0], pts[1]) * -1)
            cap(at: n - 1, segDir(pts[n - 2], pts[n - 1]))
        }
        return contours.isEmpty ? nil : Shape(contours: contours, winding: .nonZero)
    }

    /// `pts` with every segment longer than `maxLength` split into equal pieces
    /// (the closing segment of a closed path included), so per-vertex gradient
    /// color tracks the paint instead of skipping its stops.
    static func subdivided(_ pts: [Vector2], closed: Bool, maxLength: Double) -> [Vector2] {
        guard pts.count >= 2 else { return pts }
        var out: [Vector2] = []
        out.reserveCapacity(pts.count)
        let segments = closed ? pts.count : pts.count - 1
        for i in 0..<segments {
            let a = pts[i]
            let b = pts[(i + 1) % pts.count]
            out.append(a)
            let pieces = Int(((b - a).length / maxLength).rounded(.up))
            if pieces > 1 {
                for k in 1..<pieces {
                    out.append(a + (b - a) * (Double(k) / Double(pieces)))
                }
            }
        }
        if !closed { out.append(pts[pts.count - 1]) }
        return out
    }

    /// `subdivided(_:closed:maxLength:)` with `fractions` (where each point sits
    /// on the whole path a dash cut this one from) interpolated onto the points
    /// it inserts, so a profile read per vertex keeps its place.
    static func subdivided(_ pts: [Vector2], fractions: [Double]?, closed: Bool,
                           maxLength: Double) -> ([Vector2], [Double]?) {
        guard let fractions, fractions.count == pts.count, pts.count >= 2 else {
            return (subdivided(pts, closed: closed, maxLength: maxLength), nil)
        }
        var out: [Vector2] = []
        var outT: [Double] = []
        out.reserveCapacity(pts.count)
        outT.reserveCapacity(pts.count)
        let segments = closed ? pts.count : pts.count - 1
        for i in 0..<segments {
            let j = (i + 1) % pts.count
            let a = pts[i], b = pts[j]
            let ta = fractions[i], tb = fractions[j]
            out.append(a)
            outT.append(ta)
            let pieces = Int(((b - a).length / maxLength).rounded(.up))
            if pieces > 1 {
                for k in 1..<pieces {
                    let f = Double(k) / Double(pieces)
                    out.append(a + (b - a) * f)
                    outT.append(ta + (tb - ta) * f)
                }
            }
        }
        if !closed {
            out.append(pts[pts.count - 1])
            outT.append(fractions[pts.count - 1])
        }
        return (out, outT)
    }

    /// `points` with repeated points and a closed loop's closing duplicate
    /// dropped (a zero-length segment has no direction), and `fractions`, when
    /// given for every point, kept in step with them.
    static func deduplicated(_ points: [Vector2], fractions: [Double]?,
                             closed: Bool) -> ([Vector2], [Double]?) {
        let keeps = fractions?.count == points.count
        var pts: [Vector2] = []
        var ts: [Double] = []
        for (k, p) in points.enumerated() where (pts.last.map { ($0 - p).length > 1e-9 } ?? true) {
            pts.append(p)
            if keeps, let fractions { ts.append(fractions[k]) }
        }
        if closed, pts.count > 1, (pts[0] - pts[pts.count - 1]).length <= 1e-9 {
            pts.removeLast()
            if keeps { ts.removeLast() }
        }
        return (pts, keeps ? ts : nil)
    }

    // MARK: Dashes

    /// One stretch of a path the stroke expander takes at a time: the whole
    /// path, or one dash of it. `fractions` says where each point sits on the
    /// whole path, as a fraction of its length, for a dash; `nil` is the whole.
    struct StrokeRun {
        var points: [Vector2]
        var closed: Bool
        var fractions: [Double]?
    }

    /// The path as the runs the current dash cuts it into, or the path itself
    /// as one run when no dash is on or the pattern leaves it whole.
    func strokeRuns(_ points: [Vector2], closed: Bool) -> [StrokeRun] {
        guard let pieces = dashCut(points, closed: closed) else {
            return [StrokeRun(points: points, closed: closed, fractions: nil)]
        }
        return pieces.map { StrokeRun(points: $0.points, closed: false, fractions: $0.fractions) }
    }

    /// The pieces the current dash leaves along `points`, or `nil` when no dash
    /// is on, the pattern leaves the path whole, or the pattern is so fine over
    /// this path that cutting it would cost more than the rest of the frame
    /// (tens of thousands of dashes on one path read as a solid line anyway).
    func dashCut(_ points: [Vector2], closed: Bool) -> [StrokeDash.Piece]? {
        guard let dash = strokeDashPattern, !dash.isSolid else { return nil }
        let length = Contour(points, closed: closed).length
        if dash.dashCount(along: length) > Drawer.maxDashesPerPath {
            noteOnce("strokeDash(_:) would cut more than \(Drawer.maxDashesPerPath) dashes along one path (a period of \(dash.period) over \(Int(length)) points); the path draws whole.")
            return nil
        }
        return dash.cut(points, closed: closed)
    }

    /// The most dashes one path is cut into before it draws whole instead.
    static let maxDashesPerPath = 20_000

    /// A map from a run's own fraction (`0` at its start, `1` at its end, by
    /// length) to its place on the whole path, piecewise linear over the run's
    /// points; the identity for a run that is the whole path. What a brush
    /// reads its width and opacity through, so the stamps on a dash keep the
    /// profile's place.
    static func fractionMap(_ run: StrokeRun) -> (Double) -> Double {
        guard let f = run.fractions, f.count == run.points.count, run.points.count >= 2 else {
            return { $0 }
        }
        var cum = [Double](repeating: 0, count: f.count)
        for i in 1..<f.count { cum[i] = cum[i - 1] + (run.points[i] - run.points[i - 1]).length }
        let total = cum[cum.count - 1]
        guard total > 0 else { return { _ in f[0] } }
        return { t in
            let s = min(max(t, 0), 1) * total
            var i = 0
            while i < cum.count - 2 && cum[i + 1] < s { i += 1 }
            let len = cum[i + 1] - cum[i]
            let k = len > 0 ? (s - cum[i]) / len : 0
            return f[i] + (f[i + 1] - f[i]) * k
        }
    }

    /// Finish one open end of a stroked path per `strokeCap`. `outward` is the
    /// unit direction pointing away from the path; `.butt` adds nothing, `.round`
    /// caps with a half-disk, `.square` extends a flat quad `half` past the end.
    private func appendCap(at point: Vector2, outward: Vector2,
                           half: Double, color: SIMD4<Float>) {
        let perp = Vector2(-outward.y, outward.x)   // unit, across the stroke
        switch strokeCapStyle {
        case .butt:
            return
        case .round:
            // Half-disk: a π sweep from one edge to the other, bulging outward.
            // `perp` is 90° from `outward`, so sweeping −π routes through it.
            appendArcFan(center: point, radius: half,
                         startAngle: atan2(perp.y, perp.x), sweep: -.pi, color: color)
        case .square:
            let n = perp * half
            let ext = outward * half
            let a0 = (point + n).simd2
            let a1 = (point - n).simd2
            let b0 = (point + n + ext).simd2
            let b1 = (point - n + ext).simd2
            emit(a0, color: color); emit(b0, color: color); emit(b1, color: color)
            emit(a0, color: color); emit(b1, color: color); emit(a1, color: color)
        }
    }

    /// Triangle-fan an arc of `radius` about `center`, starting at `startAngle`
    /// and sweeping `sweep` radians (signed). The step count scales with the arc
    /// length, so round joins and caps stay smooth without over-tessellating.
    ///
    /// `apex` moves the point the triangles fan from, for a round join whose two
    /// segments meet at their inner crossing rather than at the path vertex. The
    /// region is still star-shaped about it, so the fan covers the same gap.
    private func appendArcFan(center: Vector2, radius: Double,
                              startAngle: Double, sweep: Double, color: SIMD4<Float>,
                              apex: Vector2? = nil) {
        guard radius > 0, abs(sweep) > 1e-6 else { return }
        let full = Double(circleSegments(for: radius))
        let steps = max(1, Int((abs(sweep) / (2 * .pi) * full).rounded(.up)))
        let c = (apex ?? center).simd2
        var prev = SIMD2<Float>(Float(center.x + cos(startAngle) * radius),
                                Float(center.y + sin(startAngle) * radius))
        for i in 1...steps {
            let a = startAngle + sweep * Double(i) / Double(steps)
            let curr = SIMD2<Float>(Float(center.x + cos(a) * radius),
                                    Float(center.y + sin(a) * radius))
            emit(c, color: color); emit(prev, color: color); emit(curr, color: color)
            prev = curr
        }
    }

    // MARK: Affine matrix builders (column-major, 2D homogeneous)

    static func translation(_ tx: Float, _ ty: Float) -> matrix_float3x3 {
        matrix_float3x3(columns: (SIMD3<Float>(1, 0, 0),
                                  SIMD3<Float>(0, 1, 0),
                                  SIMD3<Float>(tx, ty, 1)))
    }
    static func rotation(_ a: Float) -> matrix_float3x3 {
        let c = cos(a), s = sin(a)
        return matrix_float3x3(columns: (SIMD3<Float>(c, s, 0),
                                         SIMD3<Float>(-s, c, 0),
                                         SIMD3<Float>(0, 0, 1)))
    }
    static func scaling(_ sx: Float, _ sy: Float) -> matrix_float3x3 {
        matrix_float3x3(columns: (SIMD3<Float>(sx, 0, 0),
                                  SIMD3<Float>(0, sy, 0),
                                  SIMD3<Float>(0, 0, 1)))
    }

    // MARK: 3D model-matrix builders (column-major, right-handed, y-up)

    static func translation3(_ t: SIMD3<Float>) -> matrix_float4x4 {
        matrix_float4x4(columns: (SIMD4<Float>(1, 0, 0, 0),
                                  SIMD4<Float>(0, 1, 0, 0),
                                  SIMD4<Float>(0, 0, 1, 0),
                                  SIMD4<Float>(t.x, t.y, t.z, 1)))
    }
    static func scaling3(_ sx: Float, _ sy: Float, _ sz: Float) -> matrix_float4x4 {
        matrix_float4x4(columns: (SIMD4<Float>(sx, 0, 0, 0),
                                  SIMD4<Float>(0, sy, 0, 0),
                                  SIMD4<Float>(0, 0, sz, 0),
                                  SIMD4<Float>(0, 0, 0, 1)))
    }
    static func rotationX(_ a: Float) -> matrix_float4x4 {
        let c = cos(a), s = sin(a)
        return matrix_float4x4(columns: (SIMD4<Float>(1, 0, 0, 0),
                                         SIMD4<Float>(0, c, s, 0),
                                         SIMD4<Float>(0, -s, c, 0),
                                         SIMD4<Float>(0, 0, 0, 1)))
    }
    static func rotationY(_ a: Float) -> matrix_float4x4 {
        let c = cos(a), s = sin(a)
        return matrix_float4x4(columns: (SIMD4<Float>(c, 0, -s, 0),
                                         SIMD4<Float>(0, 1, 0, 0),
                                         SIMD4<Float>(s, 0, c, 0),
                                         SIMD4<Float>(0, 0, 0, 1)))
    }
    static func rotationZ(_ a: Float) -> matrix_float4x4 {
        let c = cos(a), s = sin(a)
        return matrix_float4x4(columns: (SIMD4<Float>(c, s, 0, 0),
                                         SIMD4<Float>(-s, c, 0, 0),
                                         SIMD4<Float>(0, 0, 1, 0),
                                         SIMD4<Float>(0, 0, 0, 1)))
    }
    /// Rotation about a unit `axis` by `a` radians (right-handed), via a quaternion
    /// so it stays consistent with the axis-aligned builders above.
    static func rotation3(_ a: Float, axis: SIMD3<Float>) -> matrix_float4x4 {
        matrix_float4x4(simd_quatf(angle: a, axis: axis))
    }
    /// The mean of the model matrix's three basis-column lengths — the factor a
    /// scaling transform applies to a splat's world-unit size (exact for uniform
    /// scale, a sensible average otherwise; 1 for a rigid transform).
    static func averageScale(_ m: matrix_float4x4) -> Float {
        let x = simd_length(SIMD3<Float>(m.columns.0.x, m.columns.0.y, m.columns.0.z))
        let y = simd_length(SIMD3<Float>(m.columns.1.x, m.columns.1.y, m.columns.1.z))
        let z = simd_length(SIMD3<Float>(m.columns.2.x, m.columns.2.y, m.columns.2.z))
        return (x + y + z) / 3
    }
}
