import Foundation
import simd

// SVG export: a vector sink that sits beside the raster exporter. A frame's draw
// calls are recorded as semantic geometry (not tessellated triangles or SDF
// instances) and serialized to an SVG document, so a sketch can drive a pen
// plotter or feed any vector pipeline. It records on the CPU and needs no GPU.
//
// The recording happens at the `Drawer` draw-call boundary (see `svgRecord` in
// Drawer.swift), where the user-space geometry still exists; this file holds the
// recorded model, the shared record-a-frame driver, the SVG serializer, and the
// SVG `OllinApp` entry points. The PDF exporter (PDFExport.swift) replays the
// same recorded commands, so the two vector outputs can't drift apart.

// MARK: - Recorded model

/// The drawing state captured alongside each recorded command. A primitive's
/// fill/stroke is resolved at record time, so the serializer needs no access to
/// the live `Drawer` state. Paints carry gradients through: linear and radial
/// serialize as native SVG gradient defs; along-path strokes are approximated
/// as short solid runs before serialization (see `approximateAlongPaths`).
struct SVGStyle {
    var fill: Paint?
    var stroke: Paint?        // already nil when there's no visible stroke
    var strokeWidth: Double
    var join: StrokeJoin
    var cap: StrokeCap
    /// How the primitive combines with what is under it. A file carries the
    /// modes its format has a name for; the rest are written plain and named
    /// in a note (see `BlendMode.svgName`).
    var blend: BlendMode = .normal
}

extension BlendMode {
    /// The `mix-blend-mode` an SVG reader composites this mode with, or `nil`
    /// where the format has none. A reader blends encoded values where the
    /// canvas blends light, so a mid-tone overlap reads a little differently;
    /// full and empty channels agree.
    var svgName: String? {
        switch self {
        case .normal: "normal"
        case .add: "plus-lighter"
        case .multiply: "multiply"
        case .screen: "screen"
        case .lightest: "lighten"
        case .darkest: "darken"
        case .subtract: nil
        }
    }

    /// The name a note about a dropped mode calls it by: the call a sketch wrote.
    var callName: String {
        switch self {
        case .normal: "blendMode(.normal)"
        case .add: "blendMode(.add)"
        case .subtract: "blendMode(.subtract)"
        case .multiply: "blendMode(.multiply)"
        case .screen: "blendMode(.screen)"
        case .lightest: "blendMode(.lightest)"
        case .darkest: "blendMode(.darkest)"
        }
    }
}

/// One vector primitive, in user space (before the CTM). The serializer maps each
/// case to an SVG element; the matching CTM is written alongside as a `transform`.
enum SVGGeometry {
    case ellipse(center: Vector2, radiusX: Double, radiusY: Double)   // circle when the radii match
    case rect(corner: Vector2, width: Double, height: Double, cornerRadii: CornerRadii)
    case line(Vector2, Vector2)                             // stroke-only
    case quad(start: Vector2, control: Vector2, end: Vector2)  // stroke-only
    case polyline([Vector2])                               // open, stroke-only
    case polygon([Vector2])                                // closed
    case path(Shape)                                       // contours + winding

    /// The geometry as flattened polylines to walk along, or `nil` when there is no
    /// path to follow (the analytic ellipse and rect outlines, which the renderer
    /// draws from their own signed-distance field rather than by expanding a path).
    var strokePaths: [(points: [Vector2], closed: Bool)]? {
        switch self {
        case let .line(a, b):
            return [([a, b], false)]
        case let .quad(start, control, end):
            let n = 24
            return [((0...n).map { k in
                let t = Double(k) / Double(n), u = 1 - t
                return start * (u * u) + control * (2 * u * t) + end * (t * t)
            }, false)]
        case let .polyline(points):
            return [(points, false)]
        case let .polygon(points):
            return [(points, true)]
        case let .path(shape):
            return shape.contours.map { ($0.points, $0.isClosed) }
        case .ellipse, .rect:
            return nil
        }
    }
}

/// A recorded primitive: its geometry, the resolved style, and the CTM in force.
struct RecordedSVG {
    var geometry: SVGGeometry
    var style: SVGStyle
    var transform: simd_float3x3
}

/// One recorded event: a drawn primitive, a clip-region boundary (`withClip`),
/// or the boundary of a group composited as one (a layer drawn back see-through
/// or under a blend mode). Clip pushes/pops serialize as native `<clipPath>` defs
/// referenced by nested `<g clip-path=…>` groups, so the vector output clips
/// exactly like the render; a group is a `<g>` with its opacity and blend.
enum SVGCommand {
    case draw(RecordedSVG)
    case clipPush(shape: Shape, transform: simd_float3x3)
    case clipPop
    case groupPush(opacity: Double, blend: BlendMode)
    case groupPop
    /// A layer drawn onto the surface being recorded. It stands for whatever
    /// the frame draws into that layer, before this call or after it, so it is
    /// replaced by the layer's own commands once the frame's draw has ended
    /// (`resolvedLayers`) and never reaches a serializer.
    case layer(VectorLayerDraw)
}

/// One `drawImage` of a layer, as the vector record keeps it until the frame
/// has ended: which layer, where its own coordinates land on the surface, the
/// rectangle of the surface it shows through, and how it is composited.
struct VectorLayerDraw {
    var layer: ObjectIdentifier
    /// Layer space to the recording surface's device space.
    var placement: simd_float3x3
    /// The rectangle the picture was drawn into, with the CTM it was drawn
    /// under, or `nil` when it is the whole page and nothing needs cutting.
    var window: (shape: Shape, transform: simd_float3x3)?
    var opacity: Double
    var blend: BlendMode
}

/// What one frame drew into one layer, for a vector export.
struct VectorLayer {
    var target: RenderTarget
    var commands: [SVGCommand] = []
}

/// Accumulates the recorded primitives for one frame. Held by the `Drawer` while
/// an SVG export is in flight (`Drawer.svgRecorder`).
final class SVGRecorder {
    var commands: [SVGCommand] = []
    /// The commands a `withOverlay` block recorded, written after `commands` so
    /// the overlay sits over everything in the document as it does on the canvas.
    var overlayCommands: [SVGCommand] = []
    /// `drawImage` calls dropped from the vector output (raster has no place in an
    /// SVG/plotter file); surfaced as a comment so the omission is visible.
    var skippedImages = 0
    /// The clip regions open on this surface, outermost first, so a wipe can
    /// put them back: what is drawn after a `background` inside a `withClip`
    /// block is still clipped.
    private var openClips: [(shape: Shape, transform: simd_float3x3)] = []
    /// The recorder this one's commands will join, when it holds an overlay
    /// block's: a wipe of the canvas reaches it too.
    var outer: SVGRecorder?

    func pushClip(_ shape: Shape, transform: simd_float3x3) {
        // The canvas clips to a shape's filled region, and an open contour
        // fills nothing; a reader would close it.
        let region = Shape(contours: shape.contours.filter(\.isClosed), winding: shape.winding)
        openClips.append((region, transform))
        commands.append(.clipPush(shape: region, transform: transform))
    }

    func popClip() {
        if !openClips.isEmpty { openClips.removeLast() }
        commands.append(.clipPop)
    }

    /// What was recorded, with any clip or group left open closed, so the
    /// commands can be placed inside another surface's.
    var closedCommands: [SVGCommand] {
        var depth = 0
        for command in commands {
            switch command {
            case .clipPush, .groupPush: depth += 1
            case .clipPop, .groupPop: depth = max(0, depth - 1)
            case .draw, .layer: break
            }
        }
        return commands + [SVGCommand](repeating: .clipPop, count: depth)
    }

    /// Forget what this surface has recorded, as a `background` does on the
    /// canvas, keeping the clips still open.
    func wipe() {
        commands = openClips.map { .clipPush(shape: $0.shape, transform: $0.transform) }
        overlayCommands.removeAll()
        outer?.wipe()
    }
}

/// Leave out what was drawn inside a clip whose region is empty: nothing of it
/// shows on the canvas, and readers disagree about a clip path with nothing in
/// it (one clips everything, another nothing).
func withoutEmptyClips(_ commands: [SVGCommand]) -> [SVGCommand] {
    func isEmpty(_ shape: Shape) -> Bool { !shape.contours.contains { $0.isClosed && $0.points.count >= 3 } }
    guard commands.contains(where: { if case let .clipPush(shape, _) = $0 { return isEmpty(shape) }; return false }) else {
        return commands
    }
    var out: [SVGCommand] = []
    var hidden = 0   // how deep inside an empty clip the walk is; 0 outside any
    for command in commands {
        switch command {
        case let .clipPush(shape, _):
            if hidden > 0 || isEmpty(shape) { hidden += 1 } else { out.append(command) }
        case .groupPush:
            if hidden > 0 { hidden += 1 } else { out.append(command) }
        case .clipPop, .groupPop:
            if hidden > 0 { hidden -= 1 } else { out.append(command) }
        case .draw, .layer:
            if hidden == 0 { out.append(command) }
        }
    }
    return out
}

/// Replace every layer a recording drew back with what the frame drew into it:
/// the layer's own commands under the placement of the draw, inside the
/// rectangle it was drawn into, as a group when it was drawn see-through or
/// under a blend mode. A layer drawn into itself, directly or through another,
/// shows nothing there, as a layer cannot hold this frame's picture of itself.
func resolvedLayers(_ commands: [SVGCommand], _ layers: [ObjectIdentifier: VectorLayer],
                    visiting: Set<ObjectIdentifier> = []) -> [SVGCommand] {
    guard commands.contains(where: { if case .layer = $0 { return true }; return false }) else { return commands }
    var out: [SVGCommand] = []
    for command in commands {
        guard case let .layer(draw) = command else {
            out.append(command)
            continue
        }
        guard let layer = layers[draw.layer], !visiting.contains(draw.layer) else { continue }
        let inner = resolvedLayers(layer.commands, layers, visiting: visiting.union([draw.layer]))
        let clear = layer.target.clearColor
        guard !inner.isEmpty || clear.alpha > 0 else { continue }
        let isGroup = draw.opacity < 1 || draw.blend != .normal
        if isGroup { out.append(.groupPush(opacity: draw.opacity, blend: draw.blend)) }
        if let window = draw.window { out.append(.clipPush(shape: window.shape, transform: window.transform)) }
        if clear.alpha > 0 {
            // The layer's own background, set by `background` inside its block.
            let sheet = SVGGeometry.rect(corner: .zero, width: Double(layer.target.width),
                                         height: Double(layer.target.height), cornerRadii: CornerRadii(0))
            out.append(.draw(RecordedSVG(geometry: sheet,
                                         style: SVGStyle(fill: .color(clear), stroke: nil, strokeWidth: 0,
                                                         join: .miter, cap: .butt),
                                         transform: draw.placement)))
        }
        for command in inner {
            switch command {
            case .draw(var record):
                record.transform = draw.placement * record.transform
                out.append(.draw(record))
            case let .clipPush(shape, transform):
                out.append(.clipPush(shape: shape, transform: draw.placement * transform))
            case .clipPop, .groupPush, .groupPop, .layer:
                out.append(command)
            }
        }
        if draw.window != nil { out.append(.clipPop) }
        if isGroup { out.append(.groupPop) }
    }
    return out
}

// MARK: - Hatching transform

/// Replace each filled command with hatch line work (and, optionally, its
/// outline) so the frame plots on a pen — see `Hatching`. Stroke-only geometry
/// (lines, curves, polylines, and unfilled shapes) passes through untouched.
///
/// The hatch is computed in *device* space (each fill's outline is pushed
/// through its CTM first) so the line spacing is uniform on the page regardless
/// of a sketch's transforms; the emitted polylines carry the identity transform.
/// Clip boundaries pass through untouched, so hatch lines emitted inside a clip
/// group stay clipped by it.
func applyHatching(_ commands: [SVGCommand], _ options: Hatching) -> [SVGCommand] {
    var out: [SVGCommand] = []
    for event in commands {
        guard case let .draw(command) = event else {
            out.append(event)                    // clip boundaries pass through
            continue
        }
        guard let fill = command.style.fill,
              let (contours, winding) = fillContours(command.geometry) else {
            out.append(event)                    // nothing to fill; leave as-is
            continue
        }
        // Tone → density: a darker, more opaque fill hatches more tightly. A
        // gradient fill keys density to its ramp's midpoint tone (one density
        // per shape — the hatch is a single pen pass, not a shaded raster).
        let tone = paintTone(fill)
        let spacing = options.usesToneDensity ? toneSpacing(options.spacing, tone) : options.spacing
        if let spacing {
            let device = contours.map { $0.map { transformed($0, command.transform) } }
            let pen = SVGStyle(fill: nil, stroke: .color(opaque(tone)), strokeWidth: options.penWidth,
                               join: .miter, cap: .butt)
            for line in hatchLines(device, winding: winding, spacing: spacing,
                                   angle: options.angle, crossHatches: options.crossHatches,
                                   centered: options.centersLines) {
                out.append(.draw(RecordedSVG(geometry: .polyline(line), style: pen,
                                             transform: matrix_identity_float3x3)))
            }
        }
        if options.keepsOutline {
            var style = command.style          // keep the original border as a stroke
            style.fill = nil
            if style.stroke == nil {
                style.stroke = .color(opaque(tone))
                style.strokeWidth = options.penWidth
            }
            out.append(.draw(RecordedSVG(geometry: command.geometry, style: style,
                                         transform: command.transform)))
        }
    }
    return out
}

/// A paint's representative color for tone decisions: the color itself, a
/// gradient's ramp midpoint, or middle gray for a shader (a vector document
/// has no per-pixel program, so it stands for the shape as ink of one tone).
private func paintTone(_ paint: Paint) -> Color {
    switch paint {
    case .color(let c): return c
    case .gradient(let g): return g.ramp.color(at: 0.5)
    case .shader: return Paint.shaderStandIn
    }
}

/// A fill's outline as one or more closed contours in its local space, or `nil`
/// when the geometry has no fillable region (lines, curves, open polylines).
/// Shared with the G-code flattener (GCodeExport.swift).
func fillContours(_ geometry: SVGGeometry) -> (contours: [[Vector2]], winding: FillWinding)? {
    switch geometry {
    case let .ellipse(center, rx, ry):
        let n = max(48, Int((max(rx, ry) * 0.8).rounded(.up)))
        let pts = (0..<n).map { k -> Vector2 in
            let a = 2 * Double.pi * Double(k) / Double(n)
            return center + Vector2(cos(a) * rx, sin(a) * ry)
        }
        return ([pts], .evenOdd)
    case let .rect(corner, w, h, radii):
        return ([SDFOutline.roundedRect(corner: corner, width: w, height: h, radii: radii)], .evenOdd)
    case let .polygon(points):
        // A polygon fills by the nonzero rule on the canvas and in the file
        // (a `<polygon>` with no rule), so a star drawn in one stroke is solid
        // through its middle.
        return points.count >= 3 ? ([points], .nonZero) : nil
    case let .path(shape):
        let contours = shape.contours.filter(\.isClosed).map(\.points).filter { $0.count >= 3 }
        return contours.isEmpty ? nil : (contours, shape.winding)
    case .line, .quad, .polyline:
        return nil
    }
}

/// Hatch spacing scaled by a fill's tone: darker and more opaque fills hatch
/// tighter, a near-white or near-transparent fill returns `nil` (no hatch). Tone
/// is perceived darkness times alpha; `base` is the spacing at full tone.
private func toneSpacing(_ base: Double, _ fill: Color) -> Double? {
    let luminance = 0.2126 * fill.red + 0.7152 * fill.green + 0.0722 * fill.blue
    let tone = (1 - luminance) * fill.alpha
    guard tone > 0.03 else { return nil }
    return base / tone
}

/// A fully-opaque copy of a color — the hatch lines are solid pen strokes; their
/// spacing, not their alpha, carries the fill's tone.
private func opaque(_ c: Color) -> Color { Color(red: c.red, green: c.green, blue: c.blue) }

// MARK: - Serialization

/// Render recorded primitives into an SVG document string. Linear and radial
/// gradient paints become native `<linearGradient>`/`<radialGradient>` defs in
/// user space (so they transform with the element, matching the render);
/// along-path strokes are split into short solid runs first, and along-path
/// fills (the conic sweep) fall back to the ramp's midpoint color.
func serializeSVG(_ commands: [SVGCommand], background: Color,
                  width: Int, height: Int, skippedImages: Int = 0,
                  recipe: String? = nil,
                  description: SketchDescription = SketchDescription(),
                  page: (width: Int, height: Int)? = nil) -> String {
    let resolved = approximateAlongPaths(commands)
    let (defs, ids) = gradientDefs(resolved)
    let (clipDefs, clipIDs) = clipPathDefs(resolved)
    // What the sketch said about itself travels with the file: `<title>` and
    // `<desc>` are how a drawing carries its description, and the two
    // attributes are what make a reader treat the whole file as one picture.
    // A sketch that described nothing writes exactly the file it always did.
    let (a11yAttributes, a11yElements) = svgDescription(description)
    // A canvas given in pixels is written in pixels, which is how a browser
    // shows it at its own size. A paper canvas is written at its page's size in
    // points, so it opens as the sheet it is, the size its PDF has.
    let size = page.map { "width=\"\($0.width)pt\" height=\"\($0.height)pt\"" } ?? "width=\"\(width)\" height=\"\(height)\""
    var out = """
    <?xml version="1.0" encoding="UTF-8"?>
    <svg xmlns="http://www.w3.org/2000/svg" \(size) viewBox="0 0 \(width) \(height)" stroke-miterlimit="\(n(vectorMiterLimit))"\(a11yAttributes)>
    \(a11yElements)
    """
    if let recipe {
        // XML comments can't contain "--" (possible only via a text param).
        out += "  <!-- \(recipe.replacingOccurrences(of: "--", with: "- -")) -->\n"
    }
    out += defs + clipDefs
    out += "  <rect width=\"\(width)\" height=\"\(height)\" fill=\"\(svgColor(background))\"\(svgOpacity("fill", background))/>\n"
    if skippedImages > 0 {
        out += "  <!-- \(skippedImages) image draw(s) skipped: raster is omitted from vector export -->\n"
    }
    for (mode, count) in droppedBlends(resolved, named: \.svgName) {
        out += "  <!-- \(count) shape(s) drawn under \(mode.callName) are written unblended: SVG has no such blend -->\n"
    }
    // Clip regions serialize as nested groups referencing the defs above, so
    // nesting intersects exactly like the render's stencil levels.
    var open = 0, pushIndex = 0
    func indent() -> String { String(repeating: "  ", count: open + 1) }
    for event in resolved {
        switch event {
        case .draw(let command):
            out += indent() + svgElement(command, ids) + "\n"
        case .clipPush:
            out += indent() + "<g clip-path=\"url(#\(clipIDs[pushIndex]))\">\n"
            pushIndex += 1
            open += 1
        case .clipPop, .groupPop:
            if open > 0 {
                open -= 1
                out += indent() + "</g>\n"
            }
        case let .groupPush(opacity, blend):
            // A group with an opacity or a blend is composited as one picture,
            // which is what a layer drawn back is.
            var attributes = opacity < 1 ? " opacity=\"\(n(opacity))\"" : ""
            attributes += blendAttr(blend, isolated: true)
            out += indent() + "<g\(attributes)>\n"
            open += 1
        case .layer:
            break   // resolved before serialization
        }
    }
    while open > 0 {   // balance a block left open by an early exit
        open -= 1
        out += indent() + "</g>\n"
    }
    out += "</svg>\n"
    return out
}

/// The accessible name a drawing carries: the attributes for the `<svg>` tag
/// and the `<title>`/`<desc>` elements that go directly inside it, which is
/// where a reader looks for them. Both are empty when the sketch said nothing,
/// so the file is unchanged.
private func svgDescription(_ description: SketchDescription) -> (attributes: String, elements: String) {
    guard !description.isEmpty else { return ("", "") }
    var ids: [String] = []
    var elements = ""
    if let summary = description.summary {
        ids.append("ollin-title")
        elements += "  <title id=\"ollin-title\">\(xmlEscaped(summary))</title>\n"
    }
    if !description.elements.isEmpty {
        ids.append("ollin-desc")
        let body = description.elements.map { xmlEscaped($0.spoken) }.joined(separator: "\n")
        elements += "  <desc id=\"ollin-desc\">\(body)</desc>\n"
    }
    return (" role=\"img\" aria-labelledby=\"\(ids.joined(separator: " "))\"", elements)
}

/// The five characters XML cannot carry raw. Written out rather than escaped
/// through a system call so the output is the same text on any machine.
private func xmlEscaped(_ text: String) -> String {
    var out = ""
    out.reserveCapacity(text.count)
    for character in text {
        switch character {
        case "&": out += "&amp;"
        case "<": out += "&lt;"
        case ">": out += "&gt;"
        case "\"": out += "&quot;"
        case "'": out += "&apos;"
        default: out.append(character)
        }
    }
    return out
}

/// One `<clipPath>` def per recorded clip push, in push order; `clipIDs[k]` is the
/// id the k-th push's group references. The clip shape keeps its own CTM inside
/// the def (userSpaceOnUse semantics), matching how the region was placed.
private func clipPathDefs(_ commands: [SVGCommand]) -> (defs: String, ids: [String]) {
    var ids: [String] = []
    var lines: [String] = []
    for event in commands {
        guard case let .clipPush(shape, transform) = event else { continue }
        let id = "clip\(ids.count)"
        ids.append(id)
        lines.append("    <clipPath id=\"\(id)\">")
        let rule = shape.winding == .evenOdd ? " clip-rule=\"evenodd\"" : ""
        lines.append("      <path d=\"\(pathData(shape))\"\(rule)\(matrixAttr(transform))/>")
        lines.append("    </clipPath>")
    }
    guard !lines.isEmpty else { return ("", ids) }
    return ("  <defs>\n" + lines.joined(separator: "\n") + "\n  </defs>\n", ids)
}

/// Replace along-path and conic paints with what a vector document can
/// express: a gradient *stroke* following a path becomes a run of short solid
/// segments (round-capped so they chain seamlessly), and an along-path *fill*
/// (the sweep around the shape) or a conic paint (neither format has a sweep)
/// becomes its ramp's midpoint color. Shared by the SVG and PDF serializers,
/// so both approximate identically.
func approximateAlongPaths(_ commands: [SVGCommand]) -> [SVGCommand] {
    var out: [SVGCommand] = []
    for event in commands {
        guard case .draw(var command) = event else {
            out.append(event)   // clip boundaries pass through
            continue
        }
        var runs: [RecordedSVG] = []
        if case .gradient(let g) = command.style.stroke, g.geometry == .alongPath,
           let split = alongStrokeRuns(command, g) {
            command.style.stroke = nil
            runs = split
        }
        if case .gradient(let g) = command.style.fill, g.geometry == .alongPath {
            command.style.fill = .color(g.ramp.color(at: 0.5))
        }
        if case .gradient(let g) = command.style.fill, case .conic = g.geometry {
            command.style.fill = .color(g.ramp.color(at: 0.5))
        }
        if case .gradient(let g) = command.style.stroke, case .conic = g.geometry {
            command.style.stroke = .color(g.ramp.color(at: 0.5))
        }
        if command.style.fill != nil || command.style.stroke != nil {
            out.append(.draw(command))
        }
        out.append(contentsOf: runs.map { .draw($0) })
    }
    return out
}

/// An along-path stroke as solid runs, or `nil` when the geometry has no path
/// to follow (an ellipse/rect outline sweep stays a midpoint-color stroke).
private func alongStrokeRuns(_ command: RecordedSVG, _ gradient: Gradient) -> [RecordedSVG]? {
    guard let paths = command.geometry.strokePaths else { return nil }

    var penStyle = command.style
    penStyle.fill = nil
    penStyle.cap = .round   // the pieces chain seamlessly only with round caps
    var out: [RecordedSVG] = []
    for (points, closed) in paths {
        var pts = points
        if closed, let first = pts.first { pts.append(first) }
        guard pts.count >= 2 else { continue }
        // Split long segments (the same ~12-point pieces the renderer shades
        // across), then color each piece at its midpoint arc length.
        var split: [Vector2] = []
        for i in 0..<(pts.count - 1) {
            let a = pts[i], b = pts[i + 1]
            split.append(a)
            let pieces = Int(((b - a).length / 12).rounded(.up))
            if pieces > 1 {
                for k in 1..<pieces { split.append(a + (b - a) * (Double(k) / Double(pieces))) }
            }
        }
        split.append(pts[pts.count - 1])
        var cumulative: [Double] = [0]
        for i in 1..<split.count { cumulative.append(cumulative[i - 1] + (split[i] - split[i - 1]).length) }
        let total = cumulative[split.count - 1]
        guard total > 0 else { continue }
        for i in 0..<(split.count - 1) {
            let midT = (cumulative[i] + cumulative[i + 1]) / (2 * total)
            penStyle.stroke = .color(gradient.ramp.color(at: midT))
            out.append(RecordedSVG(geometry: .line(split[i], split[i + 1]),
                                   style: penStyle, transform: command.transform))
        }
    }
    return out
}

/// Collect one def per distinct linear/radial gradient paint, keyed for
/// `url(#…)` references. `userSpaceOnUse` puts the coordinates in the same
/// pre-CTM space the geometry is recorded in, so an element's `transform`
/// carries its gradient along — exactly the render semantics.
private func gradientDefs(_ commands: [SVGCommand]) -> (defs: String, ids: [Gradient: String]) {
    var ids: [Gradient: String] = [:]
    var lines: [String] = []
    func register(_ paint: Paint?) {
        guard case .gradient(let g) = paint, ids[g] == nil else { return }
        switch g.geometry {
        case let .linear(start, end):
            let id = "grad\(ids.count)"
            ids[g] = id
            lines.append("    <linearGradient id=\"\(id)\" gradientUnits=\"userSpaceOnUse\" "
                         + "x1=\"\(n(start.x))\" y1=\"\(n(start.y))\" x2=\"\(n(end.x))\" y2=\"\(n(end.y))\">")
            lines.append(contentsOf: stopLines(g.ramp))
            lines.append("    </linearGradient>")
        case let .radial(center, radius):
            let id = "grad\(ids.count)"
            ids[g] = id
            lines.append("    <radialGradient id=\"\(id)\" gradientUnits=\"userSpaceOnUse\" "
                         + "cx=\"\(n(center.x))\" cy=\"\(n(center.y))\" r=\"\(n(radius))\">")
            lines.append(contentsOf: stopLines(g.ramp))
            lines.append("    </radialGradient>")
        case .alongPath, .conic:
            break   // resolved by approximateAlongPaths before serialization
        }
    }
    for event in commands {
        guard case let .draw(command) = event else { continue }
        register(command.style.fill)
        register(command.style.stroke)
    }
    guard !lines.isEmpty else { return ("", ids) }
    return ("  <defs>\n" + lines.joined(separator: "\n") + "\n  </defs>\n", ids)
}

/// A ramp flattened to plain-sRGB stops. SVG and PDF gradients both interpolate
/// stops in straight sRGB, so spans of a ramp mixing in any other space are
/// subdivided to track the ramp's curve; duplicate-position stops (hard edges)
/// pass through untouched. Shared by both serializers.
func flattenedRampStops(_ ramp: Ramp) -> [(position: Double, color: Color)] {
    var stops: [(position: Double, color: Color)] = []
    if ramp.isStepped {
        // A stepped ramp holds each color flat up to the next stop: the color
        // is written at both ends of its band, and two stops at one position
        // are a hard edge to a reader.
        for (i, stop) in ramp.stops.enumerated() {
            stops.append((stop.position, stop.color))
            stops.append((i + 1 < ramp.stops.count ? ramp.stops[i + 1].position : 1, stop.color))
        }
        return stops
    }
    for (i, stop) in ramp.stops.enumerated() {
        stops.append((stop.position, stop.color))
        if ramp.space != .rgb, i + 1 < ramp.stops.count {
            let span = ramp.stops[i + 1].position - stop.position
            if span > 1e-9 {
                for k in 1...3 {
                    let p = stop.position + span * Double(k) / 4
                    stops.append((p, ramp.color(at: p)))
                }
            }
        }
    }
    return stops
}

/// A ramp as SVG `<stop>`s (see `flattenedRampStops`).
private func stopLines(_ ramp: Ramp) -> [String] {
    flattenedRampStops(ramp).map { stop in
        let opacity = stop.color.alpha < 1 ? " stop-opacity=\"\(n(stop.color.alpha))\"" : ""
        return "      <stop offset=\"\(n(stop.position))\" stop-color=\"\(svgColor(stop.color))\"\(opacity)/>"
    }
}

/// One recorded primitive as an SVG element.
private func svgElement(_ c: RecordedSVG, _ ids: [Gradient: String]) -> String {
    let t = matrixAttr(c.transform)
    switch c.geometry {
    case let .ellipse(center, rx, ry):
        let fillStroke = fillStrokeAttrs(c.style, ids)
        if abs(rx - ry) < 1e-9 {
            return "<circle cx=\"\(n(center.x))\" cy=\"\(n(center.y))\" r=\"\(n(rx))\"\(fillStroke)\(t)/>"
        }
        return "<ellipse cx=\"\(n(center.x))\" cy=\"\(n(center.y))\" rx=\"\(n(rx))\" ry=\"\(n(ry))\"\(fillStroke)\(t)/>"

    case let .rect(corner, w, h, radii):
        if let r = radii.uniformRadius {
            let radius = r > 0 ? " rx=\"\(n(r))\"" : ""
            return "<rect x=\"\(n(corner.x))\" y=\"\(n(corner.y))\" width=\"\(n(w))\" height=\"\(n(h))\"\(radius)\(fillStrokeAttrs(c.style, ids))\(t)/>"
        }
        // A radius per corner has no <rect> form (rx is one radius), so the
        // outline is a path: a line along each side and a quarter arc at each
        // rounded corner, a square corner taking the line straight through.
        return "<path d=\"\(roundedRectPath(corner: corner, width: w, height: h, radii: radii))\"\(fillStrokeAttrs(c.style, ids))\(t)/>"

    case let .line(a, b):
        return "<line x1=\"\(n(a.x))\" y1=\"\(n(a.y))\" x2=\"\(n(b.x))\" y2=\"\(n(b.y))\"\(strokeOnlyAttrs(c.style, ids))\(t)/>"

    case let .quad(s, control, e):
        let d = "M \(n(s.x)) \(n(s.y)) Q \(n(control.x)) \(n(control.y)) \(n(e.x)) \(n(e.y))"
        return "<path d=\"\(d)\"\(strokeOnlyAttrs(c.style, ids))\(t)/>"

    case let .polyline(points):
        return "<polyline points=\"\(pointList(points))\"\(strokeOnlyAttrs(c.style, ids))\(t)/>"

    case let .polygon(points):
        return "<polygon points=\"\(pointList(points))\"\(fillStrokeAttrs(c.style, ids))\(t)/>"

    case let .path(shape):
        let rule = shape.winding == .evenOdd ? " fill-rule=\"evenodd\"" : ""
        return "<path d=\"\(pathData(shape))\"\(fillStrokeAttrs(c.style, ids))\(rule)\(t)/>"
    }
}

// MARK: - Attribute helpers

/// A paint as an SVG paint value: a color, or a gradient def reference. An
/// unregistered gradient (an along-path paint that had no path) falls back to
/// its ramp midpoint, and a shader to middle gray (`Paint.shaderStandIn`).
private func paintValue(_ paint: Paint, _ ids: [Gradient: String]) -> String {
    switch paint {
    case .color(let c):
        return svgColor(c)
    case .gradient(let g):
        if let id = ids[g] { return "url(#\(id))" }
        return svgColor(g.ramp.color(at: 0.5))
    case .shader:
        return svgColor(Paint.shaderStandIn)
    }
}

/// The `*-opacity` attribute for a paint: only a flat color carries one (a
/// gradient's alpha is stored in its stops).
private func paintOpacity(_ kind: String, _ paint: Paint) -> String {
    if case .color(let c) = paint { return svgOpacity(kind, c) }
    return ""
}

/// Fill + stroke attributes for a filled, possibly stroked shape.
private func fillStrokeAttrs(_ s: SVGStyle, _ ids: [Gradient: String]) -> String {
    var attrs = " fill=\"\(s.fill.map { paintValue($0, ids) } ?? "none")\""
    if let fill = s.fill { attrs += paintOpacity("fill", fill) }
    attrs += strokeAttrs(s, ids)
    return attrs + blendAttr(s.blend)
}

/// Attributes for a stroke-only shape (no fill).
private func strokeOnlyAttrs(_ s: SVGStyle, _ ids: [Gradient: String]) -> String {
    " fill=\"none\"" + strokeAttrs(s, ids) + blendAttr(s.blend)
}

/// The blend a primitive or a group composites with, as a `style` (the
/// property has no presentation attribute); nothing for the ordinary blend or
/// for a mode the format cannot name. A group that stands for a layer is
/// `isolated`: what is inside it blends with the layer's own content, never
/// with the page under it.
private func blendAttr(_ blend: BlendMode, isolated: Bool = false) -> String {
    var declarations: [String] = []
    if blend != .normal, let name = blend.svgName { declarations.append("mix-blend-mode:\(name)") }
    if isolated { declarations.append("isolation:isolate") }
    return declarations.isEmpty ? "" : " style=\"\(declarations.joined(separator: ";"))\""
}

/// The canvas's miter limit: past this ratio of a corner's miter length to its
/// stroke's width the corner bevels. Written into both files, whose own
/// default is 4, so a sharp corner reaches as far as it does on the canvas.
let vectorMiterLimit = 8.0

/// The blend modes a recording uses that a format cannot name (`named` gives
/// the format's name for a mode, or `nil`), each with how many primitives were
/// drawn under it, in a fixed order.
func droppedBlends<Name>(_ commands: [SVGCommand], named: (BlendMode) -> Name?) -> [(BlendMode, Int)] {
    var counts: [BlendMode: Int] = [:]
    for command in commands {
        switch command {
        case .draw(let record) where named(record.style.blend) == nil: counts[record.style.blend, default: 0] += 1
        case .groupPush(_, let blend) where named(blend) == nil: counts[blend, default: 0] += 1
        default: break
        }
    }
    return BlendMode.allCases.compactMap { mode in counts[mode].map { (mode, $0) } }
}

/// The stroke half: nothing when there's no visible stroke.
private func strokeAttrs(_ s: SVGStyle, _ ids: [Gradient: String]) -> String {
    guard let stroke = s.stroke else { return "" }
    var attrs = " stroke=\"\(paintValue(stroke, ids))\"\(paintOpacity("stroke", stroke)) stroke-width=\"\(n(s.strokeWidth))\""
    attrs += " stroke-linejoin=\"\(joinName(s.join))\""
    attrs += " stroke-linecap=\"\(capName(s.cap))\""
    return attrs
}

private func joinName(_ j: StrokeJoin) -> String {
    switch j {
    case .miter: return "miter"
    case .bevel: return "bevel"
    case .round: return "round"
    }
}

private func capName(_ c: StrokeCap) -> String {
    switch c {
    case .butt: return "butt"
    case .round: return "round"
    case .square: return "square"
    }
}

/// `transform="matrix(...)"` for a non-identity CTM, else nothing. SVG's
/// `matrix(a b c d e f)` is the column-major affine: x' = a·x + c·y + e.
private func matrixAttr(_ m: simd_float3x3) -> String {
    let a = m.columns.0.x, b = m.columns.0.y
    let c = m.columns.1.x, d = m.columns.1.y
    let e = m.columns.2.x, f = m.columns.2.y
    if a == 1, b == 0, c == 0, d == 1, e == 0, f == 0 { return "" }
    return " transform=\"matrix(\(n(Double(a))) \(n(Double(b))) \(n(Double(c))) \(n(Double(d))) \(n(Double(e))) \(n(Double(f))))\""
}

/// `rgb(r,g,b)` with 0…255 channels (alpha is written separately as *-opacity).
private func svgColor(_ c: Color) -> String {
    func ch(_ v: Double) -> Int { Int((min(max(v, 0), 1) * 255).rounded()) }
    return "rgb(\(ch(c.red)),\(ch(c.green)),\(ch(c.blue)))"
}

/// A `fill-opacity` / `stroke-opacity` attribute when the color isn't opaque.
private func svgOpacity(_ kind: String, _ c: Color) -> String {
    c.alpha < 1 ? " \(kind)-opacity=\"\(n(c.alpha))\"" : ""
}

private func pointList(_ points: [Vector2]) -> String {
    points.map { "\(n($0.x)),\(n($0.y))" }.joined(separator: " ")
}

/// A `<path>` `d` from a shape's contours: each contour an `M … L …`, closed
/// contours appending `Z`.
private func pathData(_ shape: Shape) -> String {
    var parts: [String] = []
    for contour in shape.contours where contour.points.count >= 2 {
        var d = "M \(n(contour.points[0].x)) \(n(contour.points[0].y))"
        for p in contour.points.dropFirst() { d += " L \(n(p.x)) \(n(p.y))" }
        if contour.isClosed { d += " Z" }
        parts.append(d)
    }
    return parts.joined(separator: " ")
}

/// The path data of a rectangle with a radius per corner: clockwise from the
/// end of the top-left corner, a line along each side and a quarter arc
/// (`A r r 0 0 1`, the small clockwise arc) at each rounded corner. A square
/// corner is the point where two sides meet, so its two lines join there.
func roundedRectPath(corner: Vector2, width w: Double, height h: Double, radii: CornerRadii) -> String {
    let x0 = corner.x, y0 = corner.y, x1 = corner.x + w, y1 = corner.y + h
    let tl = max(0, radii.topLeft), tr = max(0, radii.topRight)
    let br = max(0, radii.bottomRight), bl = max(0, radii.bottomLeft)
    var d = "M \(n(x0 + tl)) \(n(y0))"
    func side(to x: Double, _ y: Double) { d += " L \(n(x)) \(n(y))" }
    func arc(_ r: Double, to x: Double, _ y: Double) {
        guard r > 0 else { return }
        d += " A \(n(r)) \(n(r)) 0 0 1 \(n(x)) \(n(y))"
    }
    side(to: x1 - tr, y0); arc(tr, to: x1, y0 + tr)          // top side, top-right corner
    side(to: x1, y1 - br); arc(br, to: x1 - br, y1)          // right side, bottom-right corner
    side(to: x0 + bl, y1); arc(bl, to: x0, y1 - bl)          // bottom side, bottom-left corner
    side(to: x0, y0 + tl); arc(tl, to: x0 + tl, y0)          // left side, top-left corner
    return d + " Z"
}

/// Format a number: trailing zeros trimmed, so the output stays compact and
/// `-0` reads as `0`.
private func n(_ value: Double) -> String {
    if value == 0 || !value.isFinite { return "0" }
    // Three decimals for a number of ordinary size, and more for a small one,
    // so every number keeps six significant digits: a transform's scale of
    // 0.0123 is written whole, and with it the geometry of a sketch drawn in
    // a unit square. Nine decimals is the limit, past any canvas's precision.
    let magnitude = Int(floor(log10(abs(value))))
    let decimals = min(9, max(3, 5 - magnitude))
    var s = String(format: "%.\(decimals)f", value)
    if s.contains(".") {
        while s.hasSuffix("0") { s.removeLast() }
        if s.hasSuffix(".") { s.removeLast() }
    }
    return s == "-0" ? "0" : s
}

// MARK: - Recording driver

/// One frame's recorded vector commands plus the document-level facts both
/// serializers need. Produced by `OllinApp.recordVectorFrame`.
struct VectorRecording {
    var commands: [SVGCommand]
    var background: Color
    var width: Int          // canvas pixels (the recorded coordinate space)
    var height: Int
    var pointWidth: Int     // physical page in PDF points (differs from the
    var pointHeight: Int    // pixels only for a `dpi(_:)`-scaled canvas)
    var isPage: Bool        // the canvas declared itself a physical page
    var skippedImages: Int
    var recipe: String      // the reproduction recipe (see ExportMetadata.swift)
    var description: SketchDescription   // what the sketch said about itself
}

extension OllinApp {
    /// Drive `sketch` headlessly the way `image(of:)` does (`setup()`, then
    /// `draw()` advanced to `frame` at `fps`) and record that frame's draw calls
    /// as vector commands, with `hatching` applied when asked. The shared front
    /// half of the SVG and PDF exports; never touches Metal.
    static func recordVectorFrame(of sketch: Sketch, frame: Int, fps: Double,
                                  hatching: Hatching?) throws -> VectorRecording {
        // The whole drive is vector-mode, setup() included, so a `Batch` recorded
        // anywhere in it captures vector commands for `drawBatch` to splice.
        let modeFound = DriveMode.enter(vector: true)
        defer { modeFound.restore() }
        let size = sketch.canvasSizeForRun()
        sketch.setCanvasSize(width: Double(size.width), height: Double(size.height))
        try sketch.runSetup()
        // Every frame is recorded and the last one kept, because the frame
        // written is either the one asked for or the one a `noLoop()` sketch
        // stopped on, which a window holds from then on; which one it is, is
        // known only once its draw has run.
        var recorder = SVGRecorder()
        for k in 0...max(0, frame) {                 // advance so frame N is correct
            // Nothing here touches the GPU, but the sketch's own draw() may, and
            // this drive never returns to a run loop that would drain what it
            // asked the device for.
            autoreleasepool {
                sketch.advance(time: Double(k) / fps, deltaTime: 1 / fps, frameRate: fps)
                recorder = SVGRecorder()
                sketch.drawer.svgRecorder = recorder
                sketch.drawer.vectorLayers.removeAll()
                sketch.drawer.vectorPageSize = Vector2(Double(size.width), Double(size.height))
                sketch.performDraw()
            }
            if sketch.exportHoldsFrame { break }
        }
        sketch.drawer.svgRecorder = nil
        // A layer drawn back stands for everything the frame drew into it, so
        // it is filled in now that the frame's draw has ended.
        let drawn = withoutEmptyClips(resolvedLayers(recorder.commands + recorder.overlayCommands,
                                                     sketch.drawer.vectorLayers))
        sketch.drawer.vectorLayers.removeAll()
        let commands = hatching.map { applyHatching(drawn, $0) } ?? drawn
        return VectorRecording(commands: commands, background: sketch.drawer.backgroundColor,
                               width: size.width, height: size.height,
                               pointWidth: size.pointSize.width, pointHeight: size.pointSize.height,
                               isPage: size.isPage,
                               skippedImages: recorder.skippedImages,
                               recipe: ExportMetadata.capture(from: sketch, frame: frame, fps: fps).recipe,
                               description: sketch.accessibleDescription)
    }
}

public extension Sketch {
    /// True while this frame is being recorded for a vector export (SVG, PDF,
    /// or G-code) rather than rendered to the screen. A sketch that previews
    /// its own plot can read it to keep the preview chrome (a pen marker, a
    /// caption, the travel overlay) out of the plotted line work.
    var isVectorExporting: Bool { OllinApp.isVectorExporting }
}

// MARK: - OllinApp entry points

public extension OllinApp {
    /// Render one frame of `sketch` as an SVG document string: no window, no GPU.
    /// Drives the sketch headlessly the way `image(of:)` does (`setup()`, then
    /// `draw()` advanced to `frame` at `fps`), but records the draw calls as vector
    /// geometry instead of rasterizing them. Because it never touches Metal, it
    /// runs anywhere and is deterministic.
    ///
    /// Curves and the analytic SDF-only shapes are emitted as fine polyline/path
    /// approximations; raster `drawImage` calls are skipped (noted as a comment).
    ///
    /// Pass `hatching` to plot solid fills as line work: each fill becomes
    /// parallel (or cross-hatch) lines clipped to its outline, spaced by tone, so
    /// a pen plotter can shade it (see `Hatching`).
    static func svg(of sketch: Sketch, frame: Int = 0, fps: FrameRate = 60,
                    hatching: Hatching? = nil) throws -> String {
        let recording = try recordVectorFrame(of: sketch, frame: frame, fps: fps.framesPerSecond, hatching: hatching)
        return serializeSVG(recording.commands, background: recording.background,
                            width: recording.width, height: recording.height,
                            skippedImages: recording.skippedImages, recipe: recording.recipe,
                            description: recording.description,
                            page: recording.isPage ? (recording.pointWidth, recording.pointHeight) : nil)
    }

    /// Render one frame of `sketch` and write it as an SVG file — no window, no GPU.
    /// The vector counterpart of `export`; the basis for the `--export-svg` flag.
    /// Pass `hatching` to plot solid fills as pen line work (see `svg(of:)`).
    ///
    /// Throws `ExportError` when the file cannot be written.
    static func exportSVG(_ sketch: Sketch, to path: String, frame: Int = 0, fps: FrameRate = 60,
                          hatching: Hatching? = nil) throws {
        let document = try svg(of: sketch, frame: frame, fps: fps, hatching: hatching)
        do {
            try document.write(toFile: path, atomically: true, encoding: .utf8)
            print("Ollin: exported frame \(frame) → \(path) (SVG)")
        } catch {
            throw ExportError(.unwritable, path: path, frame: 0,
                              problem: "the file could not be written: \(error.localizedDescription)")
        }
    }
}
