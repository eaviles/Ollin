// Ollin shader library (2 of 5), concatenated after ShaderCore (whose preamble and
// shared helpers it relies on) and compiled as one library, not on its own. See
// MetalRenderer.loadLibrary.

// What this segment builds on. The resolver reads each one in ahead of this file
// and only once, so the segment list itself carries no order (see ShaderIncludes).
#include "ShaderCore.metal"

// MARK: - SDF instanced shapes
//
// Circles, ellipses, rectangles, lines, and circular arcs skip CPU
// tessellation entirely: each is one instanced quad whose fragment computes
// coverage from a signed-distance field, with fill, stroke, and anti-aliasing
// all derived analytically (no reliance on MSAA). This is the "thousands of
// shapes" path — per-shape CPU work is one struct write. The `shape` tag picks
// the SDF; the generic slots (size/param0/param1/extra) are read per shape (see
// `SDFShape` in Drawer.swift). `SDFInstance` itself is defined in
// OllinShaderTypes.h (included above), so its layout stays in lockstep with the
// Swift side; the shape-code mapping is `SDFShape`'s raw values:
//   0 ellipse, 1 box, 2 capsule, 3/4/5 arc open/chord/pie, 6 triangle,
//   7 star/ngon, 8 marker, 9 rhombus, 10 vesica, 11 moon, 12 cross, 13 ring,
//   14 trapezoid, 15 parallelogram, 16 egg, 17 heart, 18 cut disk,
//   19 uneven capsule, 20 horseshoe, 21 parabola, 22 rounded X,
//   23 blobby cross, 24 tunnel, 25 stairs, 26 cool S, 27 triangle (3-point),
//   28 quadratic Bézier stroke.
// 27 and 28 are the first shapes parameterized by three free points, so they
// read corners / control points from param0/param1/param2 (see SDFInstance).
// The shape tag occupies the low byte; bits 8-9 carry the stroke alignment
// (0 center, 1 inside, 2 outside) and bits 10-12 / 13-15 the fill / stroke
// paint kind (0 solid, 1 linear, 2 radial, 3 along-path, 4 conic, 5 a user
// shader; see resolvePaint), so the vertex shader masks before the switch. Kind
// 5 is drawn by a pipeline compiled with that shader (the paint variant of the
// user-shader wrapper, MetalRenderer+Pipelines.swift), whose fragment calls
// `shade` for the slot and this file's coverage for the rest; the fragment
// below never sees it in a frame, and paints a flat gray if it ever does.

struct SDFOut {
    float4 position [[position]];
    float2 local;         // fragment offset from center, in local sketch units
    float2 size;
    float4 fillColor;     // solid color, or gradient geometry (see SDFInstance)
    float4 strokeColor;
    float2 param0;
    float2 param1;
    float2 param2;
    float strokeWidth;
    float extra;
    float bandWidth;
    float fillRow;        // gradient-strip row for a gradient fill / stroke
    float strokeRow;
    float2 canvas;        // the fragment in canvas points, read by the shader-paint
                          // fragment as `info.position`; unread by the one below
    uint  shape [[flat]]; // constant per instance; never interpolate an integer tag
    uint  align [[flat]]; // stroke alignment: 0 center, 1 inside, 2 outside
    uint  fillKind [[flat]];   // paint kind: 0 solid, 1 linear, 2 radial, 3 along-path, 4 conic, 5 shader
    uint  strokeKind [[flat]];
};

vertex SDFOut ollin_sdf_vertex(uint vid [[vertex_id]],
                               uint iid [[instance_id]],
                               const device SDFInstance *instances [[buffer(0)]],
                               constant Uniforms &uniforms [[buffer(1)]]) {
    SDFInstance inst = instances[iid];

    // Two triangles forming a unit quad in [-1, 1].
    const float2 corners[6] = { float2(-1, -1), float2(1, -1), float2(1, 1),
                                float2(-1, -1), float2(1, 1), float2(-1, 1) };
    // Cover the shape plus half the stroke plus a small margin for the AA falloff.
    // `size` is the shape's axis-aligned half-extent, so this bounds every shape
    // (the capsule folds its half-width into `size`). A hollow band straddles the
    // outline, so its outer rim sits half the band width beyond `size`. An
    // outside-aligned stroke (align 2) sits a full stroke width beyond the edge,
    // so it needs another half-stroke of margin.
    uint shapeAlign = (inst.shape >> 8) & 0x3u;
    float outset = (shapeAlign == 2u) ? inst.strokeWidth * 0.5 : 0.0;
    // The margin is two of the shape's own units. A solid disk is measured in
    // pixels instead (one pixel along each local axis is the length of that row
    // of the inverse of the shape-to-texel map): a pixel and a half past its
    // edge holds every pixel its coverage reaches, whole, at any zoom and in a
    // coarse layer, where a pixel is many units wide. With an outline it keeps
    // the two units as well, for the outline's own edge. The other shapes keep
    // the two units alone, which is what cuts their outer halo short in a
    // coarse layer and leaves a cell drawn into a simulation field its own
    // texels.
    float2 margin = float2(2.0);
    if ((inst.shape & 0xFFu) == 0u && inst.bandWidth <= 0.0) {
        float2 axisX = inst.transform[0].xy;
        float2 axisY = inst.transform[1].xy;
        if (uniforms.batchTransformed != 0.0) {
            axisX = (uniforms.batchTransform * float3(axisX, 0.0)).xy;
            axisY = (uniforms.batchTransform * float3(axisY, 0.0)).xy;
        }
        axisX *= uniforms.pixelScale;
        axisY *= uniforms.pixelScale;
        float texelArea = max(abs(axisX.x * axisY.y - axisX.y * axisY.x), 1e-12);
        float2 inPixels = 1.5 * float2(length(axisY), length(axisX)) / texelArea;
        margin = inst.strokeWidth > 0.0 ? max(margin, inPixels) : inPixels;
    }
    float2 extent = inst.size + inst.bandWidth * 0.5 + inst.strokeWidth * 0.5 + outset + margin;
    float2 local = corners[vid] * extent;
    float3 sketch = inst.transform * float3(inst.center + local, 1.0);
    // Retained-batch replay transform (see ollin_vertex): only the covering quad's
    // canvas position moves; `local` stays shape-local, so the fragment's analytic
    // distance and its fwidth-based AA stay exact at any replay rotation or scale.
    if (uniforms.batchTransformed != 0.0) {
        sketch = uniforms.batchTransform * float3(sketch.xy, 1.0);
    }

    float2 ndc;
    ndc.x = (sketch.x / uniforms.viewport.x) * 2.0 - 1.0;
    ndc.y = 1.0 - (sketch.y / uniforms.viewport.y) * 2.0;

    SDFOut out;
    out.position = float4(ndc, uniforms.clipDepth, 1.0);
    out.local = local;
    out.size = inst.size;
    out.fillColor = inst.fillColor;
    out.strokeColor = inst.strokeColor;
    out.param0 = inst.param0;
    out.param1 = inst.param1;
    out.param2 = inst.param2;
    out.strokeWidth = inst.strokeWidth;
    out.extra = inst.extra;
    out.bandWidth = inst.bandWidth;
    out.fillRow = inst.fillGradient;
    out.strokeRow = inst.strokeGradient;
    out.canvas = sketch.xy;
    out.shape = inst.shape & 0xFFu;   // strip the alignment/paint bits for the tag switch
    out.align = shapeAlign;
    out.fillKind = (inst.shape >> 10) & 0x7u;
    out.strokeKind = (inst.shape >> 13) & 0x7u;
    return out;
}

// What the run this fragment is built for holds, so that the fragment carries
// no more than that (the bits are `ShapeNeeds` in Drawer.swift): shapes other
// than a solid disk, solid disks, an outline on the first, an outline on a
// disk. Every part a fragment carries costs each of its pixels, taken or not,
// so a field of plain dots is built without the outline and without any other
// shape's distance. Unset (the paint pipelines, the composed fields, the 3D
// marks), everything is carried. A page has no such constants and defines the
// four as true.
constant int kOllinShapeNeedsSet [[function_constant(19)]];
constant int kOllinShapeNeeds = is_function_constant_defined(kOllinShapeNeedsSet) ? kOllinShapeNeedsSet : 15;
constant bool kOllinDrawsShapes = (kOllinShapeNeeds & 1) != 0;
constant bool kOllinDrawsDisks = (kOllinShapeNeeds & 2) != 0;
constant bool kOllinShapeOutlines = (kOllinShapeNeeds & 4) != 0;
constant bool kOllinDiskOutlines = (kOllinShapeNeeds & 8) != 0;

// OLLIN_LIB_BEGIN shapes
// The share of a pixel inside a stroke band of half-width `hw` about an
// outline: what lies between the band's two edges. `s` is the signed distance
// from the band's centerline and `g` how much that distance changes over one
// pixel along each screen axis, signs dropped. Each edge is read as the
// straight line it is at a pixel's scale (ollin_edge_share), and the band is
// what the one keeps of the pixel less what the other cuts off, so its ink is
// its length times its width at any angle and at any width. Under a pixel
// wide it keeps a pixel's footprint across and its share is scaled by its
// thinness, so a hairline moves from pixel to pixel smoothly and fades by
// ink, honoring widths from 0 up.
static inline float ollin_band_share(float s, float hw, float2 g) {
    float px = max(length(g), 1e-6);
    float hwE = max(hw, 0.5 * px);                          // keep a pixel's band on screen
    // A pixel reaches half of `g.x + g.y` across an edge. Farther from the
    // band than that it holds none of it, which is most of a large shape.
    if (abs(s) >= hwE + 0.5 * (g.x + g.y)) { return 0.0; }
    float share = ollin_edge_share(hwE - s + 0.5, g) + ollin_edge_share(hwE + s + 0.5, g) - 1.0;
    return clamp(share, 0.0, 1.0) * min(hw / hwE, 1.0);     // ratio < 1 only when floored
}

// The same as coverage: remapped so the conserved ink reads evenly dark (see
// perceptualCoverage).
static inline float strokeBandCoverage(float s, float hw, float2 g) {
    float share = ollin_band_share(s, hw, g);
    return share > 0.0 ? perceptualCoverage(share) : 0.0;
}

// Fill + stroke coverage for a shape whose boundary is the zero level set of a
// region SDF `d`: fill the inside (d < 0), stroke a band of half-width `hw`
// straddling the boundary. `fwidth(d)` keeps the falloff ~1px under any
// transform. Used by every region-style shape (ellipse, box, pie, chord).
//
// The fill ramp is inside-biased — full coverage up to the geometric edge
// (d <= 0) with the AA halo only *outside* it — so two abutting fills (a tiled
// grid of rects, gradient bands) meet at full coverage and leave no seam. A
// centered ramp would put both edges at ~50% on the shared line and bleed the
// background through. The stroke band stays centered (strokes don't tile).
// `strokeBias` shifts the stroke band off the edge for alignment: 0 centers it on
// the outline (band |d| < hw), -hw pulls it fully inside (d in [-2hw, 0]), +hw
// pushes it fully outside (d in [0, 2hw]). The fill always stops at the edge.
static void regionCoverage(float d, float hw, float strokeWidth, float strokeBias,
                           thread float &fillCov, thread float &strokeCov) {
    float aa = max(fwidth(d), 1e-5);
    // The distance's step over one pixel, along each screen axis: what the
    // band reads its two edges with.
    float2 g = abs(float2(dfdx(d), dfdy(d)));
    // The fill stays linear so abutting fills meet seamlessly; the stroke band is a
    // mark, so strokeBandCoverage gives it perceptual, ink-conserving coverage. A
    // thin outline reads evenly dark at any angle and fades by ink below ~1px instead
    // of beading or vanishing.
    fillCov = 1.0 - smoothstep(0.0, aa, d);
    strokeCov = (kOllinShapeOutlines && strokeWidth > 0.0) ? strokeBandCoverage(d - strokeBias, hw, g) : 0.0;
}

// `regionCoverage` with optional hollow mode: when `bandWidth` > 0 the region's
// interior is turned into a constant-width band hugging its boundary (opOnion,
// `abs(d) - bandWidth/2`, the same trick the ring uses) before coverage is
// computed — so the fill paints the band and a stroke borders both of its edges.
// `bandWidth` == 0 is the ordinary solid fill.
static void regionFill(float d, float bandWidth, float hw, float strokeWidth, float strokeBias,
                       thread float &fillCov, thread float &strokeCov) {
    // A hollow band already has two edges for the stroke to border, so alignment
    // doesn't apply — keep its stroke centered on both rims.
    if (bandWidth > 0.0) { d = abs(d) - bandWidth * 0.5; strokeBias = 0.0; }
    regionCoverage(d, hw, strokeWidth, strokeBias, fillCov, strokeCov);
}

// The unit disc's share of one pixel, the pixel given in the disc's own space
// (an ellipse is the unit circle where its radii are one). Three forms, by the
// pixel's shape and size there; ARCHITECTURE.md (Coverage models) has why.

// The area the disc shares with the rectangle from the origin to (x, y),
// signed by quadrant; `hx`, `hy`: each coordinate's half sector less pi / 8.
static inline float ollin_unit_disc_corner(float x, float y, float hx, float hy) {
    return x * x + y * y <= 1.0 ? x * y : sign(x) * sign(y) * (hx + hy);
}

// The pixel is the rectangle `c +- side`: exact, four corner reads.
static inline float ollin_unit_disc_rect_share(float2 c, float2 side) {
    float2 lo = clamp(c - side, float2(-1.0), float2(1.0));
    float2 hi = clamp(c + side, float2(-1.0), float2(1.0));
    float4 m = abs(float4(lo, hi));
    float4 h = 0.5 * (m * sqrt(max(1.0 - m * m, float4(0.0))) + asin(m)) - 0.39269908169872414;
    float shared = ollin_unit_disc_corner(hi.x, hi.y, h.z, h.w) - ollin_unit_disc_corner(lo.x, hi.y, h.x, h.w)
                 - ollin_unit_disc_corner(hi.x, lo.y, h.z, h.y) + ollin_unit_disc_corner(lo.x, lo.y, h.x, h.y);
    return clamp(shared / (4.0 * side.x * side.y), 0.0, 1.0);
}

// The pixel is any parallelogram `q +- u +- v`: exact, by a walk round its
// sides. Each adds the triangle under its part inside the circle and turns
// `spin` by the arc since the walk last left the circle; one angle is read at
// the end. No call and no skipped work: the 2x2 block pays for both anyway.
static float ollin_unit_disc_walk(float2 q, float2 u, float2 v) {
    float turn = u.x * v.y - u.y * v.x;
    if (turn < 0.0) { v = -v; turn = -turn; }          // counterclockwise
    float2 corner[5];
    corner[0] = q - u - v;
    corner[1] = q + u - v;
    corner[2] = q + u + v;
    corner[3] = q - u + v;
    corner[4] = corner[0];
    float area = 0.0;
    float2 spin = float2(1.0, 0.0);
    float2 exitAt = float2(1.0, 0.0);
    float2 firstEntry = float2(1.0, 0.0);
    bool hasExit = false;
    bool hasFirst = false;
    bool touched = false;
    for (int i = 0; i < 4; ++i) {
        float2 a = corner[i];
        float2 e = corner[i + 1] - a;
        float ee = max(dot(e, e), 1e-30);
        float ae = dot(a, e);
        float root = ae * ae - ee * (dot(a, a) - 1.0);
        float r = sqrt(max(root, 0.0));
        float per = 1.0 / ee;
        float t0 = (-ae - r) * per;
        float t1 = (-ae + r) * per;
        bool hit = root > 0.0 && t1 > 0.0 && t0 < 1.0;
        area += hit ? 0.5 * (a.x * e.y - a.y * e.x) * (min(t1, 1.0) - max(t0, 0.0)) : 0.0;
        touched = touched || hit;
        bool enters = hit && t0 > 0.0;
        bool leaves = hit && t1 < 1.0;
        float2 entry = a + e * t0;
        // The arc from the last exit to this entry, as a turn of `spin`.
        bool closes = enters && hasExit;
        float2 arc = float2(dot(exitAt, entry), exitAt.x * entry.y - exitAt.y * entry.x);
        spin = closes ? float2(spin.x * arc.x - spin.y * arc.y, spin.x * arc.y + spin.y * arc.x) : spin;
        bool opens = enters && !hasExit && !hasFirst;
        firstEntry = opens ? entry : firstEntry;
        hasFirst = hasFirst || opens;
        hasExit = (hasExit && !enters) || leaves;
        exitAt = leaves ? a + e * t1 : exitAt;
    }
    bool wraps = hasExit && hasFirst;
    float2 last = float2(dot(exitAt, firstEntry), exitAt.x * firstEntry.y - exitAt.y * firstEntry.x);
    spin = wraps ? float2(spin.x * last.x - spin.y * last.y, spin.x * last.y + spin.y * last.x) : spin;
    float angle = atan2(spin.y, spin.x);
    angle = angle < 0.0 ? angle + 6.283185307179586 : angle;
    float pixel = max(4.0 * turn, 1e-20);
    // With no side meeting the circle, the circle is whole inside the pixel or apart from it.
    bool within = abs(q.x * v.y - q.y * v.x) <= turn && abs(q.x * u.y - q.y * u.x) <= turn;
    float shared = touched ? area + 0.5 * angle : (within ? 3.141592653589793 : 0.0);
    return clamp(shared / pixel, 0.0, 1.0);
}

// The pixel is small beside the circle: a straight edge, pulled in by the
// arc's mean bow. Single precision cannot hold the exact forms at this size.
static inline float ollin_unit_disc_edge_share(float2 q, float2 u, float2 v, float away) {
    float2 n = q / away;
    float eu = abs(dot(u, n));
    float ev = abs(dot(v, n));
    float a = max(max(eu, ev), 1e-12);
    float b = min(eu, ev);
    float w = abs(u.x * n.y - u.y * n.x) + abs(v.x * n.y - v.y * n.x);
    float d = (away - 1.0) + w * w / 6.0;
    float x = abs(d);
    float beyond = 0.0;
    if (x < a + b) { beyond = (a + b - x) * (a + b - x) / max(8.0 * a * b, 1e-30); }
    if (x < a - b) { beyond = (a - x) / (2.0 * a); }
    return d >= 0.0 ? beyond : 1.0 - beyond;
}

// The straight edge from here: a circle three pixels in radius.
constant float kOllinDiscSmallPixel = 0.2357;

static float ollin_unit_disc_coverage(float2 q, float2 u, float2 v) {
    float uu = dot(u, u);
    float vv = dot(v, v);
    float uv = dot(u, v);
    float reach = sqrt(uu + vv + 2.0 * abs(uv));       // to the pixel's farthest corner
    float qq = dot(q, q);
    if (qq >= (1.0 + reach) * (1.0 + reach)) { return 0.0; }
    if (reach < 1.0 && qq <= (1.0 - reach) * (1.0 - reach)) { return 1.0; }
    if (reach <= kOllinDiscSmallPixel) { return ollin_unit_disc_edge_share(q, u, v, sqrt(qq)); }
    // A circle, or an ellipse square to the screen: the pixel is a rectangle.
    if (uv * uv <= 1e-6 * uu * vv && min(uu, vv) > 1e-20) {
        float2 side = sqrt(float2(uu, vv));
        return ollin_unit_disc_rect_share(float2(dot(q, u), dot(q, v)) / side, side);
    }
    return ollin_unit_disc_walk(q, u, v);
}

// How much of a dot is the tent below: all of it up to four fifths of a pixel
// across, none from a pixel up, faded between so a growing dot never steps.
static inline float ollin_dot_tent_share(float2 ab, float2 least) {
    float across = max(ab.x / least.x, ab.y / least.y);
    return clamp((1.0 - across) * 5.0, 0.0, 1.0);
}

// The slope of sdEllipse's field at `p`, in the ellipse's own units: a unit
// vector along the outline's normal on the outline itself. At the center the
// field has no direction, and any stands in.
static inline float2 ollin_ellipse_slope(float2 p, float2 ab) {
    ab = max(ab, float2(1e-4));
    float2 q1 = p / ab;
    float2 q2 = p / (ab * ab);
    float k1 = length(q1);
    float k2 = length(q2);
    if (k1 <= 0.0 || k2 <= 0.0) { return float2(1.0, 0.0); }
    float2 dk1 = q2 / k1;
    float2 dk2 = (q2 / (ab * ab)) / k2;
    return ((2.0 * k1 - 1.0) / k2) * dk1 - (k1 * (k1 - 1.0) / (k2 * k2)) * dk2;
}

// How much of a circle's outline is read as a ring, the disc out to its outer
// edge less the disc in to its inner one: all of it while the inner edge is
// within a pixel and a half of the center, none from two and a half, faded
// between so a growing circle never steps. `inner` is the inner edge's radius
// in pixels. Past that a pixel sees one side of the ring at a time, and the
// two edges read as straight lay the same ink.
static inline float ollin_ring_share_of_outline(float inner) {
    return clamp(2.5 - inner, 0.0, 1.0);
}

// Disk (ellipse / circle / point) coverage: the share of each pixel the disk
// covers, so its ink is its area wherever it lands. Under a pixel across it
// keeps a one-pixel footprint on each of its own axes, its coverage scaled by
// the true area over the footprint's; under a pixel on both, its area is
// shared by a tent a pixel wide on each screen axis. The pixel is read from
// the screen step of the coordinate, never of a distance, which collapses
// where the 2x2 block straddles a small disk's center. Remapped to perceptual
// alpha (see perceptualCoverage).
//
// Its outline is a band about the disk's edge (ollin_band_share), the edge's
// step across a pixel carried from the coordinate's the same way. A circle's
// outline a few pixels across is taken as a ring instead, exactly: a pixel
// that sees both sides of so small a ring has no straight edge to read. The
// discs asked for (the fill's, and a small ring's two) are taken in one loop,
// so the fragment carries the share of a disc once.
static void diskCoverage(float2 p, float2 ab, float hw, float strokeWidth, float strokeBias,
                         thread float &fillCov, thread float &strokeCov) {
    float2 jx = dfdx(p);
    float2 jy = dfdy(p);
    // One pixel in the disk's own units, along each of its axes.
    float2 pixel = float2(length(float2(jx.x, jy.x)), length(float2(jx.y, jy.y)));
    ab = max(ab, float2(0.0));
    float2 least = max(0.5 * pixel, float2(1e-6));           // half a pixel, per axis
    float2 abE = max(ab, least);                             // keep >= ~1/2px radius on screen
    float tent = ollin_dot_tent_share(ab, least);
    float cover = 0.0;
    if (tent > 0.0) {
        float det = jx.x * jy.y - jx.y * jy.x;
        float unit = max(abs(det), 1e-20);                   // one pixel's area in the disk's units
        float2 across = float2(p.x * jy.y - p.y * jy.x, p.y * jx.x - p.x * jx.y) / (det < 0.0 ? -unit : unit);
        float2 share = max(1.0 - abs(across), float2(0.0));
        cover = tent * share.x * share.y * min(3.141592653589793 * ab.x * ab.y / unit, 1.0);
    }

    // The discs to take: the fill's own first, then a small ring's outer and inner.
    int first = tent < 1.0 ? 0 : 1;
    int last = 1;
    float2 outer = abE;
    float2 inner = abE;
    float band = 0.0;       // the outline as a band between two straight edges
    float ring = 0.0;       // how much of the outline is the ring instead
    float thin = 1.0;       // a ring under a pixel wide: its true area over its footprint's
    if (kOllinDiskOutlines && strokeWidth > 0.0) {
        if (ab.x == ab.y) {
            float r = ab.x + strokeBias;                     // the band's centerline
            float2 hwE = max(float2(hw), least);
            outer = max(r + hwE, float2(1e-6));
            inner = max(r - hwE, float2(0.0));
            float2 innerPixels = inner / (2.0 * least);
            ring = ollin_ring_share_of_outline(min(innerPixels.x, innerPixels.y));
            if (ring < 1.0) {
                float away = length(p);
                float2 n = away > 0.0 ? p / away : float2(1.0, 0.0);
                band = ollin_band_share(away - r, hw, abs(float2(dot(jx, n), dot(jy, n))));
            }
            if (ring > 0.0) {
                float outerTrue = max(r + hw, 0.0);
                float innerTrue = max(r - hw, 0.0);
                float wide = outer.x * outer.y - inner.x * inner.y;
                thin = min((outerTrue * outerTrue - innerTrue * innerTrue) / max(wide, 1e-20), 1.0);
                // An inner disc too small to matter is left out: its share is under a
                // hundred-millionth of the outer's, and its pixel overflows single precision.
                last = min(inner.x, inner.y) > 1e-4 * max(outer.x, outer.y) ? 3 : 2;
            }
        } else {
            // An ellipse: the band about its distance. The distance's step over
            // a pixel is the field's own slope carried through the coordinate's
            // screen step, never a screen derivative of the distance.
            float s = sdEllipse(p, abE) - strokeBias;
            // Three pixels past the band there is none of it, and no slope to work out.
            if (abs(s) - hw < 6.0 * max(least.x, least.y)) {
                float2 slope = ollin_ellipse_slope(p, abE);
                band = ollin_band_share(s, hw, abs(float2(dot(jx, slope), dot(jy, slope))));
            }
        }
    }
    float fillShare = 0.0;
    float ringShare = 0.0;
    for (int k = first; k < last; ++k) {
        float2 radius = k == 0 ? abE : (k == 1 ? outer : inner);
        float c = ollin_unit_disc_coverage(p / radius, 0.5 * jx / radius, 0.5 * jy / radius);
        fillShare = k == 0 ? c : fillShare;
        ringShare += k == 1 ? c : (k == 2 ? -c : 0.0);
    }
    cover += (1.0 - tent) * fillShare * ((ab.x * ab.y) / (abE.x * abE.y));   // < 1 only when enlarged
    fillCov = perceptualCoverage(cover);
    float outline = (1.0 - ring) * band + ring * clamp(ringShare, 0.0, 1.0) * thin;
    strokeCov = outline > 0.0 ? perceptualCoverage(clamp(outline, 0.0, 1.0)) : 0.0;
}

// Coverage for a thin round-capped stroke (line / quadratic curve): `s` is the
// unsigned distance to the centerline, `hw` the half-weight. The footprint is the
// L2 gradient length, not fwidth: this is a unit-gradient distance field, so
// length(grad) is the true per-pixel step at any orientation, where fwidth's L1
// norm overshoots by up to sqrt(2) at 45 degrees and would fade a ~1px diagonal
// line as if it were sub-pixel. A sub-pixel-thin stroke keeps a ~1px footprint
// and scales by the width ratio (ink per unit length is proportional to width),
// so it fades smoothly from n to 0 with no minimum-width floor; the result is then
// remapped to perceptual coverage so the conserved ink reads evenly dark.
static inline float capsuleCoverage(float s, float hw) {
    float px = max(length(float2(dfdx(s), dfdy(s))), 1e-5);
    float hwE = max(hw, 0.5 * px);
    float c = clamp(0.5 - (s - hwE) / px, 0.0, 1.0) * min(hw / hwE, 1.0);
    return perceptualCoverage(c);
}

// Signed distance for the *closed region* shapes — every SDFShape except the open
// marks (capsule/line, the open/chord/pie arcs, the Bézier stroke), which have no
// interior to fill. This is the SDF-combinator VM's leaf evaluator
// (ShaderCombinator.metal): given a shape tag + the generic slots (read per shape
// exactly as SDFShape encodes them), it returns the signed distance at local point
// `p`. It mirrors the per-shape param decoding (Y-flips, recentering, insets) in
// ollin_sdf_coverage's region cases below; they are kept in sync deliberately, so a
// new region shape must be added in *both* places (here for combinators, the
// coverage switch for the single-shape draw).
static float ollin_sdf_distance(uint shape, float2 p, float2 size,
                                float2 param0, float2 param1, float2 param2, float extra) {
    switch (shape) {
    case 1u: {   // rounded box: extra = one radius, or param0/param1 = a radius
                 // per corner (top-left, top-right, bottom-right, bottom-left);
                 // the per-corner form is read only when a corner carries one,
                 // so every box drawn with one radius keeps its old distance.
        float4 rr = float4(param0, param1);
        return (dot(rr, float4(1.0)) > 0.0) ? sdRoundedBox(p, size, rr) : sdRoundBox(p, size, extra);
    }
    case 6u:     // isosceles triangle: apex at center, size = (base/2, height)
        return sdTriangleIsosceles(p, size);
    case 7u:     // regular polygon / star: size.x = outer radius. sdStar's native
                 // vertex points +Y (down in y-down space), so mirror Y.
        return sdStar(float2(p.x, -p.y), size.x, param0, param1, extra);
    case 8u: {   // point marker: size = (h, h); extra = kind; param0.x = arm half-width
        float h = size.x;
        float t = param0.x;
        uint kind = uint(extra + 0.5);
        if (kind == 0u) {          // square: side 2h
            return sdRoundBox(p, size, 0.0);
        } else if (kind == 1u) {   // diamond: a rhombus with diagonal 2h
            return sdRhombus(p, size);
        } else if (kind == 2u) {   // cross (+): arms reach ±h, half-width t
            return sdCross(p, float2(h, t), 0.0);
        }                          // x (✕): the sharp cross (+) rotated 45°
        const float k = 0.70710678;
        float2 q = float2((p.x - p.y) * k, (p.x + p.y) * k);
        return sdCross(q, float2(h * 1.41421356 - t, t), 0.0);
    }
    case 9u: {   // rhombus (diamond): inset by r and round by r to keep the footprint
        float r = extra;
        return sdRhombus(p, max(size - r, float2(1e-4))) - r;
    }
    case 10u: {  // vesica (pointed lens): param1.x flags a horizontal lens
        float2 q = (param1.x > 0.5) ? p.yx : p.xy;
        return sdVesica(q, param0.x, param0.y) - extra;
    }
    case 11u:    // moon (crescent)
        return sdMoon(p, param1.x, param0.x, param0.y) - extra;
    case 12u: {  // cross (plus): union of two rounded boxes (sharp inner notches)
        float L = size.x, w = param0.x, r = extra;
        return min(sdRoundBox(p, float2(L, w), r), sdRoundBox(p, float2(w, L), r));
    }
    case 13u:    // ring (filled annulus): the disk SDF turned into a band (opOnion)
        return abs(length(p) - param0.x) - param0.y;
    case 14u:    // trapezoid (symmetric in y)
        return sdTrapezoid(p, param0.x, param0.y, size.y);
    case 15u:    // parallelogram: flip Y so a positive skew leans the top edge +x
        return sdParallelogram(float2(p.x, -p.y), param0.x, size.y, extra);
    case 16u: {  // egg: flip Y (fat end down) and recenter on the quad
        float ra = param0.x, rb = param0.y;
        float A = 1.7320508 * (ra - rb) + rb;
        float yc = (A - ra) * 0.5;
        return sdEgg(float2(p.x, -p.y + yc), ra, rb);
    }
    case 17u: {  // heart: flip Y (lobes up) and recenter (unit center at y = 0.5538)
        float s = param0.x;
        float2 u = float2(p.x, -p.y) / s + float2(0.0, 0.5538);
        return sdHeart(u) * s;
    }
    case 18u:    // cut disk: flip Y so the flat edge faces down
        return sdCutDisk(float2(p.x, -p.y), param0.x, param0.y);
    case 19u: {  // uneven capsule: param1 = (cos, sin) into the axis frame; shift r1 end to origin
        float2 q = float2(p.x * param1.x - p.y * param1.y,
                          p.x * param1.y + p.y * param1.x);
        q.y += extra * 0.5;
        return sdUnevenCapsule(q, param0.x, param0.y, extra);
    }
    case 20u:    // horseshoe: flip Y so the opening faces down
        return sdHorseshoe(float2(p.x, -p.y), param0, extra, param1);
    case 21u: {  // parabola arch: flip Y so the curve peaks up; clip the open base
        float wi = param0.x, he = param0.y;
        float2 u = float2(p.x, he * 0.5 - p.y);
        return max(sdParabolaSegment(u, wi, he), -u.y);
    }
    case 22u:    // rounded X
        return sdRoundedX(p, param0.x, extra);
    case 23u: {  // blobby cross: evaluate the unit shape and rescale the distance
        float s = param0.x, he = param0.y;
        return sdBlobbyCross(p / s, he) * s;
    }
    case 24u: {  // tunnel / archway: recenter and flip Y so the rounded top faces up
        float2 wh = param0;
        float yc = (wh.x - wh.y) * 0.5;
        return sdTunnel(float2(p.x, yc - p.y), wh);
    }
    case 25u: {  // staircase: recenter and flip Y so it ascends upward to the right
        float2 wh = param0;
        float n = extra;
        float bx = wh.x * n, by = wh.y * n;
        float2 u = float2(p.x + bx * 0.5, by * 0.5 - p.y);
        return sdStairs(u, wh, n);
    }
    case 26u: {  // cool S: 180°-symmetric, so no Y flip needed
        float s = param0.x;
        return sdCoolS(p / s) * s;
    }
    case 27u:    // general triangle: param0/param1/param2 = the three corners
        return sdTriangle(p, param0, param1, param2);
    case 29u:    // oriented box: param0/param1 = centerline endpoints; extra = thickness
        return sdOrientedBox(p, param0, param1, extra);
    case 30u:    // oriented vesica: param0/param1 = tip endpoints; extra = waist half-width
        return sdOrientedVesica(p, param0, param1, extra);
    default:     // 0: ellipse / circle
        return sdEllipse(p, size);
    }
}

// The signed distance from the local point `p` to the painted edge of one
// analytic shape, in the shape's own units, negative inside: what a shader paint
// reads as `info.distance`. The region shapes read `ollin_sdf_distance`, onioned
// into their band when the shape is hollow (`bandWidth` > 0, the same fold
// regionFill applies); the open marks have no interior, so their edge is the
// rim of the ink they lay: the capsule and the Bezier (a line and a curve) are
// their centerline distance less the cap radius in `extra`, and the arcs are the
// pie wedge or the circular segment the fill paints (the open arc's stroke rides
// the segment's curved side). The slots are decoded exactly as the coverage
// switch below decodes them; a new shape joins both.
static float ollin_sdf_signed_edge(uint shape, float2 p, float2 size,
                                   float2 param0, float2 param1, float2 param2,
                                   float extra, float bandWidth) {
    float d;
    switch (shape) {
    case 2u: {   // capsule (a line): param0 = half-segment vector, extra = cap radius
        float2 pa = p + param0;
        float2 ba = param0 * 2.0;
        float h = clamp(dot(pa, ba) / max(dot(ba, ba), 1e-12), 0.0, 1.0);
        return length(pa - ba * h) - extra;
    }
    case 3u:
    case 4u:
    case 5u: {   // arcs: the same canonical frame the coverage uses
        float2 q = float2(p.x * param1.x - p.y * param1.y,
                          p.x * param1.y + p.y * param1.x);
        float ra = size.x;
        float2 sc = param0;
        if (shape == 5u) { return sdPie(q, sc, ra); }
        return max(length(q) - ra, ra * sc.y - q.y);
    }
    case 28u: {  // quadratic Bezier stroke: extra = half stroke width
        float t = 0.0;
        return sdBezier(p, param0, param1, param2, t) - extra;
    }
    default:
        d = ollin_sdf_distance(shape, p, size, param0, param1, param2, extra);
        break;
    }
    if (bandWidth > 0.0) { d = abs(d) - bandWidth * 0.5; }
    return d;
}

// Fill and stroke coverage of one analytic shape at the local point `p`, read
// from the instance's generic slots exactly as the vertex stage hands them over
// (`shape` is the low byte of the tag, `align` its alignment bits). `pathT` is the
// along-path coordinate a gradient paint may ask for: region shapes sweep once
// around their center (0 at 12 o'clock, clockwise, computed only when
// `wantsPathT`), and the capsule and Bezier overwrite it with their true path
// parameter. The single-shape fragment calls this, and so does the page a sketch
// exports to (where it crosses to GLSL by the shader rewriter), so the shapes
// draw from one text in both places.
static void ollin_sdf_coverage(uint shape, uint align, float2 p, float2 size,
                               float2 param0, float2 param1, float2 param2,
                               float strokeWidth, float extra, float bandWidth,
                               bool wantsPathT,
                               thread float &fillCov, thread float &strokeCov,
                               thread float &pathT) {
    float hw = strokeWidth * 0.5;
    // Stroke alignment: shift the stroke band inside (-hw) or outside (+hw) the
    // edge, or leave it centered (0). d is negative inside, positive outside.
    float strokeBias = (align == 1u) ? -hw : (align == 2u) ? hw : 0.0;
    fillCov = 0.0;
    strokeCov = 0.0;
    pathT = 0.0;
    if (wantsPathT) {
        pathT = fract(atan2(p.x, -p.y) * (1.0 / 6.283185307179586));
    }
    if (!kOllinDrawsShapes) {
        // A fragment built for solid disks alone carries no other shape's distance.
        diskCoverage(p, size, hw, strokeWidth, strokeBias, fillCov, strokeCov);
        return;
    }

    switch (shape) {
    case 1u: {   // rounded box (one radius in extra, or one per corner in param0/param1)
        float4 rr = float4(param0, param1);
        float d = (dot(rr, float4(1.0)) > 0.0) ? sdRoundedBox(p, size, rr) : sdRoundBox(p, size, extra);
        regionFill(d, bandWidth, hw, strokeWidth, strokeBias, fillCov, strokeCov);
        break;
    }
    case 6u:     // isosceles triangle: apex at center, size = (base/2, height)
        // Region coverage (inside-biased), so abutting triangles — the rotated
        // wedges that tile a cell — meet at full coverage and leave no seam.
        regionFill(sdTriangleIsosceles(p, size), bandWidth, hw, strokeWidth, strokeBias, fillCov, strokeCov);
        break;
    case 7u: {   // regular polygon / star: size.x = outer radius (= AABB extent)
        // sdStar's native vertex points along +Y, which is *down* in y-down space;
        // mirror Y so a vertex points up. Region coverage like the triangle/box.
        float d = sdStar(float2(p.x, -p.y), size.x, param0, param1, extra);
        regionFill(d, bandWidth, hw, strokeWidth, strokeBias, fillCov, strokeCov);
        break;
    }
    case 8u: {   // point marker: size = (h, h); extra = kind; param0.x = arm half-width
        float h = size.x;
        float t = param0.x;
        uint kind = uint(extra + 0.5);
        float d;
        if (kind == 0u) {          // square: side 2h
            d = sdRoundBox(p, size, 0.0);
        } else if (kind == 1u) {   // diamond: a rhombus with diagonal 2h
            d = sdRhombus(p, size);
        } else if (kind == 2u) {   // cross (+): arms reach ±h, half-width t
            d = sdCross(p, float2(h, t), 0.0);
        } else {                   // x (✕): the sharp cross (+) rotated 45°
            const float k = 0.70710678;   // cos 45° = sin 45°
            float2 q = float2((p.x - p.y) * k, (p.x + p.y) * k);
            d = sdCross(q, float2(h * 1.41421356 - t, t), 0.0);   // arm length set so the X still spans 2h
        }
        // Region coverage (fill-only — strokeWidth is 0 on the point path).
        regionFill(d, bandWidth, hw, strokeWidth, strokeBias, fillCov, strokeCov);
        break;
    }
    case 2u: {   // capsule (a line): solid fill in fillColor, round caps
        // Centered AA keeps the line ~strokeWidth wide (it doesn't tile, so the
        // inside bias the region fills use isn't needed here). param0 is the
        // half-segment vector; extra is the cap radius (half the weight). A
        // sub-pixel width keeps a ~1px footprint and scales alpha linearly by the
        // width ratio (a line's ink per unit length ∝ width), so a thin line
        // fades smoothly instead of vanishing or snapping to 1px.
        // Area-conserving coverage via the L2 gradient footprint (orientation-
        // invariant — see capsuleCoverage). param0 = half-segment vector; extra =
        // cap radius (half the weight). The segment math is inlined (same form
        // as sdSegment) so the closest-point parameter doubles as the line's
        // along-path coordinate for a gradient stroke.
        float2 pa = p + param0;             // p - a, with a = -param0
        float2 ba = param0 * 2.0;           // b - a
        float h = clamp(dot(pa, ba) / max(dot(ba, ba), 1e-12), 0.0, 1.0);
        float s = length(pa - ba * h);
        pathT = h;
        fillCov = capsuleCoverage(s, extra);
        break;
    }
    case 3u:     // arc, open
    case 4u:     // arc, chord
    case 5u: {   // arc, pie
        // Rotate the local point so the arc's bisector points to +Y (param1 =
        // (cos, sin) of the rotation), then evaluate in that canonical frame.
        // param0 = (sin, cos) of the half-aperture; size.x = radius.
        float2 q = float2(p.x * param1.x - p.y * param1.y,
                          p.x * param1.y + p.y * param1.x);
        float ra = size.x;
        float2 sc = param0;
        if (shape == 5u) {
            // pie: filled wedge; the stroke band traces its whole outline (the
            // two radii and the arc).
            regionCoverage(sdPie(q, sc, ra), hw, strokeWidth, strokeBias, fillCov, strokeCov);
        } else {
            // chord & open share the circular-segment region for the fill: inside
            // the disk and on the arc side of the chord (the chord lies at
            // q.y = ra * sc.y, the line through the two arc endpoints).
            float dSeg = max(length(q) - ra, ra * sc.y - q.y);
            if (shape == 4u) {
                // chord: the stroke traces the segment outline (curve + chord).
                regionCoverage(dSeg, hw, strokeWidth, strokeBias, fillCov, strokeCov);
            } else {
                // open: fill the segment, but stroke only the curve via the
                // thick-arc band, so the chord stays open (matches ArcMode.open).
                float aa = max(fwidth(dSeg), 1e-5);
                fillCov = 1.0 - smoothstep(0.0, aa, dSeg);
                if (strokeWidth > 0.0) {
                    float dArc = sdArc(q, sc, ra, hw);
                    float aaA = max(fwidth(dArc), 1e-5);
                    strokeCov = 1.0 - smoothstep(0.0, aaA, dArc);
                }
            }
        }
        break;
    }
    case 9u: {   // rhombus (diamond): size = (w/2, h/2) AABB; extra = corner radius.
        // Inset the core by r and round by r, so the rounded shape keeps the
        // (w, h) footprint (its tips still reach the size box). Region coverage
        // (inside-biased) so a tiled diamond grid leaves no seam.
        float r = extra;
        float d = sdRhombus(p, max(size - r, float2(1e-4))) - r;
        regionFill(d, bandWidth, hw, strokeWidth, strokeBias, fillCov, strokeCov);
        break;
    }
    case 10u: {  // vesica (pointed lens): param0 = (circle radius, center offset);
                 // param1.x = 1 for a horizontal lens; extra = corner radius (rounds
                 // the tips). The builder insets so rounding keeps the footprint.
        float2 q = (param1.x > 0.5) ? p.yx : p.xy;
        float d = sdVesica(q, param0.x, param0.y) - extra;
        regionFill(d, bandWidth, hw, strokeWidth, strokeBias, fillCov, strokeCov);
        break;
    }
    case 11u: {  // moon (crescent): param0 = (outer radius, inner radius);
                 // param1.x = offset; extra = corner radius (rounds the cusps).
        float d = sdMoon(p, param1.x, param0.x, param0.y) - extra;
        regionFill(d, bandWidth, hw, strokeWidth, strokeBias, fillCov, strokeCov);
        break;
    }
    case 12u: {  // cross (plus): size.x = arm half-length (AABB); param0.x = arm
                 // half-width; extra = corner radius. Union of two rounded boxes,
                 // so the outer corners round (radius r) and the inner notches stay
                 // sharp — the usual rounded-plus look.
        float L = size.x;
        float w = param0.x;
        float r = extra;
        float d = min(sdRoundBox(p, float2(L, w), r), sdRoundBox(p, float2(w, L), r));
        regionFill(d, bandWidth, hw, strokeWidth, strokeBias, fillCov, strokeCov);
        break;
    }
    case 13u: {  // ring (filled annulus): param0 = (mid radius, half thickness).
                 // The disk SDF turned into a band (opOnion); fill only.
        float d = abs(length(p) - param0.x) - param0.y;
        regionFill(d, bandWidth, hw, strokeWidth, strokeBias, fillCov, strokeCov);
        break;
    }
    case 14u: {  // trapezoid: param0 = (top half-width, bottom half-width);
                 // size.y = half-height. Symmetric in y, so no flip needed.
        float d = sdTrapezoid(p, param0.x, param0.y, size.y);
        regionFill(d, bandWidth, hw, strokeWidth, strokeBias, fillCov, strokeCov);
        break;
    }
    case 15u: {  // parallelogram: param0.x = base half-width; size.y = half-height;
                 // extra = skew. Flip Y so a positive skew leans the top edge +x.
        float d = sdParallelogram(float2(p.x, -p.y), param0.x, size.y, extra);
        regionFill(d, bandWidth, hw, strokeWidth, strokeBias, fillCov, strokeCov);
        break;
    }
    case 16u: {  // egg: param0 = (bottom radius ra, top radius rb), ra >= rb.
                 // Flip Y (fat end down) and recenter on the quad: the native
                 // shape spans y in [-ra, A] with A the apex, center yc.
        float ra = param0.x, rb = param0.y;
        float A = 1.7320508 * (ra - rb) + rb;
        float yc = (A - ra) * 0.5;
        float d = sdEgg(float2(p.x, -p.y + yc), ra, rb);
        regionFill(d, bandWidth, hw, strokeWidth, strokeBias, fillCov, strokeCov);
        break;
    }
    case 17u: {  // heart: param0.x = unit->local scale. Flip Y (lobes up) and
                 // recenter (the unit heart's center sits at y = 0.5538).
        float s = param0.x;
        float2 u = float2(p.x, -p.y) / s + float2(0.0, 0.5538);
        float d = sdHeart(u) * s;
        regionFill(d, bandWidth, hw, strokeWidth, strokeBias, fillCov, strokeCov);
        break;
    }
    case 18u: {  // cut disk: param0 = (radius, cut height h). Flip Y so the flat
                 // edge faces down (-y) and the dome bulges up; a positive cut
                 // raises the chord toward the dome, keeping a smaller cap.
        float d = sdCutDisk(float2(p.x, -p.y), param0.x, param0.y);
        regionFill(d, bandWidth, hw, strokeWidth, strokeBias, fillCov, strokeCov);
        break;
    }
    case 19u: {  // uneven capsule: param0 = (r1, r2); param1 = (cos, sin) of the
                 // rotation into the capsule's axis frame (+y from a to b);
                 // extra = end-to-end length. Shift the r1 end to the orig
        float2 q = float2(p.x * param1.x - p.y * param1.y,
                          p.x * param1.y + p.y * param1.x);
        q.y += extra * 0.5;
        float d = sdUnevenCapsule(q, param0.x, param0.y, extra);
        regionFill(d, bandWidth, hw, strokeWidth, strokeBias, fillCov, strokeCov);
        break;
    }
    case 20u: {  // horseshoe: param0 = (cos, sin) half-gap; param1 = (cap half-len,
                 // half-thick); extra = mid radius. Flip Y so the opening faces down.
        float d = sdHorseshoe(float2(p.x, -p.y), param0, extra, param1);
        regionFill(d, bandWidth, hw, strokeWidth, strokeBias, fillCov, strokeCov);
        break;
    }
    case 21u: {  // parabola arch: param0 = (top half-width wi, height he). Flip Y so
                 // the curve peaks up; clip the open base with the y >= 0 half-plane.
        float wi = param0.x, he = param0.y;
        float2 u = float2(p.x, he * 0.5 - p.y);
        float d = max(sdParabolaSegment(u, wi, he), -u.y);
        regionFill(d, bandWidth, hw, strokeWidth, strokeBias, fillCov, strokeCov);
        break;
    }
    case 22u: {  // rounded X: param0.x = arm reach w; extra = arm half-width r.
        float d = sdRoundedX(p, param0.x, extra);
        regionFill(d, bandWidth, hw, strokeWidth, strokeBias, fillCov, strokeCov);
        break;
    }
    case 23u: {  // blobby cross: param0 = (scale s, blobbiness he). Evaluate the
                 // unit shape and rescale the distance.
        float s = param0.x, he = param0.y;
        float d = sdBlobbyCross(p / s, he) * s;
        regionFill(d, bandWidth, hw, strokeWidth, strokeBias, fillCov, strokeCov);
        break;
    }
    case 24u: {  // tunnel / archway: param0 = (half-width wh.x, wall height wh.y).
                 // Recenter on the quad and flip Y so the rounded top faces up.
        float2 wh = param0;
        float yc = (wh.x - wh.y) * 0.5;
        float d = sdTunnel(float2(p.x, yc - p.y), wh);
        regionFill(d, bandWidth, hw, strokeWidth, strokeBias, fillCov, strokeCov);
        break;
    }
    case 25u: {  // staircase: param0 = (step width, step height); extra = step count.
                 // Recenter on the quad and flip Y so it ascends upward to the right.
        float2 wh = param0;
        float n = extra;
        float bx = wh.x * n, by = wh.y * n;
        float2 u = float2(p.x + bx * 0.5, by * 0.5 - p.y);
        float d = sdStairs(u, wh, n);
        regionFill(d, bandWidth, hw, strokeWidth, strokeBias, fillCov, strokeCov);
        break;
    }
    case 26u: {  // cool S: param0.x = scale. 180°-symmetric, so no Y flip needed.
        float s = param0.x;
        float d = sdCoolS(p / s) * s;
        regionFill(d, bandWidth, hw, strokeWidth, strokeBias, fillCov, strokeCov);
        break;
    }
    case 27u: {  // general triangle: param0/param1/param2 = the three corners,
                 // relative to center. Region coverage like the isosceles form.
        float d = sdTriangle(p, param0, param1, param2);
        regionFill(d, bandWidth, hw, strokeWidth, strokeBias, fillCov, strokeCov);
        break;
    }
    case 28u: {  // quadratic Bézier stroke: param0/param1/param2 = (start, control,
                 // end) relative to center; extra = half stroke width; fill = stroke
                 // color. Stroke-only (a curve has no interior), so it uses the
                 // capsule's centered, area-conserving fade rather than regionFill —
                 // a sub-pixel-thin curve fades by width instead of vanishing.
        float t = 0.0;
        float s = sdBezier(p, param0, param1, param2, t);
        pathT = t;
        fillCov = capsuleCoverage(s, extra);   // same coverage as the line
        break;
    }
    case 29u: {  // oriented box: param0/param1 = centerline endpoints (rel. center);
                 // extra = thickness. Region coverage like the rounded box.
        float d = sdOrientedBox(p, param0, param1, extra);
        regionFill(d, bandWidth, hw, strokeWidth, strokeBias, fillCov, strokeCov);
        break;
    }
    case 30u: {  // oriented vesica: param0/param1 = tip endpoints (rel. center);
                 // extra = waist half-width. Region coverage like the vesica.
        float d = sdOrientedVesica(p, param0, param1, extra);
        regionFill(d, bandWidth, hw, strokeWidth, strokeBias, fillCov, strokeCov);
        break;
    }
    default:     // 0: ellipse / circle / point
        // Solid disks use area-conserving coverage (smooth sub-pixel dots); a
        // hollow disk is an elliptical ring, so onion the ellipse SDF instead.
        if (bandWidth > 0.0) {
            regionFill(sdEllipse(p, size), bandWidth, hw, strokeWidth, strokeBias, fillCov, strokeCov);
        } else if (kOllinDrawsDisks) {
            diskCoverage(p, size, hw, strokeWidth, strokeBias, fillCov, strokeCov);
        }
        break;
    }
}
// OLLIN_LIB_END shapes

// Resolve one paint slot to linear straight-alpha color at this fragment. A
// solid slot (kind 0) carries an sRGB color, linearized here. A gradient slot carries geometry relative to the shape center
// (the space `p` lives in), mapped to t and sampled from `row` of the gradient
// strip, an sRGB texture, so the sample comes back linear with no extra math.
// `pathT` is the along-path coordinate (kind 3): the curve parameter on a
// capsule/Bézier, a sweep around the shape's own center on region shapes. The
// conic (kind 4) is that sweep about a center the sketch chose, starting at
// the angle it chose (measured from three o'clock, turning clockwise, like
// every other angle here) and wrapping once around.
static float4 resolvePaint(float4 slot, uint kind, float row, float2 p, float pathT,
                           texture2d<float> gradients, sampler gradientSampler) {
    if (kind == 0u) { return float4(srgbToLinear(slot.rgb), slot.a); }
    // A shader slot (kind 5) is shaded by the paint pipeline, never here; a
    // frame that reaches this fragment with one paints it a flat middle gray
    // rather than reading the strip at a row that was never baked.
    if (kind == 5u) { return float4(float3(srgbToLinear(0.5)), 1.0); }
    float t;
    if (kind == 1u) {            // linear: slot = (start.xy, end.xy)
        float2 d = slot.zw - slot.xy;
        t = dot(p - slot.xy, d) / max(dot(d, d), 1e-12);
    } else if (kind == 2u) {     // radial: slot = (center.xy, radius, –)
        t = length(p - slot.xy) / max(slot.z, 1e-6);
    } else if (kind == 4u) {     // conic: slot = (center.xy, start angle, –)
        float2 d = p - slot.xy;
        t = fract((atan2(d.y, d.x) - slot.z) * (1.0 / 6.283185307179586));
    } else {                     // along-path
        t = pathT;
    }
    float w = float(gradients.get_width());
    float u = (clamp(t, 0.0, 1.0) * (w - 1.0) + 0.5) / w;
    float v = (row + 0.5) / float(gradients.get_height());
    return gradients.sample(gradientSampler, float2(u, v));
}

fragment float4 ollin_sdf_fragment(SDFOut in [[stage_in]],
                                   texture2d<float> gradients [[texture(0)]],
                                   sampler gradientSampler [[sampler(0)]]) {
    float2 p = in.local;
    float fillCov = 0.0;
    float strokeCov = 0.0;
    float pathT = 0.0;
    ollin_sdf_coverage(in.shape, in.align, p, in.size, in.param0, in.param1, in.param2,
                       in.strokeWidth, in.extra, in.bandWidth,
                       in.fillKind == 3u || in.strokeKind == 3u,
                       fillCov, strokeCov, pathT);

    // Resolve each slot to linear straight-alpha (a solid color linearized, a
    // gradient sampled at this fragment), composite stroke over fill in
    // premultiplied *linear* space, then return straight-alpha linear so the same
    // source-over blend as the solid pipeline applies. The present pass tone-maps,
    // dithers, and sRGB-encodes the resolved float intermediate (see finalizeColor).
    float4 fillPaint = resolvePaint(in.fillColor, in.fillKind, in.fillRow,
                                    p, pathT, gradients, gradientSampler);
    float4 strokePaint = resolvePaint(in.strokeColor, in.strokeKind, in.strokeRow,
                                      p, pathT, gradients, gradientSampler);
    float fillA = fillPaint.a * fillCov;
    float strokeA = strokePaint.a * strokeCov;

    float3 premul = strokePaint.rgb * strokeA + fillPaint.rgb * fillA * (1.0 - strokeA);
    float a = strokeA + fillA * (1.0 - strokeA);
    // Discard rather than return nothing: the quad covers the shape with a
    // margin, and under `depth(at:)` a returned fragment writes the mark's depth
    // there, so a transparent corner hid whatever sat behind it (a ring cut by
    // its neighbor's square). Discarding writes neither color nor depth.
    if (a <= 0.0) { discard_fragment(); }
    return ollin_blend_ready(float4(premul / a, a));
}

