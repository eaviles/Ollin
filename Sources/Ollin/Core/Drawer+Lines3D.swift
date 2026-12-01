// Drawer, lines through the 3D camera: a polyline of world points is projected
// onto the canvas, expanded there by the stroke expander every 2D stroke goes
// through (so its joins, caps, and anti-aliasing fringe are the 2D stroke's), and
// recorded with the world point each vertex was laid out around, which is what
// gives every vertex its depth when the renderer projects it again.
//
// A dash, a width or opacity profile, and a brush shape the line the way they
// shape a 2D stroke. Each is worked out on the projected line and carried back
// to the line in space: a point a fraction of the way across a projected
// segment is not the same fraction of the way along the segment in space, so
// the fraction is mapped through the two ends' clip w, and a dash's end, a
// profile's sample, and a stamp each stand at the depth of the point of the
// line they belong to.

import Foundation
import simd
import COllinShaders
import OllinExpander

extension Drawer {

    /// One point of a line in 3D on its way to the expander: where it is in the
    /// world (the model matrix applied), where the camera puts it, its color, and
    /// how far along the whole line it sits.
    private struct LinePoint {
        var world: SIMD3<Double>
        var clip: SIMD4<Double>
        var color: SIMD4<Float>
        /// The length of the line from its first point to this one, in world
        /// units. What a profile and an along-path gradient read their place
        /// from, and what a dash measured in space counts, so none of them
        /// starts over where the near plane cuts the line.
        var along: Double

        /// The point a fraction `t` of the way to `other`. Clip space is linear in
        /// the world point, so one fraction serves both, and the color and the
        /// length follow.
        func lerp(_ other: LinePoint, _ t: Double) -> LinePoint {
            LinePoint(world: world + (other.world - world) * t,
                      clip: clip + (other.clip - clip) * t,
                      color: color + (other.color - color) * Float(t),
                      along: along + (other.along - along) * t)
        }
    }

    /// A point of the line with the place the camera puts it on the canvas.
    private struct Placed {
        var point: LinePoint
        var screen: Vector2
    }

    /// What every piece of one line shares: the canvas it is projected onto, its
    /// whole length in space, and how a width in world units reads on the canvas.
    private struct LineFrame {
        var viewport: SIMD2<Float>
        /// The whole line's length in world units, its closing segment included.
        var total: Double
        var worldWidth: Bool
        /// What the model matrix scales a length by, for a width or a dash given
        /// in world units.
        var widthScale: Double
        /// Canvas points per world unit at view distance 1.
        var pointsPerUnit: Double

        func screen(of clip: SIMD4<Double>) -> Vector2 {
            Vector2((clip.x / clip.w + 1) / 2 * Double(viewport.x),
                    (1 - clip.y / clip.w) / 2 * Double(viewport.y))
        }

        /// Canvas points per world unit at `point`'s distance.
        func pointsPerUnit(at point: LinePoint) -> Double {
            pointsPerUnit / max(point.clip.w, 1e-9)
        }

        /// Where a length along the line sits on the whole line, 0 at its first
        /// point and 1 at its last. A run that crosses a closed loop's seam
        /// counts on past the whole length, and reads from the start again.
        func fraction(_ along: Double) -> Double {
            guard total > 0 else { return 0 }
            if along - total > 1e-9 * total { return (along - total) / total }
            return min(along / total, 1)
        }

        /// The point a fraction `u` of the way from `a` to `b` on the canvas.
        /// One over w is what runs evenly across the projected segment, so the
        /// fraction along the segment in space is `u·wa / (u·wa + (1 − u)·wb)`.
        func between(_ a: Placed, _ b: Placed, onScreen u: Double) -> Placed {
            let wa = a.point.clip.w, wb = b.point.clip.w
            let denominator = u * wa + (1 - u) * wb
            let t = abs(denominator) > 1e-300 ? u * wa / denominator : u
            return Placed(point: a.point.lerp(b.point, t), screen: a.screen + (b.screen - a.screen) * u)
        }

        /// The point a fraction `t` of the way from `a` to `b` in space.
        func between(_ a: Placed, _ b: Placed, inWorld t: Double) -> Placed {
            let point = a.point.lerp(b.point, t)
            return Placed(point: point, screen: screen(of: point.clip))
        }
    }

    /// A stretch of the projected line measured for walking: by its length on
    /// the canvas, or by its length in space. A dash and a brush both step along
    /// one and ask where a distance lands.
    private struct LineWalk {
        let points: [Placed]
        let closed: Bool
        let inWorld: Bool
        let frame: LineFrame
        /// The distance from the first point to each point, and on a loop to
        /// the first point again.
        let cumulative: [Double]

        init(_ points: [Placed], closed: Bool, inWorld: Bool, frame: LineFrame) {
            self.points = points
            self.closed = closed
            self.inWorld = inWorld
            self.frame = frame
            let segments = closed ? points.count : points.count - 1
            var cumulative = [Double](repeating: 0, count: max(segments, 0) + 1)
            for i in 0..<max(segments, 0) {
                let a = points[i], b = LineWalk.end(of: i, in: points, frame: frame)
                cumulative[i + 1] = cumulative[i] + (inWorld ? max(b.point.along - a.point.along, 0)
                                                             : (b.screen - a.screen).length)
            }
            self.cumulative = cumulative
        }

        var segments: Int { cumulative.count - 1 }
        var length: Double { cumulative[cumulative.count - 1] }

        /// The far end of segment `i`: the next point, or on a loop's closing
        /// segment the first point again, a whole lap along.
        static func end(of i: Int, in points: [Placed], frame: LineFrame) -> Placed {
            if i + 1 < points.count { return points[i + 1] }
            var first = points[0]
            first.point.along += frame.total
            return first
        }

        func end(of i: Int) -> Placed { LineWalk.end(of: i, in: points, frame: frame) }

        /// The point a distance `s` along the walk, and the direction on the
        /// canvas of the segment it is on.
        func place(_ s: Double) -> (placed: Placed, direction: Vector2) {
            // The first segment whose far end lies past `s`, or the last one:
            // found by halving, since a brush asks once for every stamp.
            var low = 0, high = segments - 1
            while low < high {
                let middle = (low + high) / 2
                if cumulative[middle + 1] <= s { low = middle + 1 } else { high = middle }
            }
            let i = low
            let a = points[i], b = end(of: i)
            let span = cumulative[i + 1] - cumulative[i]
            let u = span > 0 ? min(max((s - cumulative[i]) / span, 0), 1) : 0
            let delta = b.screen - a.screen
            let length = delta.length
            let direction = length > 1e-9 ? delta / length : Vector2(1, 0)
            return (inWorld ? frame.between(a, b, inWorld: u) : frame.between(a, b, onScreen: u), direction)
        }
    }

    /// One stamp of a brush on a line in space: the point of the line it stands
    /// at, whose depth it takes, and where it lands on the canvas.
    private struct LineStamp {
        var anchor: LinePoint
        var anchorScreen: Vector2
        var center: Vector2
        var size: Double
        var angle: Double
        var color: SIMD4<Float>
    }

    /// Every line vertex recorded this frame, core and fringe: the length of
    /// the buffer they upload into.
    var lineVertexCount: Int { lineCoreVertices.count + lineFringeVertices.count }

    /// How far inside the near plane a cut is placed, as a share of the cut
    /// point's clip w, so the cut end never lands on the plane the rasterizer
    /// clips at.
    private static let nearMargin = 1e-6

    /// The longest piece of a projected segment a profile is sampled over, in
    /// canvas points: the 2D stroke's own step.
    private static let lineProfileStep = 12.0

    /// Stroke `points` through the active camera: a polyline, or a closed loop
    /// with `closed`. `colors`, when it has one color per point, colors the line
    /// point by point and replaces the stroke paint; otherwise the stroke paint
    /// colors it. `canvas` is the canvas size in points, the viewport the main
    /// pass projects into (a layer projects into its own size instead).
    func drawPolyline3D(_ points: [Vector3], colors: [Color]? = nil, closed: Bool,
                        canvas: SIMD2<Float>) {
        guard points.count >= 2, let stroke = strokePaint, strokeWidth > 0 else { return }
        if isRecordingBatch {
            noteBatchRecording("lines with 3D points inside makeBatch { } are not recorded (a recording has no camera to project them through); draw them where the batch is drawn.")
            return
        }
        guard let camera = camera3D else {
            noteOnce("drawLine and drawPolyline with 3D points draw through the 3D camera, and this frame has none yet; set one with camera(_:), perspective, or ortho before drawing them.")
            return
        }
        if let spatialRecorder { spatialRecorder.skip("a line with 3D points"); return }
        var perPoint = colors
        if let given = colors, given.count != points.count {
            noteOnce("drawPolyline(_:colors:) takes one color per point (got \(given.count) for \(points.count) points); drawing the line in the stroke color.")
            perPoint = nil
        }
        if strokeMediumShape != nil {
            noteOnce("strokeMedium(_:) shades the ribbon of a 2D stroke; a line with 3D points draws without it.")
        }

        let viewport = currentTarget.map { SIMD2<Float>(Float($0.width), Float($0.height)) } ?? canvas
        guard viewport.x > 0, viewport.y > 0 else { return }
        let aspect = Double(viewport.x / viewport.y)
        let projection = camera.projectionMatrix(aspect: aspect)
        let viewProjection = SIMD4x4(projection * camera.viewMatrix)

        // The paint for each point, read where the point lands on the canvas, or
        // by its distance along the line for an along-path gradient. A line in
        // space has its own pipeline, which a shader paint does not reach.
        var linePaint = stroke
        if case .shader = stroke {
            noteOnce("a line with 3D points takes a color or a gradient; a shader stroke draws it white.")
            linePaint = .color(.white)
        }
        let paint = perPoint == nil ? vertexPaint(linePaint, anchor: Vector2(Double(viewport.x) / 2,
                                                                             Double(viewport.y) / 2)) : nil
        let model = modelMatrix
        let identity = modelIsIdentity
        var line: [LinePoint] = []
        line.reserveCapacity(points.count)
        var travelled = 0.0
        for (k, p) in points.enumerated() {
            let w = identity ? p : model.transforming(p)
            let world = SIMD3<Double>(w.x, w.y, w.z)
            let clip = viewProjection * SIMD4<Double>(world, 1)
            if k > 0 { travelled = travelled + simd_length(world - line[k - 1].world) }
            line.append(LinePoint(world: world, clip: clip, color: perPoint?[k].simd4 ?? .zero,
                                  along: travelled))
        }
        var total = travelled
        if closed { total += simd_length(line[0].world - line[line.count - 1].world) }

        // Cut what lies behind the near plane away, which can split the line into
        // several runs. A closed loop that crosses the plane is opened at a point
        // behind it first, so its pieces come out in order with nothing to rejoin.
        let runs = Drawer.nearClipped(line, closed: closed, total: total)

        let worldWidth = strokeUnitsMode == .world
        let frame = LineFrame(
            viewport: viewport, total: total, worldWidth: worldWidth,
            widthScale: identity ? 1 : Double(Drawer.averageScale(model)),
            // Canvas points per world unit at view distance 1, read off the
            // projection's vertical scale (the horizontal one agrees once the
            // aspect is divided out).
            pointsPerUnit: Double(projection.columns.1.y) * Double(viewport.y) / 2)

        let dash = strokeDashPattern.flatMap { $0.isSolid ? nil : $0 }
        var brush = strokeBrushShape
        if case .image = brush?.tip {
            noteOnce("a brush with a picture for its tip is not carried onto a line with 3D points; its stamps draw as discs.")
            brush?.tip = .circle
        }
        // A profile is read at each point of the path, so long segments are
        // split first, the way the 2D stroke splits them.
        let sampled = !strokeProfileShape.isUniform || !strokeOpacityShape.isUniform
        var stamps: [LineStamp] = []

        for run in runs {
            var placed: [Placed] = []
            placed.reserveCapacity(run.points.count)
            for point in run.points {
                let s = frame.screen(of: point.clip)
                // Two points the camera stacks on one spot leave a segment with no
                // direction on the canvas; the expander wants it gone.
                if let last = placed.last, (s - last.screen).length <= 1e-9 { continue }
                placed.append(Placed(point: point, screen: s))
            }
            var isClosed = run.closed
            if isClosed, placed.count > 1, (placed[0].screen - placed[placed.count - 1].screen).length <= 1e-9 {
                placed.removeLast()
            }
            if placed.count < 2 { continue }
            if placed.count < 3 { isClosed = false }

            // A dash cuts the run into pieces first. Each piece expands on its
            // own, with the caps at its ends, and its points keep their place on
            // the whole line, so a profile or a gradient runs on across the gaps.
            let pieces = dash.flatMap { dashed(placed, closed: isClosed, dash: $0, frame: frame) }
                ?? [(placed, isClosed)]
            for piece in pieces {
                if let brush {
                    stamps.append(contentsOf: lineStamps(along: piece.points, closed: piece.closed,
                                                         brush: brush, paint: paint, frame: frame))
                    continue
                }
                var pts = piece.points
                var pieceClosed = piece.closed
                if dash != nil {
                    // A cut can land within a hair of a point of the path.
                    pts = Drawer.withoutRepeats(pts)
                    if pts.count < 2 { continue }
                    if pts.count < 3 { pieceClosed = false }
                }
                if sampled {
                    pts = Drawer.subdivided(pts, closed: pieceClosed, frame: frame)
                }
                let halfWidths = lineHalfWidths(pts, closed: pieceClosed, frame: frame)
                var cols = pts.map(\.point.color)
                if let paint {
                    for i in pts.indices {
                        cols[i] = paint.color(at: pts[i].screen, pathT: frame.fraction(pts[i].point.along))
                    }
                }
                if !strokeOpacityShape.isUniform {
                    for i in pts.indices {
                        cols[i].w *= Float(max(strokeOpacityShape(frame.fraction(pts[i].point.along)), 0))
                    }
                }
                if svgRecorder != nil {
                    recordProjectedLine(pts.map(\.screen), closed: pieceClosed,
                                        weights: lineHalfWidths(pts, closed: pieceClosed, frame: frame,
                                                                profiled: false),
                                        fractions: pts.map { frame.fraction($0.point.along) })
                    continue
                }
                let join: StrokeExpanderJoin
                switch strokeJoinStyle {
                case .miter: join = .miter
                case .bevel: join = .bevel
                case .round: join = .round
                }
                let cap: StrokeExpanderCap
                switch strokeCapStyle {
                case .butt: cap = .butt
                case .square: cap = .square
                case .round: cap = .round
                }
                let screen = pts.map(\.screen)
                appendLine3D(screen: screen,
                             anchors: pts.map { SIMD4<Float>(Float($0.point.world.x), Float($0.point.world.y),
                                                             Float($0.point.world.z), 1) },
                             origins: screen.map { SIMD2<Float>(Float($0.x), Float($0.y)) },
                             colors: cols, halfWidths: halfWidths, closed: pieceClosed, join: join, cap: cap)
            }
        }
        if let brush, !stamps.isEmpty {
            appendLineStamps(stamps, brush: brush)
        }
    }

    /// The half-width of the line at each point of a piece, in canvas points:
    /// the weight as its unit reads it there, times the width profile where the
    /// point sits on the whole line. A nib's direction is the line's on the
    /// canvas, the mean of the two segments that meet at the point.
    /// `profiled: false` leaves the profile out: the weight alone.
    private func lineHalfWidths(_ pts: [Placed], closed: Bool, frame: LineFrame,
                                profiled: Bool = true) -> [Double] {
        let n = pts.count
        let widthScale = frame.widthScale, pointsPerUnit = frame.pointsPerUnit
        return (0..<n).map { i in
            let point = pts[i].point
            let base = frame.worldWidth ? strokeWidth / 2 * widthScale * pointsPerUnit / max(point.clip.w, 1e-9)
                                        : strokeWidth / 2
            guard profiled, !strokeProfileShape.isUniform else { return base }
            let previous = i == 0 ? (closed ? n - 1 : 0) : i - 1
            let next = i == n - 1 ? (closed ? 0 : n - 1) : i + 1
            let delta = pts[next].screen - pts[previous].screen
            let length = delta.length
            let direction = length > 1e-9 ? delta / length : Vector2(1, 0)
            return base * strokeProfileShape(frame.fraction(point.along), direction: direction)
        }
    }

    /// `pts` with every segment longer than a profile's step on the canvas split
    /// into even pieces there, each new point carried back to the line in space.
    private static func subdivided(_ pts: [Placed], closed: Bool, frame: LineFrame) -> [Placed] {
        guard pts.count >= 2 else { return pts }
        var out: [Placed] = []
        out.reserveCapacity(pts.count)
        let segments = closed ? pts.count : pts.count - 1
        for i in 0..<segments {
            let a = pts[i], b = LineWalk.end(of: i, in: pts, frame: frame)
            out.append(a)
            let pieces = Int(((b.screen - a.screen).length / lineProfileStep).rounded(.up))
            if pieces > 1 {
                for k in 1..<pieces {
                    out.append(frame.between(a, b, onScreen: Double(k) / Double(pieces)))
                }
            }
        }
        if !closed { out.append(pts[pts.count - 1]) }
        return out
    }

    /// `pts` with a point that lands on the one before it on the canvas dropped.
    private static func withoutRepeats(_ pts: [Placed]) -> [Placed] {
        var out: [Placed] = []
        out.reserveCapacity(pts.count)
        for p in pts where (out.last.map { ($0.screen - p.screen).length > 1e-9 } ?? true) { out.append(p) }
        return out
    }

    /// The pieces the dash leaves of one projected run, or `nil` when it leaves
    /// the run whole. The pattern is counted along the canvas, in canvas points,
    /// or along the line in space, in world units the model matrix scales, as
    /// `strokeDash(_:in:)` asked. Counted in space it starts at the line's first
    /// point wherever the near plane lets this run begin, so the dashes hold
    /// their places on the line as it crosses the plane.
    private func dashed(_ pts: [Placed], closed: Bool, dash: StrokeDash,
                        frame: LineFrame) -> [(points: [Placed], closed: Bool)]? {
        let inWorld = strokeDashUnitsMode == .world
        let walk = LineWalk(pts, closed: closed, inWorld: inWorld, frame: frame)
        let length = walk.length
        guard length > 0, length.isFinite else { return nil }
        let pattern = inWorld
            ? StrokeDash(dash.lengths.map { $0 * frame.widthScale },
                         phase: dash.phase * frame.widthScale - pts[0].point.along)
            : dash
        if pattern.dashCount(along: length) > Drawer.maxDashesPerPath {
            noteOnce("strokeDash(_:) would cut more than \(Drawer.maxDashesPerPath) dashes along one line with 3D points; the line draws whole.")
            return nil
        }
        let n = pts.count
        let segments = walk.segments
        let cumulative = walk.cumulative
        let spans = pattern.spans(along: length, closed: closed)
        var pieces: [[Placed]] = []
        pieces.reserveCapacity(spans.count)
        for span in spans {
            let start = walk.place(span.from)
            var piece = [start.placed]
            var i = 0
            while i < segments && cumulative[i + 1] <= span.from { i += 1 }
            i += 1
            while i < segments + (closed ? 0 : 1) && cumulative[i] < span.to - 1e-9 {
                piece.append(pts[i % n])
                i += 1
            }
            if span.to - span.from > 1e-9 {
                piece.append(walk.place(span.to).placed)
            } else {
                // A zero-length dash still needs a direction for its caps: the
                // same point of the line, a hair along on the canvas.
                var end = start.placed
                end.screen = end.screen + start.direction * 1e-3
                piece.append(end)
            }
            pieces.append(piece)
        }
        if closed, let first = spans.first, let last = spans.last,
           first.from / length <= 1e-12, last.to / length >= 1 - 1e-12 {
            // One dash that covers the whole loop: the run is whole.
            if pieces.count == 1 { return nil }
            // The dash across the seam: the last piece continues into the first.
            var merged = pieces[pieces.count - 1]
            merged.append(contentsOf: pieces[0].dropFirst())
            pieces.removeLast()
            pieces.removeFirst()
            pieces.append(merged)
        }
        return pieces.map { ($0, false) }
    }

    /// The brush's stamps along one piece of the projected line. A weight in
    /// canvas points lays them along the line as the camera shows it, the 2D
    /// brush on the projection. A weight in world units lays them along the line
    /// in space, each a fraction of its own size from the last, so they hold
    /// their places on the line while the camera moves and crowd as it recedes.
    private func lineStamps(along pts: [Placed], closed: Bool, brush: Brush,
                            paint: VertexPaint?, frame: LineFrame) -> [LineStamp] {
        let profile = strokeProfileShape, fade = strokeOpacityShape
        let walk = LineWalk(pts, closed: closed, inWorld: frame.worldWidth, frame: frame)
        let length = walk.length
        guard length > 0, length.isFinite else { return [] }
        /// Where a fraction of this piece sits on the whole line.
        func whole(_ f: Double) -> Double {
            frame.fraction(walk.place(min(max(f, 0), 1) * length).placed.point.along)
        }
        func color(_ at: Placed, _ center: Vector2, _ opacity: Double) -> SIMD4<Float> {
            var c = paint?.color(at: center, pathT: frame.fraction(at.point.along)) ?? at.point.color
            c.w *= Float(opacity)
            return c
        }
        let opacity: (Double) -> Double = { f in fade.isUniform ? 1 : max(fade(whole(f)), 0) }

        if !frame.worldWidth {
            let laid = Brush.stamps(
                along: pts.map(\.screen), closed: closed, brush: brush,
                width: { f in profile.isUniform ? self.strokeWidth : self.strokeWidth * max(profile(whole(f)), 0) },
                opacity: opacity)
            return laid.map { stamp in
                let at = walk.place(stamp.t * length).placed
                return LineStamp(anchor: at.point, anchorScreen: at.screen, center: stamp.center,
                                 size: stamp.size, angle: stamp.angle,
                                 color: color(at, stamp.center, stamp.opacity))
            }
        }

        // Along the line in space the stamps are laid on a straight line as long
        // as the piece, and each is then carried to its point of the line. The
        // straight line is measured in hundredths of the weight, so the sizes
        // the brush steps by are the ones it steps by on a 2D stroke a hundred
        // points wide, whatever the scene's units are.
        let nominal = strokeWidth * frame.widthScale
        guard nominal > 0 else { return [] }
        let scale = 100 / nominal
        let laid = Brush.stamps(
            along: [Vector2(0, 0), Vector2(length * scale, 0)], closed: false, brush: brush,
            width: { f in profile.isUniform ? 100 : 100 * max(profile(whole(f)), 0) },
            opacity: opacity)
        return laid.map { stamp in
            let (at, direction) = walk.place(min(max(stamp.center.x / scale, 0), length))
            let onCanvas = frame.pointsPerUnit(at: at.point)
            let across = Vector2(-direction.y, direction.x)
            let center = at.screen + across * (stamp.center.y / scale * onCanvas)
            var angle = stamp.angle
            if case .followPath = brush.angle { angle += atan2(direction.y, direction.x) }
            return LineStamp(anchor: at.point, anchorScreen: at.screen, center: center,
                             size: stamp.size / scale * onCanvas, angle: angle,
                             color: color(at, center, stamp.opacity))
        }
    }

    /// Record a line's stamps, the farthest first. Each is laid out on the canvas
    /// around the point of the line it stands at and takes that point's depth
    /// across its whole face, so a solid hides the stamps behind it, the stamps
    /// hide what lies behind them, and where the line passes in front of itself
    /// the nearer stamps are the ones on top. Stamps at one depth lie in the
    /// order of the path, as a 2D brush lays them.
    private func appendLineStamps(_ stamps: [LineStamp], brush: Brush) {
        func depth(_ stamp: LineStamp) -> Double { stamp.anchor.clip.z / max(stamp.anchor.clip.w, 1e-9) }
        let order = stamps.indices.sorted { a, b in
            let da = depth(stamps[a]), db = depth(stamps[b])
            return da != db ? da > db : a < b
        }
        if svgRecorder != nil {
            recordProjectedStamps(order.map { stamps[$0] }, brush: brush)
            return
        }

        // A shape for a tip is triangulated once, in a frame where its longest
        // side is one unit and its middle is the origin, and placed per stamp.
        var tip: [Vector2] = []
        if case .shape(let shape) = brush.tip {
            var lo = Vector2(.infinity, .infinity), hi = Vector2(-.infinity, -.infinity)
            for contour in shape.contours {
                for p in contour.points {
                    lo = Vector2(min(lo.x, p.x), min(lo.y, p.y))
                    hi = Vector2(max(hi.x, p.x), max(hi.y, p.y))
                }
            }
            let extent = max(hi.x - lo.x, hi.y - lo.y)
            guard extent.isFinite, extent > 1e-9 else { return }
            let pivot = (lo + hi) / 2
            tip = shape.triangulatedFill().map { ($0 - pivot) / extent }
        }

        var spokes: [Int: [SIMD2<Float>]] = [:]
        for k in order {
            let stamp = stamps[k]
            // The w of 2 marks a stamp: its whole face is pulled toward the eye
            // as one, so stamps at one depth pass each other in the order drawn.
            let anchor = SIMD4<Float>(Float(stamp.anchor.world.x), Float(stamp.anchor.world.y),
                                      Float(stamp.anchor.world.z), 2)
            let origin = SIMD2<Float>(Float(stamp.anchorScreen.x), Float(stamp.anchorScreen.y))
            let half = stamp.size / 2
            switch brush.tip {
            case .circle, .image:
                appendDisc(center: stamp.center, radius: half, anchor: anchor, origin: origin,
                           color: stamp.color, spokes: &spokes)
            case .square:
                let along = Vector2(cos(stamp.angle), sin(stamp.angle)) * half
                appendLine3D(screen: [stamp.center - along, stamp.center + along],
                             anchors: [anchor, anchor], origins: [origin, origin],
                             colors: [stamp.color, stamp.color], halfWidths: [half, half],
                             closed: false, join: .miter, cap: .butt)
            case .shape:
                let c = cos(stamp.angle) * stamp.size, s = sin(stamp.angle) * stamp.size
                let index = openLineBatch()
                for p in tip {
                    let at = stamp.center + Vector2(p.x * c - p.y * s, p.x * s + p.y * c)
                    // Wholly covered: a fill has no fringe of its own, and its
                    // edge is the multisample mask's, as a 2D fill's is.
                    lineCoreVertices.append(OllinLineVertex(
                        position: anchor,
                        offset: SIMD2<Float>(Float(at.x), Float(at.y)) - origin,
                        coverage: 8, far: 8, color: stamp.color))
                }
                batches[index].lineCoreCount += tip.count
            }
        }
    }

    /// One round stamp: the two round caps of a dash of no length, laid out
    /// directly. A fan from the center to the ring where the solid core ends,
    /// which joins the core and writes depth, and a band from there to the rim,
    /// a fringe and a half past the edge, over which the coverage runs down
    /// through one half on the edge itself, as it does around a round cap.
    /// `spokes` keeps the directions for each count of wedges already used.
    private func appendDisc(center: Vector2, radius: Double, anchor: SIMD4<Float>, origin: SIMD2<Float>,
                            color: SIMD4<Float>, spokes: inout [Int: [SIMD2<Float>]]) {
        let fringe = 1.0, pad = 1.0
        let body = max(radius, fringe / 2)
        let thin = max(radius, 0) / body
        let coreRadius = Float(body - fringe / 2), outer = body + fringe / 2
        let rimRadius = Float(outer + pad)
        let centerCoverage = Float(outer / fringe * thin), coreCoverage = Float(thin)
        let rimCoverage = Float(-pad / fringe * thin), far = Float(-thin)
        // The round cap's own count for half a turn, twice.
        let wedges = 2 * max(4, Int(outer.rounded()))
        if spokes[wedges] == nil {
            spokes[wedges] = (0 ... wedges).map { i in
                let angle = 2 * Double.pi * Double(i) / Double(wedges)
                return SIMD2<Float>(Float(cos(angle)), Float(sin(angle)))
            }
        }
        let directions = spokes[wedges]!
        let middle = SIMD2<Float>(Float(center.x), Float(center.y)) - origin
        let index = openLineBatch()
        func vertex(_ offset: SIMD2<Float>, _ coverage: Float) -> OllinLineVertex {
            OllinLineVertex(position: anchor, offset: offset, coverage: coverage, far: far, color: color)
        }
        let hub = vertex(middle, centerCoverage)
        let solid = coreCoverage >= 1 && centerCoverage >= 1
        for i in 0 ..< wedges {
            let a = directions[i], b = directions[i + 1]
            let inA = vertex(middle + a * coreRadius, coreCoverage), inB = vertex(middle + b * coreRadius, coreCoverage)
            let outA = vertex(middle + a * rimRadius, rimCoverage), outB = vertex(middle + b * rimRadius, rimCoverage)
            if solid {
                lineCoreVertices.append(hub); lineCoreVertices.append(inA); lineCoreVertices.append(inB)
            } else {
                lineFringeVertices.append(hub); lineFringeVertices.append(inA); lineFringeVertices.append(inB)
            }
            lineFringeVertices.append(inA); lineFringeVertices.append(outA); lineFringeVertices.append(outB)
            lineFringeVertices.append(inA); lineFringeVertices.append(outB); lineFringeVertices.append(inB)
        }
        batches[index].lineCoreCount += solid ? wedges * 3 : 0
        batches[index].lineFringeCount += wedges * 6 + (solid ? 0 : wedges * 3)
    }

    /// A line's stamps into the vector export, each the shape the 2D brush
    /// would draw at the place the camera put it, the farthest first. A file has
    /// no depth, so nothing but the stamps in front hides one.
    private func recordProjectedStamps(_ stamps: [LineStamp], brush: Brush) {
        let saved = (transform, transformIsIdentity)
        defer { (transform, transformIsIdentity) = saved }
        transform = matrix_identity_float3x3
        transformIsIdentity = true
        for stamp in stamps {
            let c = stamp.color
            let color = Color(red: Double(c.x), green: Double(c.y), blue: Double(c.z), alpha: Double(c.w))
            drawStamps([Brush.Stamp(center: stamp.center, size: stamp.size, angle: stamp.angle,
                                    opacity: 1, t: 0)],
                       brush: brush, paint: .color(color))
        }
    }

    /// A projected piece into the vector export, as the 2D polyline the camera
    /// made of it: a file has no depth, so nothing hides it, and one weight, so a
    /// line measured in world units takes the mean of its projected widths, which
    /// a width profile then shapes where each point sits on the whole line. The
    /// 2D transform, the dash (already cut), and the brush are held off for the
    /// record, so the file draws what the screen does. `weights` are the
    /// half-widths before the profile.
    private func recordProjectedLine(_ screen: [Vector2], closed: Bool, weights: [Double],
                                     fractions: [Double]) {
        guard let stroke = strokePaint else { return }
        let saved = (transform, transformIsIdentity, strokeWidth, strokeDashPattern, strokeBrushShape)
        defer {
            (transform, transformIsIdentity, strokeWidth, strokeDashPattern, strokeBrushShape) = saved
        }
        transform = matrix_identity_float3x3
        transformIsIdentity = true
        strokeWidth = 2 * weights.reduce(0, +) / Double(weights.count)
        strokeDashPattern = nil
        strokeBrushShape = nil
        svgRecordStroke(screen, closed: closed, fractions: fractions, stroke: stroke)
    }

    /// The line batch new vertices join: the open one, or a fresh one that
    /// starts where the recorded vertices end.
    private func openLineBatch() -> Int {
        currentTarget?.needsDepth = true   // 3D in a target → that pass carries depth
        let before = batches.count
        ensureBatch(.lines3D)
        if batches.last?.kind != .lines3D {
            // A batch kind that opened without telling `ensureBatch`: start fresh.
            currentKind = nil
            ensureBatch(.lines3D)
        }
        let index = batches.count - 1
        if batches.count > before {
            batches[index].lineCoreStart = lineCoreVertices.count
            batches[index].lineFringeStart = lineFringeVertices.count
        }
        return index
    }

    /// Expand one polyline on the canvas and record its triangles. Each vertex
    /// holds the world point of the path point it was laid out around
    /// (`anchors`) and its offset on the canvas from where the camera puts that
    /// point (`origins`), which for a line is the path point itself. A triangle
    /// whose three corners are fully covered joins the core, which writes depth;
    /// the rest join the fringe, which only tests it.
    private func appendLine3D(screen: [Vector2], anchors: [SIMD4<Float>], origins: [SIMD2<Float>],
                              colors: [SIMD4<Float>], halfWidths: [Double], closed: Bool,
                              join: StrokeExpanderJoin, cap: StrokeExpanderCap) {
        let index = openLineBatch()
        var triangle: [OllinLineVertex] = []
        triangle.reserveCapacity(3)
        var coreAdded = 0, fringeAdded = 0
        StrokeExpander.expand(screen.map { Point2D($0.x, $0.y) }, closed: closed,
                              halfWidths: halfWidths, colors: colors, fringe: 1, ctmScale: 1,
                              join: join, cap: cap) { vertex, source in
            triangle.append(OllinLineVertex(position: anchors[source],
                                            offset: vertex.position - origins[source],
                                            coverage: vertex.coverage, far: vertex.far,
                                            color: vertex.color))
            guard triangle.count == 3 else { return }
            if triangle.allSatisfy({ $0.coverage >= 1 }) {
                lineCoreVertices.append(contentsOf: triangle)
                coreAdded += 3
            } else {
                lineFringeVertices.append(contentsOf: triangle)
                fringeAdded += 3
            }
            triangle.removeAll(keepingCapacity: true)
        }
        batches[index].lineCoreCount += coreAdded
        batches[index].lineFringeCount += fringeAdded
    }

    /// `line` with everything behind the camera's near plane cut away, as runs
    /// in order. Clip space is linear along a segment, so a crossing is found by
    /// the fraction where clip z reaches the plane (Metal's depth runs 0 at the
    /// near plane to 1 at the far one, in units of w). A loop opened at a point
    /// behind the plane counts its lengths on past the seam, a whole lap added,
    /// so they keep rising along every run.
    private static func nearClipped(_ line: [LinePoint], closed: Bool,
                                    total: Double) -> [(points: [LinePoint], closed: Bool)] {
        func inside(_ p: LinePoint) -> Double { p.clip.z - nearMargin * abs(p.clip.w) }
        guard line.contains(where: { inside($0) < 0 }) else { return [(line, closed)] }
        var path = line
        if closed, let behind = line.firstIndex(where: { inside($0) < 0 }) {
            // Start at a point behind the plane and walk the whole loop back to it.
            path = Array(line[behind...]) + line[...behind].map { point in
                var lapped = point
                lapped.along += total
                return lapped
            }
        }
        var runs: [(points: [LinePoint], closed: Bool)] = []
        var current: [LinePoint] = []
        if inside(path[0]) >= 0 { current.append(path[0]) }
        for i in 1..<path.count {
            let a = path[i - 1], b = path[i]
            let fa = inside(a), fb = inside(b)
            if fa >= 0, fb >= 0 {
                current.append(b)
            } else if fa >= 0 {
                current.append(a.lerp(b, fa / (fa - fb)))
                runs.append((current, false))
                current = []
            } else if fb >= 0 {
                current = [a.lerp(b, fa / (fa - fb)), b]
            }
        }
        if current.count >= 2 { runs.append((current, false)) }
        return runs.filter { $0.points.count >= 2 }
    }
}

/// A double-precision copy of a camera matrix, so a point far from the origin
/// projects without the error single precision would add to its offset.
private struct SIMD4x4 {
    var columns: (SIMD4<Double>, SIMD4<Double>, SIMD4<Double>, SIMD4<Double>)
    init(_ m: simd_float4x4) {
        columns = (SIMD4<Double>(m.columns.0), SIMD4<Double>(m.columns.1),
                   SIMD4<Double>(m.columns.2), SIMD4<Double>(m.columns.3))
    }
    static func * (m: SIMD4x4, v: SIMD4<Double>) -> SIMD4<Double> {
        m.columns.0 * v.x + m.columns.1 * v.y + m.columns.2 * v.z + m.columns.3 * v.w
    }
}

extension Drawer {

    /// The axis colors, the hues the live window's ground grid marks its axes in.
    static let axisColors: [Color] = [Color(red: 0.80, green: 0.30, blue: 0.32),
                                      Color(red: 0.38, green: 0.70, blue: 0.34),
                                      Color(red: 0.30, green: 0.50, blue: 0.85)]

    /// The three axes from the model origin, each `length` long in its own color.
    func drawAxes(length: Double, canvas: SIMD2<Float>) {
        let ends = [Vector3(length, 0, 0), Vector3(0, length, 0), Vector3(0, 0, length)]
        for (end, color) in zip(ends, Drawer.axisColors) {
            drawPolyline3D([.zero, end], colors: [color, color], closed: false, canvas: canvas)
        }
    }

    /// A grid of `divisions` cells a side, `size` across, on the plane y = 0
    /// around the model origin: `divisions + 1` lines each way.
    func drawGrid(size: Double, divisions: Int, canvas: SIMD2<Float>) {
        guard divisions > 0, size > 0 else { return }
        let half = size / 2
        for i in 0...divisions {
            let t = -half + size * Double(i) / Double(divisions)
            drawPolyline3D([Vector3(t, 0, -half), Vector3(t, 0, half)], closed: false, canvas: canvas)
            drawPolyline3D([Vector3(-half, 0, t), Vector3(half, 0, t)], closed: false, canvas: canvas)
        }
    }
}
