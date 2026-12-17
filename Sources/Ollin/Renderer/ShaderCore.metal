// Ollin shader library: the 2D core pipelines (solid / fringe / image / glyph /
// depth-scene) plus the present-pass dither. Concatenated after OllinShaderLib,
// which provides the preamble, the shared CPU/GPU structs, and the color / hash
// helpers this segment uses. See MetalRenderer.loadLibrary / composeShaderSource.

// What this segment builds on. The resolver reads each one in ahead of this file
// and only once, so the segment list itself carries no order (see ShaderIncludes).
#include "OllinShaderLib.metal"

// Inline ray tracing for point-light shadows, compiled in only when the device
// supports tracing from the render stages (`OLLIN_RT_SHADOWS`, spliced in by
// MetalRenderer.composeShaderSource from `device.supportsRaytracing`). On a device
// without it the symbol is 0 and every block below drops out, leaving the
// shadow-map (mid-point cube) path byte-identical.
#ifndef OLLIN_RT_SHADOWS
#define OLLIN_RT_SHADOWS 0
#endif
#if OLLIN_RT_SHADOWS
#include <metal_raytracing>
using namespace metal::raytracing;
#endif

// Mesh pipelines (the ShaderStrands segment's [[object]]/[[mesh]] stages).
// Every Apple-silicon and mac2 GPU on this macOS floor compiles it; building
// a mesh pipeline is the gated step, not the include.
#include <metal_mesh>

// MARK: - Present-pass dithering
//
// A small triangular-PDF dither is applied in the output (sRGB) space, just
// before the hardware quantizes to 8 bits, to break up the banding smooth
// gradients otherwise show. It's a deterministic function of pixel position, so
// renders stay reproducible (snapshot tests). The color conversions and hash it
// builds on (srgbToLinear / linearToSrgb / hash12) live in OllinShaderLib.

// OLLIN_LIB_BEGIN present
// Triangular-PDF dither in [-1, 1]: the difference of two uniform samples, the
// right noise shape for de-banding a quantizer.
static inline float ditherTriangle(float2 fragCoord) {
    return hash12(fragCoord) - hash12(fragCoord + 17.0);
}

// The dither on an encoded color: up to one level each way, scaled down within
// a level of black or white so it never reaches past that end. Exact black and
// exact white stay exact (a picture of only 0 and 1 stays two-level, and a black
// ground carries no noise into a video encoder), and a value near an end never
// leans on the clamp, which pushed it inward. At an end the reach is 0.3 of a
// level, under the 0.4 at which the 8-bit sRGB encode already rounds black up
// (measured on Apple silicon). Where the reach is a whole level the step is
// added as it is, never multiplied by 1: the compiler reorders that product,
// and the reordered rounding moved one value in five hundred by a level.
static inline float3 ditherEncoded(float3 enc, float2 fragCoord) {
    float3 reach = clamp(min(enc, 1.0 - enc) * 255.0 + 0.3, 0.0, 1.0);
    float3 step = float3(ditherTriangle(fragCoord) * (1.0 / 255.0));
    return clamp(enc + select(step * reach, step, reach >= 1.0), 0.0, 1.0);
}

// Apply the dither to a linear straight-alpha color in 8-bit sRGB output space,
// returning linear (the sRGB target re-encodes, so the round-trip lands the
// dither exactly where the quantization happens).
static inline float4 finalizeColor(float4 linearColor, float2 fragCoord) {
    float3 enc = ditherEncoded(linearToSrgb(linearColor.rgb), fragCoord);
    return float4(srgbToLinear(enc), linearColor.a);
}

// OLLIN_LIB_END present

// One pipeline draws everything for now: solid-color 2D triangles. Fills
// (triangle fans) and strokes (triangle-strip annuli) are both tessellated on
// the CPU into triangles and fed through here. Anti-aliasing of the triangle
// path comes from the MTKView's MSAA, so the shaders themselves stay trivial.

struct VertexOut {
    float4 position [[position]];
    float4 color;
    float2 canvas;       // the vertex in canvas points (after a replay transform), read
                         // by the shader-paint fragment as `info.position`; unread here
};

vertex VertexOut ollin_vertex(uint vertexID [[vertex_id]],
                              const device OllinVertex *vertices [[buffer(0)]],
                              constant Uniforms &uniforms [[buffer(1)]]) {
    OllinVertex v = vertices[vertexID];

    // A retained batch replaying under a draw-time CTM: the recorded canvas-space
    // position moves as a unit. The flag is 0 outside a retained replay, so the
    // ordinary path's arithmetic is untouched.
    float2 p = v.position;
    if (uniforms.batchTransformed != 0.0) {
        p = (uniforms.batchTransform * float3(p, 1.0)).xy;
    }

    // Map top-left / y-down point coordinates into clip space [-1, 1],
    // flipping Y so that y grows downward on screen (top-left-origin convention).
    float2 ndc;
    ndc.x = (p.x / uniforms.viewport.x) * 2.0 - 1.0;
    ndc.y = 1.0 - (p.y / uniforms.viewport.y) * 2.0;

    VertexOut out;
    out.position = float4(ndc, uniforms.clipDepth, 1.0);
    out.color = v.color;
    out.canvas = p;
    return out;
}

fragment float4 ollin_fragment(VertexOut in [[stage_in]]) {
    // Linearize the sRGB tone and let the blend state composite it in linear light.
    // Output goes to the linear rgba16Float intermediate; the present pass
    // tone-maps, dithers, and sRGB-encodes to the drawable (see finalizeColor).
    float3 lin = srgbToLinear(in.color.rgb);
    return ollin_blend_ready(float4(lin, in.color.a));
}

// Clip-region pipelines (stencil clipping, see `withClip`). Both draw with the
// color write mask empty: only the stencil op has any effect. The clip *push*
// rasterizes the region's fill triangles through `ollin_vertex` above; the clip
// *pop* covers the frame with one fullscreen triangle so the popped level
// decrements back everywhere it was raised.
fragment float4 ollin_clip_fragment(VertexOut in [[stage_in]]) {
    return float4(0.0);
}

vertex VertexOut ollin_clip_cover_vertex(uint vertexID [[vertex_id]]) {
    float2 corners[3] = { float2(-1.0, -1.0), float2(3.0, -1.0), float2(-1.0, 3.0) };
    VertexOut out;
    out.position = float4(corners[vertexID], 0.0, 1.0);
    out.color = float4(0.0);
    out.canvas = float2(0.0);
    return out;
}

// OLLIN_LIB_BEGIN fringe
// The coverage below which a stroke's fragment is dropped: under anything a
// frame can show, over what single precision leaves at a pixel an edge only
// touches.
constant float kOllinNoCoverage = 1e-4;

// The share of a pixel on the inner side of one straight edge. `e` is how far
// inside the edge the pixel's center sits, in fringe widths with one half on
// the edge itself, and `g` how much `e` changes over one pixel along each
// screen axis, signs dropped. Across the edge a pixel's extent is a trapezoid
// (a box seen edge on, a triangle seen corner on), and this is the part of it
// past the line: exact at any angle and under any transform, and exactly zero
// at a pixel the edge only touches. Why this edge and not a crisper one is in
// ARCHITECTURE.md, under "What the ribbon carries".
static inline float ollin_edge_share(float e, float2 g) {
    float a = max(0.5 * max(g.x, g.y), 1e-12);
    float b = 0.5 * min(g.x, g.y);
    float x = abs(e - 0.5);
    float beyond = 0.0;
    if (x < a + b) { beyond = (a + b - x) * (a + b - x) / max(8.0 * a * b, 1e-30); }
    if (x < a - b) { beyond = (a - x) / (2.0 * a); }
    return e >= 0.5 ? 1.0 - beyond : beyond;
}

// A stroke's coverage of this pixel, from the pair its vertices carry and the
// pair's steps over one pixel across and down the screen. With the second
// number positive the pair is how far inside each of the stroke's two edges
// the pixel sits, and the coverage is what the first edge keeps of the pixel
// less what the second cuts off; with it negative (a join, a round cap, past a
// flat end) there is one edge. Both numbers carry the stroke's thinness, read
// back from their sum or from the second number, and the result is scaled by
// it, so a hairline lays the ink of its width.
static inline float ollin_fringe_share(float2 aa, float2 across, float2 down) {
    bool body = aa.y > 0.0;
    float thin = body ? min(0.5 * (aa.x + aa.y), 1.0) : -aa.y;
    float scale = 1.0 / max(thin, 1e-12);
    float share = ollin_edge_share(aa.x * scale, abs(float2(across.x, down.x)) * scale);
    if (body) { share += ollin_edge_share(aa.y * scale, abs(float2(across.y, down.y)) * scale) - 1.0; }
    return clamp(share * thin, 0.0, 1.0);
}

// The same from the pair alone. The steps are of the pair as it arrives, which
// is flat over a triangle, and never of a value decided per pixel: a neighbor
// in the 2x2 block the derivative reads can sit past a thin stroke's far edge,
// where the second number has run below zero and reads as the other case.
static inline float ollin_fringe_coverage(float2 aa) {
    return ollin_fringe_share(aa, dfdx(aa), dfdy(aa));
}

// The same for a ribbon vertex, which carries the first number and the
// ribbon's own coordinates; `off` is the pixel's signed offset from the
// centerline. Across a body or around a join the number falls off in step with
// the offset, and its mirror about the centerline is the second number: the
// slope of one against the other is exact, and needs no knowledge of the side.
// Past a flat end it falls off along the stroke instead, and is read as the
// one edge it is.
static inline float ollin_ribbon_coverage(float cov, float off) {
    float2 covStep = float2(dfdx(cov), dfdy(cov));
    float2 offStep = float2(dfdx(off), dfdy(off));
    float together = dot(covStep, offStep);
    float offStep2 = dot(offStep, offStep);
    if (together * together <= 0.6 * dot(covStep, covStep) * offStep2) {
        return ollin_fringe_share(float2(cov, -1.0), float2(covStep.x, 0.0), float2(covStep.y, 0.0));
    }
    float slope = together / max(offStep2, 1e-30);
    float2 otherStep = covStep - 2.0 * slope * offStep;
    return ollin_fringe_share(float2(cov, cov - 2.0 * slope * off),
                              float2(covStep.x, otherStep.x), float2(covStep.y, otherStep.y));
}
// OLLIN_LIB_END fringe

// Fringe-stroke pipeline (edge-expansion AA). A stroke is expanded CPU-side
// into a ribbon whose vertices carry, in `aa`, how far inside the stroke's
// edges they sit; the GPU interpolates the pair across the geometry and the
// fragment turns it into how much of each pixel the stroke covers
// (`ollin_fringe_coverage`), so the edge stays smooth at *any* angle with no
// fwidth of a distance field and no supersampling, and the ribbon's rim runs
// past the edge so that the multisample mask never cuts a pixel the stroke
// touches. The stroke's own color is carried in `color` (rgb + paint alpha).
// The fragment remaps coverage to perceptual alpha (so thin lines stay dark in
// linear light) and scales by the paint alpha kept linear (so translucent
// strokes composite correctly), the two channels kept separate.
struct FringeVertexOut {
    float4 position [[position]];
    float4 color;        // rgb = sRGB stroke color, a = paint alpha (a shader paint
                         // carries (u, v, along, distance) here instead; see OllinVertex)
    float coverage;      // `aa.x`: how far inside the stroke's nearer edge (a medium
                         // or a shader paint holds it to 0...1 as its coverage)
    float opacity;       // `aa.y`: on a plain stroke how far inside the opposite
                         // edge; under a shader paint a stroke opacity profile's value
                         // (the plain path folds that into color.a)
    float2 canvas;       // the vertex in canvas points, the shader-paint `info.position`
};

vertex FringeVertexOut ollin_fringe_vertex(uint vertexID [[vertex_id]],
                                           const device OllinVertex *vertices [[buffer(0)]],
                                           constant Uniforms &uniforms [[buffer(1)]]) {
    OllinVertex v = vertices[vertexID];
    // Retained-batch replay transform (see ollin_vertex). The fringe's ~1px AA
    // band was expanded at record time, so a scaling replay scales it with the
    // stroke, exactly like scaling any baked geometry.
    float2 p = v.position;
    if (uniforms.batchTransformed != 0.0) {
        p = (uniforms.batchTransform * float3(p, 1.0)).xy;
    }
    float2 ndc;
    ndc.x = (p.x / uniforms.viewport.x) * 2.0 - 1.0;
    ndc.y = 1.0 - (p.y / uniforms.viewport.y) * 2.0;
    FringeVertexOut out;
    out.position = float4(ndc, uniforms.clipDepth, 1.0);
    out.color = v.color;
    out.coverage = v.aa.x;
    out.opacity = v.aa.y;
    out.canvas = p;
    return out;
}

fragment float4 ollin_fringe_fragment(FringeVertexOut in [[stage_in]]) {
    float cover = ollin_fringe_coverage(float2(in.coverage, in.opacity));
    // The rim past the stroke's edge carries no coverage. Discarded rather than
    // returned empty, so under `depth(at:)` it writes no depth there either.
    if (cover <= kOllinNoCoverage) { discard_fragment(); }
    float a = in.color.a * perceptualCoverage(cover);
    return ollin_blend_ready(float4(srgbToLinear(in.color.rgb), a));
}

// Ribbon runs (a stroke under a shader paint or a stroke medium): the fringe
// vertex above plus the ribbon's own coordinates, read from a second 32-byte slot
// the expander's caller writes beside each vertex (see OllinVertex). The vertex
// stage is the fringe one's twin over the pair, so a ribbon run is placed exactly
// as a plain stroke is; only what reaches the fragment grows.
struct RibbonVertexOut {
    float4 position [[position]];
    float4 color;        // the fringe vertex's color (or a shader paint's uv, along, distance)
    float coverage;      // AA fringe coverage
    float opacity;       // a shader paint's opacity profile (see FringeVertexOut)
    float2 canvas;       // the vertex in canvas points
    float arcLength;     // distance along the path, in its own units
    float across;        // signed place across the width, +-1 at the true edge
    float halfWidth;     // the local half-width, in the path's units
    float along;         // 0...1 fraction along the path
    float seed [[flat]];     // a per-stroke seed
    float length [[flat]];   // the path's whole length
};

vertex RibbonVertexOut ollin_ribbon_vertex(uint vertexID [[vertex_id]],
                                           const device OllinVertex *vertices [[buffer(0)]],
                                           constant Uniforms &uniforms [[buffer(1)]]) {
    OllinVertex v = vertices[2u * vertexID];
    OllinVertex r = vertices[2u * vertexID + 1u];
    // Retained-batch replay transform (see ollin_vertex).
    float2 p = v.position;
    if (uniforms.batchTransformed != 0.0) {
        p = (uniforms.batchTransform * float3(p, 1.0)).xy;
    }
    float2 ndc;
    ndc.x = (p.x / uniforms.viewport.x) * 2.0 - 1.0;
    ndc.y = 1.0 - (p.y / uniforms.viewport.y) * 2.0;
    RibbonVertexOut out;
    out.position = float4(ndc, uniforms.clipDepth, 1.0);
    out.color = v.color;
    out.coverage = v.aa.x;
    out.opacity = v.aa.y;
    out.canvas = p;
    out.arcLength = r.aa.x;
    out.across = r.aa.y;
    out.halfWidth = r.color.x;
    out.seed = r.color.y;
    out.along = r.color.z;
    out.length = r.color.w;
    return out;
}

// MARK: - Textured quads (images)
//
// One pipeline samples a 2D texture over a quad whose four corners arrive already
// transformed into sketch space (the CTM is applied on the CPU, like the solid
// path). The texture holds each texel's light times its coverage under the sRGB
// curve (see Image.texture(for:) and ImageStorage.swift), which the sampler
// decodes, so the image pipeline blends premultiplied (source factor .one); see
// makePipeline in MetalRenderer.

struct ImageOut {
    float4 position [[position]];
    float2 uv;
    float4 tint;
};

// A textured quad's corner in clip space: the retained-batch replay transform
// (see ollin_vertex), then sketch space to the viewport.
static inline float4 ollin_quad_position(float2 position, constant Uniforms &uniforms) {
    float2 p = position;
    if (uniforms.batchTransformed != 0.0) {
        p = (uniforms.batchTransform * float3(p, 1.0)).xy;
    }
    float2 ndc;
    ndc.x = (p.x / uniforms.viewport.x) * 2.0 - 1.0;
    ndc.y = 1.0 - (p.y / uniforms.viewport.y) * 2.0;
    return float4(ndc, uniforms.clipDepth, 1.0);
}

// The plain quad: a picture read whole or through one part, atlas text, and the
// depth scene's backdrop.
vertex ImageOut ollin_image_vertex(uint vertexID [[vertex_id]],
                                   const device OllinImageVertex *vertices [[buffer(0)]],
                                   constant Uniforms &uniforms [[buffer(1)]]) {
    OllinImageVertex v = vertices[vertexID];
    ImageOut out;
    out.position = ollin_quad_position(v.position, uniforms);
    out.uv = v.uv;
    out.tint = v.tint;
    return out;
}

// A run of picture quads that each read a part of their own (cells of one
// sheet, drawn in a row, in one call). Each quad carries its part of the
// texture, the box of its corners' uvs, for the fragment to hold its reads
// inside. A run is whole quads of six vertices, the first and the third
// opposite corners (`Drawer.imageVertices`), so the box is read off those two.
struct ImageRunOut {
    float4 position [[position]];
    float2 uv;
    float4 tint;
    float4 part [[flat]];   // minU, minV, maxU, maxV of this quad
};

static inline ImageRunOut ollin_image_run_corner(uint vertexID, uint firstVertex,
                                                 const device OllinImageVertex *vertices,
                                                 constant Uniforms &uniforms) {
    OllinImageVertex v = vertices[vertexID];
    ImageRunOut out;
    out.position = ollin_quad_position(v.position, uniforms);
    out.uv = v.uv;
    out.tint = v.tint;
    uint corner = vertexID - (vertexID - firstVertex) % 6u;
    float2 a = vertices[corner].uv, b = vertices[corner + 2u].uv;
    out.part = float4(min(a, b), max(a, b));
    return out;
}

vertex ImageRunOut ollin_image_run_vertex(uint vertexID [[vertex_id]],
                                          uint firstVertex [[base_vertex]],
                                          const device OllinImageVertex *vertices [[buffer(0)]],
                                          constant Uniforms &uniforms [[buffer(1)]]) {
    return ollin_image_run_corner(vertexID, firstVertex, vertices, uniforms);
}

// The same quad for a part read as hard squares: beside its uv each corner carries
// where it stands in the part, 0 or 1 along each side, exactly.
struct ImageCellOut {
    float4 position [[position]];
    float2 uv;
    float2 corner;
    float4 tint;
    float4 part [[flat]];
};

vertex ImageCellOut ollin_image_cell_vertex(uint vertexID [[vertex_id]],
                                            uint firstVertex [[base_vertex]],
                                            const device OllinImageVertex *vertices [[buffer(0)]],
                                            constant Uniforms &uniforms [[buffer(1)]]) {
    ImageRunOut run = ollin_image_run_corner(vertexID, firstVertex, vertices, uniforms);
    ImageCellOut out;
    out.position = run.position;
    out.uv = run.uv;
    out.corner = select(float2(1.0), float2(0.0), run.uv == run.part.xy);
    out.tint = run.tint;
    out.part = run.part;
    return out;
}

// A read held to a part of the picture (a source rectangle), `part` its
// `minU, minV, maxU, maxV`: the read stays half a texel inside the part's
// edges, so the filter never reaches a neighbor's texels, which is the reading a
// picture cropped out first gets from its own clamped edge. The level is chosen
// from the quad's own coordinates, since the held ones stop moving at the edge
// and would ask for the sharpest level there.
static inline float4 ollin_image_held(texture2d<float> tex, sampler samp, float2 quadUV, float4 part) {
    float2 half_texel = 0.5 / float2(tex.get_width(), tex.get_height());
    float2 mid = 0.5 * (part.xy + part.zw);
    float2 uv = clamp(quadUV, min(part.xy + half_texel, mid), max(part.zw - half_texel, mid));
    return tex.sample(samp, uv, gradient2d(dfdx(quadUV), dfdy(quadUV)));
}

// Pictures read as hard squares (`imageSampling(.nearest)`).
//
// Each pixel of an enlarged picture covers the canvas pixels a rectangle drawn in
// its place would: a canvas pixel belongs to the square its center is in, and a
// center that lies exactly on the line between two squares belongs to the one to
// its right, or below it, which is the rasterizer's own rule for an edge. A
// sampler cannot keep such a rule. At one and a half times a picture's size one
// center in three falls on a line, and the sampler then goes whichever way the
// rounding of a coordinate took it, which is one way for a cell of a sheet and
// another for the same cell cropped out.
//
// So the square is found here, from a place counted in the picture's own pixels,
// and its texel is read by name. Before it is rounded the place is moved by a 256th
// of a canvas pixel, which is more than the error in it and less than anyone can
// see, so it decides the ties and nothing else. The move is the rasterizer's: to
// the right for a line that leans at all, whichever way, and down for a level one.
// It is asked of the lines between columns and of the lines between rows apart,
// since one step both right and down runs along half the lines of a picture turned
// an eighth of a turn. It is a move on the canvas and not in the picture, so a
// mirrored or a turned picture keeps the rule.
//
// The place is counted from the part's own corner (`corner` runs from 0 to 1 across
// the quad, `part` is the part of the texture it spans), and the whole pixels to
// that corner are added after the rounding. Counted from the sheet's corner, the
// fifteen-thousandth pixel of a wide sheet leaves a 32-bit number a thousandth of a
// pixel to say the rest in, and the move is lost in it.
constant float kOllinTieStep = 1.0 / 256.0;

struct PictureSquare {
    bool enlarged;   // whether the picture is drawn at its own size or larger here
    uint2 texel;     // the texel of the square this canvas pixel belongs to
};

// A side of a part, in texels. It arrives as a share of the sheet, and a whole
// number of texels comes back from that a hair to either side: one within that
// rounding is the whole number, and any other is where it says it is.
static inline float2 ollin_part_side(float2 share, float2 size) {
    float2 side = share * size, whole = round(side);
    return select(side, whole, abs(side - whole) <= size / 8388608.0);
}

// Whether a canvas pixel covers no more than one texel along any direction, from how
// far the place moves in one canvas pixel to the right and one down: the larger of
// the two stretches of that map, its larger singular value, which is compared
// squared. The room over one is for the rounding of a difference of two nearly
// equal numbers, which grows with the pixels the quad spans.
static inline bool ollin_reads_squares(float2 across, float2 down, float2 span) {
    float most = 1.0005 + max(abs(span.x), abs(span.y)) / 4194304.0;
    float a = length_squared(across), b = length_squared(down);
    return 0.5 * (a + b + length(float2(a - b, 2.0 * dot(across, down)))) <= most * most;
}

static inline PictureSquare ollin_picture_square(float2 size, float4 part, float2 corner) {
    float2 from = ollin_part_side(part.xy, size), to = ollin_part_side(part.zw, size);
    // A part thinner than that rounding is left where it says it is: both its sides
    // on one whole number would name the pixel past it.
    bool2 closed = from == to;
    from = select(from, part.xy * size, closed);
    to = select(to, part.zw * size, closed);
    float2 whole = floor(from), span = to - from;
    float2 across = dfdx(corner) * span, down = dfdy(corner) * span;
    // A line is level when the place along it stands still across the canvas, or
    // moves a thousandth of what it moves down it.
    float2 step = select(down, across, abs(across) > abs(down) / 1024.0);
    // Whole pixels first, and what is left over them exactly.
    float2 along = floor(corner * span);
    float2 square = whole + along + floor((from - whole) + fma(corner, span, -along) + step * kOllinTieStep);
    PictureSquare read;
    read.enlarged = ollin_reads_squares(across, down, span);
    // A part that begins or ends inside a pixel shows that pixel's share of its
    // square, and one narrower than a pixel is that pixel.
    read.texel = uint2(clamp(square, whole, max(whole, ceil(to) - 1.0)));
    return read;
}

// A sampled texel under the draw's tint. The texture is sRGB, so the sample is
// already linear and premultiplied; the tint is straight alpha: scale the color
// by the tint's (linearized) RGB, and scale the whole texel (color and alpha) by
// the tint's alpha, so the result stays premultiplied. White opaque = no change.
// No dither here: the source pixels are the image's own, and the premultiplied
// path would need it applied unpremultiplied.
static inline float4 ollin_image_tinted(float4 c, float4 tint) {
    c.rgb *= srgbToLinear(tint.rgb);
    c *= tint.a;
    if (c.a <= 0.0) {
        if (kOllinPlacesDepth) { discard_fragment(); }
        c.rgb = ollin_bare_light(c.rgb);
    }
    return c;
}

// The image fragment is three functions, one for each way a run reads its
// picture (`ImageHold`), since on this GPU a fragment costs what it carries: the
// whole picture, which is most draws and reads nothing but its texel; one part
// for the whole call; and a part a quad, whose per-pixel read of the quad's box
// is a fifth of the fragment on a quad that covers much of the canvas. The three
// after them read hard squares, split the same way for the same reason.

fragment float4 ollin_image_fragment(ImageOut in [[stage_in]],
                                     texture2d<float> tex [[texture(0)]],
                                     sampler samp [[sampler(0)]]) {
    float4 c = tex.sample(samp, in.uv);
    return ollin_blend_ready_premultiplied(ollin_image_tinted(c, in.tint));
}

fragment float4 ollin_image_part_fragment(ImageOut in [[stage_in]],
                                          texture2d<float> tex [[texture(0)]],
                                          sampler samp [[sampler(0)]],
                                          constant float4 &part [[buffer(0)]]) {
    float4 c = ollin_image_held(tex, samp, in.uv, part);
    return ollin_blend_ready_premultiplied(ollin_image_tinted(c, in.tint));
}

fragment float4 ollin_image_parts_fragment(ImageRunOut in [[stage_in]],
                                           texture2d<float> tex [[texture(0)]],
                                           sampler samp [[sampler(0)]]) {
    float4 c = ollin_image_held(tex, samp, in.uv, in.part);
    return ollin_blend_ready_premultiplied(ollin_image_tinted(c, in.tint));
}

fragment float4 ollin_image_squares_fragment(ImageOut in [[stage_in]],
                                             texture2d<float> tex [[texture(0)]],
                                             sampler samp [[sampler(0)]]) {
    PictureSquare read = ollin_picture_square(float2(tex.get_width(), tex.get_height()),
                                              float4(0.0, 0.0, 1.0, 1.0), in.uv);
    // The blend is the sampler's own, asked outside the choice so that it has its
    // footprint: handed the two steps instead, it settles on a sharper level under a
    // squeeze along a diagonal, and a picture drawn small reads alike under either.
    float4 blended = tex.sample(samp, in.uv);
    float4 c = read.enlarged ? tex.read(read.texel) : blended;
    return ollin_blend_ready_premultiplied(ollin_image_tinted(c, in.tint));
}

static inline float4 ollin_image_held_squares(texture2d<float> tex, sampler samp, float2 uv, float2 corner, float4 part) {
    PictureSquare read = ollin_picture_square(float2(tex.get_width(), tex.get_height()), part, corner);
    float4 held = read.enlarged ? float4(0.0) : ollin_image_held(tex, samp, uv, part);
    return read.enlarged ? tex.read(read.texel) : held;
}

fragment float4 ollin_image_part_squares_fragment(ImageCellOut in [[stage_in]],
                                                  texture2d<float> tex [[texture(0)]],
                                                  sampler samp [[sampler(0)]],
                                                  constant float4 &part [[buffer(0)]]) {
    float4 c = ollin_image_held_squares(tex, samp, in.uv, in.corner, part);
    return ollin_blend_ready_premultiplied(ollin_image_tinted(c, in.tint));
}

fragment float4 ollin_image_parts_squares_fragment(ImageCellOut in [[stage_in]],
                                                   texture2d<float> tex [[texture(0)]],
                                                   sampler samp [[sampler(0)]]) {
    float4 c = ollin_image_held_squares(tex, samp, in.uv, in.corner, in.part);
    return ollin_blend_ready_premultiplied(ollin_image_tinted(c, in.tint));
}

// MARK: - Depth scene (drawDepthScene)
//
// A backdrop quad that also primes the depth buffer from a depth map, so 2D drawn
// afterward (placed with a normalized depth(_:)) is occluded by the scene. Color
// at texture 0 (the backdrop, premultiplied linear like the image path), the depth
// map at texture 1. The fragment outputs per-pixel depth via [[depth(any)]], which
// the depth-test state writes; the rasterized vertex z is ignored.
//
// Two modes, selected by `in.tint.a`:
//  - normalized (a == 0): a gray map; `tint.r` is the whiteIsNear flag, and
//                         `tint.g` says what the texture holds: 0 the light of
//                         a layer or a live feed, 1 a picture's own numbers with
//                         their coverage in them.
//  - metric     (a == 1): an r32Float map of meters; `tint.r`/`.g` are the
//                         coefficients P/Q of ndc_z = P − Q/d (the perspective depth
//                         curve), so the feed shares the camera's metric depth.

struct DepthSceneOut {
    float4 color [[color(0)]];
    float  depth [[depth(any)]];
};

fragment DepthSceneOut ollin_depthscene_fragment(ImageOut in [[stage_in]],
                                                 texture2d<float> colorTex [[texture(0)]],
                                                 texture2d<float> depthTex [[texture(1)]],
                                                 sampler samp [[sampler(0)]],
                                                 constant OllinPeel &peel [[buffer(10), function_constant(kOllinPeel)]],
                                                 depth2d<float> peelDepth [[texture(29), function_constant(kOllinPeel)]]) {
    DepthSceneOut out;
    out.color = colorTex.sample(samp, in.uv);   // sRGB texture → already linear, premultiplied
    if (in.tint.a > 0.5) {
        // Metric: the texture holds raw meters (r32Float, no sRGB decode). A hole
        // (d ≤ 0) is infinitely far, so write the far plane (1.0) — it never occludes.
        float d = depthTex.sample(samp, in.uv).r;
        out.depth = (d > 0.0) ? clamp(in.tint.r - in.tint.g / d, 0.0, 1.0) : 1.0;
    } else {
        // Normalized: a picture's map arrives as the numbers it stores, so a
        // read between two texels lies between two depths. A layer holds light,
        // which is encoded again to the 0…1 value that was drawn. White is near
        // by default, then to clip-space depth (Metal NDC, 0 near … 1 far).
        float4 m = depthTex.sample(samp, in.uv);
        float v = in.tint.g < 0.5 ? linearToSrgb(m.rrr).x : m.r;
        out.depth = (in.tint.r > 0.5) ? (1.0 - v) : v;
    }
    // The hidden layer keeps only what lies behind the first layer, tested on the
    // depth the map gives (a picture has no slope of its own).
    if (kOllinPeel && ollin_peel_rejects(in.position.xy, out.depth, 1.0, peelDepth, peel)) {
        discard_fragment();
    }
    out.color = ollin_blend_ready_premultiplied(out.color);
    return out;
}

// MARK: - SDF glyph atlas (textMode(.atlas))
//
// The volume path for outline text. Each glyph is a textured quad sampling a
// single-channel SDF atlas (r8Unorm, NOT sRGB — it stores distance, not color),
// where 0.5 is the glyph edge and > 0.5 is inside. The fragment turns the sampled
// distance into screen-space anti-aliased coverage (fwidth) and emits the glyph's
// straight color scaled by it, so it blends by source alpha like the solid path.
// `tint` carries the fill color (vertex reuses ollin_image_vertex).

fragment float4 ollin_glyph_fragment(ImageOut in [[stage_in]],
                                     texture2d<float> atlas [[texture(0)]],
                                     sampler samp [[sampler(0)]]) {
    float sd = atlas.sample(samp, in.uv).r;   // normalized distance, 0.5 = edge
    float d = sd - 0.5;
    float aa = fwidth(d);
    float cov = (aa > 0.0) ? smoothstep(-aa, aa, d) : step(0.0, d);
    // Remap coverage to perceptual alpha so thin stems / small body text stay
    // evenly dark in linear light (the same carve-out strokes and dots use).
    cov = perceptualCoverage(clamp(cov, 0.0, 1.0));
    float3 lin = srgbToLinear(in.tint.rgb);
    // A glyph's quad is its atlas cell; the paper around the strokes writes
    // nothing, not even depth under `depth(at:)`.
    if (in.tint.a * cov <= 0.0) { discard_fragment(); }
    // Linear output to the float intermediate; the present pass finalizes.
    return ollin_blend_ready(float4(lin, in.tint.a * cov));
}

