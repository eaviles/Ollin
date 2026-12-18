// Ollin shader library (effects: the present / tone-map pass, the single-input
// filter families, and the basic generators), concatenated after ShaderCore
// (whose preamble and shared helpers it relies on) and compiled as one library,
// not on its own. See MetalRenderer.loadLibrary.

// What this segment builds on. The resolver reads each one in ahead of this file
// and only once, so the segment list itself carries no order (see ShaderIncludes).
#include "ShaderCore.metal"

// MARK: - Present / tone-map pass
//
// The frame's geometry is composited in a linear `rgba16Float` intermediate, so
// values can exceed 1.0 (additive light accumulation) and precision survives the
// many translucent blends an 8-bit target would band on. This final fullscreen
// pass reads that resolved intermediate and produces the displayable 8-bit sRGB
// drawable: scale by exposure, map HDR values into [0, 1] per the tone-map mode,
// then dither + sRGB-encode (finalizeColor) right at the 8-bit quantization — the
// single place de-banding dither is applied now that the geometry fragments
// output raw linear.

struct PresentOut {
    float4 position [[position]];
    float2 uv;
};

// One oversized triangle covering the viewport — no vertex buffer needed. uv has
// its V flipped so texel (0,0) lands top-left, matching the canvas (y-down).
vertex PresentOut ollin_present_vertex(uint vid [[vertex_id]]) {
    float2 p = float2((vid << 1) & 2, vid & 2);   // (0,0), (2,0), (0,2)
    PresentOut out;
    out.position = float4(p * 2.0 - 1.0, 0.0, 1.0);
    out.uv = float2(p.x, 1.0 - p.y);
    return out;
}

// The overlay pass's first draw: the finished frame, texel for texel, into every
// sample of the pass, so the overlay's geometry composites over it as the canvas
// geometry does over the clear, whatever its blend mode.
fragment float4 ollin_fx_copy(PresentOut in [[stage_in]],
                              texture2d<float> source [[texture(0)]],
                              sampler s [[sampler(0)]]) {
    return source.sample(s, in.uv);
}

// OLLIN_LIB_BEGIN present
// ACES filmic tone-map (Krzysztof Narkowicz's fitted curve, written from the
// published approximation): rolls highlights off smoothly instead of clipping.
static inline float3 toneMapACES(float3 x) {
    const float a = 2.51, b = 0.03, c = 2.43, d = 0.59, e = 0.14;
    return clamp((x * (a * x + b)) / (x * (c * x + d) + e), 0.0, 1.0);
}

// A hue-preserving tone map (the Khronos PBR Neutral curve, written from the
// published description) in three steps. A small black offset lifts the
// darkest channel toward zero, a fixed 0.04 above a knee at 0.08. The color's
// peak channel is then compressed above 0.76 by a rational curve that reaches
// 1 only at infinity, and the whole color is scaled by the same factor, so
// the ratios between its channels, which are its hue, hold. Last, the color
// is eased toward white by a share that grows with how much the peak was
// compressed, so a color far past the ceiling whitens the way an overexposed
// one does, while one under the knee is returned as it came.
static inline float3 toneMapNeutral(float3 x) {
    const float knee = 0.76;
    const float whitening = 0.15;
    float lowest = min(x.r, min(x.g, x.b));
    float offset = 0.04;
    if (lowest < 0.08) { offset = lowest - 6.25 * lowest * lowest; }
    x -= offset;
    float peak = max(x.r, max(x.g, x.b));
    if (peak < knee) { return x; }
    const float headroom = 1.0 - knee;
    float compressed = 1.0 - headroom * headroom / (peak + headroom - knee);
    x *= compressed / peak;
    float white = 1.0 - 1.0 / (whitening * (peak - compressed) + 1.0);
    return mix(x, float3(compressed), white);
}

// A tone curve over light that can be below zero in a channel, which is how a
// color outside sRGB is held. The curves are for light above zero: one fitted to
// a film's response turns a small negative into a large positive, and a P3 green
// into yellow. So the curve is handed what is above zero, and what is below is
// scaled by as much as the curve brought the brightest channel down, which keeps
// the channels' ratios and with them the color. Light with nothing below zero
// comes through as the curve alone has it.
static inline float3 toneMapped(float3 c, int mode) {
    float3 above = max(c, 0.0);
    float3 mapped = mode == 1 ? above / (1.0 + above)          // Reinhard: x / (1 + x), per channel
                  : mode == 2 ? toneMapACES(above)             // ACES filmic
                              : toneMapNeutral(above);         // hue-preserving
    float lowest = min(c.r, min(c.g, c.b));
    if (lowest >= 0.0) { return mapped; }
    float before = max(above.r, max(above.g, above.b));
    float after = max(mapped.r, max(mapped.g, mapped.b));
    return select(mapped, c * (before > 0.0 ? after / before : 1.0), c < 0.0);
}

// OLLIN_LIB_END present

// Linear sRGB (Rec. 709 primaries, D65) to linear Display P3 (D65). A change of
// primaries only, both being D65, so no chromatic adaptation and each row sums
// to 1: white maps to white exactly.
static inline float3 ollin_srgb_to_display_p3(float3 c) {
    return float3(dot(c, float3( 0.8224620,  0.1775380,  0.0)),
                  dot(c, float3( 0.0331942,  0.9668058,  0.0)),
                  dot(c, float3( 0.0170826,  0.0723974,  0.9105199)));
}

// The frame's coverage through the present. The canvas composites premultiplied
// over its clear color, so a see-through background leaves the resolved texture
// holding premultiplied color under a coverage alpha. A present that keeps the
// alpha (an export or a frame grab of such a canvas) carries it out; the
// window's present is opaque and writes 1.
static inline float ollin_present_alpha(float4 s, constant OllinPresentUniforms &u) {
    return u.keepsAlpha != 0 ? s.a : 1.0;
}

// Exposure and the tone map over one pixel, returning the straight color. With
// the alpha kept, the canvas's premultiplied color is divided by its coverage
// first, so a curve that bends the tone sees the color the sketch drew (a
// half-covered white stays white, not gray), and the finish puts the coverage
// back. Without it the color is read as it is, under alpha 1.
//
// With the alpha kept, a pixel can hold more light than coverage: marks added
// over a clear canvas sum their light and cover as ordinary marks do, so ten
// whites at a tenth are full white at 65% cover. A stored color cannot pass
// white, so written as it is that pixel would show 65% over black where the
// window shows white. The coverage is raised to hold the light instead (`a`
// comes back as the larger of the coverage and the brightest channel's light,
// up to 1, and the color as the light over it). This is done on the exposed
// light, before the curve: a curve bends a color past white back under it,
// which would hide the excess and leave the pixel dim, and raised first, a
// pixel whose light fills it is handed to the curve as the opaque present
// hands it, so the frame laid over black is the window's picture there under
// every tone map. A pixel whose color is within its coverage, which is every
// pixel of ordinary drawing, is not touched. The light is measured in the
// primaries it is stored in: a P3 red is past 1 in sRGB's and within its
// coverage in its own. A premultiplied picture of an output that keeps light
// past white stores that light under any coverage, and is not raised.
static inline float3 ollin_present_map(float3 c, thread float &a, constant OllinPresentUniforms &u) {
    // Light with no coverage at all (a glow in a texture a sketch made) is raised
    // the same way.
    bool bare = u.keepsAlpha != 0 && a <= 0.0;
    if (u.keepsAlpha != 0) c = bare ? ollin_bare_light(c) : c / a;
    c *= u.exposure;
    if (u.keepsAlpha != 0 && (bare || !(u.outputSpace == 3 && u.keepsAlpha == 1))) {
        float3 light = bare ? c : c * a;
        float3 shown = u.outputSpace == 0 ? light : ollin_srgb_to_display_p3(light);
        float peak = max(shown.r, max(shown.g, shown.b));
        if (peak > a) {
            float held = min(peak, 1.0);
            c = light / held;
            a = held;
        }
    }
    return u.toneMapMode == 0 ? c : toneMapped(c, u.toneMapMode);
}

// The dither on an encoded value stored under a ceiling of `top` rather than
// 1: the reach narrows within a level of either end as `ditherEncoded`'s does,
// so 0 and `top` stay exact, and nothing is pushed past `top`.
static inline float3 ollin_dither_below(float3 enc, float top, float2 fragCoord) {
    float3 reach = clamp(min(enc, top - enc) * 255.0 + 0.3, 0.0, 1.0);
    float3 step = float3(ditherTriangle(fragCoord) * (1.0 / 255.0));
    return clamp(enc + select(step * reach, step, reach >= 1.0), 0.0, top);
}

// The 8-bit encode. An opaque present is `finalizeColor` as it always was.
// With the alpha kept, the dither goes on the value the byte stores, so it
// reaches a whole level at every coverage and a flat field averages to the
// fraction it asked for. A straight present (an export, `keepsAlpha` 2) stores
// the encoded color as drawn beside its coverage, the form a PNG holds, so a
// faint fill keeps every level it was drawn at. A premultiplied one (a frame
// grab, 1) stores the encoded color scaled by the coverage, which is how an
// 8-bit image with alpha is read (a reader divides the coverage back out of
// the bytes as stored); the coverage is quantized first and the color held
// under it, so a channel never exceeds the alpha.
static inline float4 ollin_present_finish(float3 c, float a, float2 fragCoord,
                                          constant OllinPresentUniforms &u) {
    if (u.keepsAlpha == 0) return finalizeColor(float4(c, 1.0), fragCoord);
    if (u.keepsAlpha == 2) return float4(srgbToLinear(ditherEncoded(linearToSrgb(c), fragCoord)), a);
    float stored = rint(a * 255.0) * (1.0 / 255.0);
    float3 enc = ollin_dither_below(linearToSrgb(c) * stored, stored, fragCoord);
    return float4(srgbToLinear(enc), stored);
}

fragment float4 ollin_present_fragment(PresentOut in [[stage_in]],
                                       texture2d<float> src [[texture(0)]],
                                       sampler samp [[sampler(0)]],
                                       constant OllinPresentUniforms &u [[buffer(0)]]) {
    float4 s = src.sample(samp, in.uv);
    float a = ollin_present_alpha(s, u);
    float3 c = ollin_present_map(s.rgb, a, u);
    // Mode 0 (clamp / SDR): finalizeColor's own clamp clips to [0, 1], so an
    // in-range frame is byte-for-byte the prior per-fragment finalize. The dither
    // is a function of the pixel coordinate, identical to the geometry path's.
    return ollin_present_finish(c, a, in.position.xy, u);
}

// MARK: - A layer read back

// The glyph mosaic's cell tones, read off a layer on the GPU: one threadgroup
// averages one cell of a `columns` by `rows` grid over the layer, its texels
// encoded as the present pass stores them (tone-mapped, sRGB, premultiplied
// under the coverage, the dither left out), so the mosaic of a layer chooses
// the glyphs the mosaic of the layer's snapshot would. The cell bounds are the
// CPU mosaic's, integer division included. grid = (columns, rows, width, height).
kernel void ollin_layer_cells(texture2d<float, access::read> src [[texture(0)]],
                              device float4 *cells [[buffer(0)]],
                              constant OllinPresentUniforms &u [[buffer(1)]],
                              constant uint4 &grid [[buffer(2)]],
                              uint2 cell [[threadgroup_position_in_grid]],
                              uint tid [[thread_index_in_threadgroup]],
                              uint2 groupSize [[threads_per_threadgroup]],
                              uint simdLane [[thread_index_in_simdgroup]],
                              uint simdIndex [[simdgroup_index_in_threadgroup]],
                              uint simdCount [[simdgroups_per_threadgroup]]) {
    uint columns = grid.x, rows = grid.y, width = grid.z, height = grid.w;
    uint lanes = groupSize.x * groupSize.y;
    if (cell.x >= columns || cell.y >= rows) { return; }
    uint px0 = min(cell.x * width / columns, width - 1);
    uint px1 = max(min((cell.x + 1) * width / columns, width), px0 + 1);
    uint py0 = min(cell.y * height / rows, height - 1);
    uint py1 = max(min((cell.y + 1) * height / rows, height), py0 + 1);
    uint cw = px1 - px0, n = cw * (py1 - py0);
    float4 sum = float4(0.0);
    for (uint i = tid; i < n; i += lanes) {
        float4 s = src.read(uint2(px0 + i % cw, py0 + i / cw));
        float a = ollin_present_alpha(s, u);
        float3 c = ollin_present_map(s.rgb, a, u);
        sum += float4(clamp(linearToSrgb(c), 0.0, 1.0) * a, a);
    }
    sum = simd_sum(sum);
    threadgroup float4 partial[32];
    if (simdLane == 0) { partial[simdIndex] = sum; }
    threadgroup_barrier(mem_flags::mem_threadgroup);
    if (tid == 0) {
        float4 total = float4(0.0);
        for (uint i = 0; i < simdCount; i++) { total += partial[i]; }
        cells[cell.y * columns + cell.x] = total / float(n);
    }
}

// MARK: - Slit scan over a layer's history

// Every pixel read from the frame its delay names in the ring: 0 the newest
// slice, 1 the oldest held, rounded to the nearest frame as the CPU scan
// rounds. params[0]: the newest slice, the frames held, the ring's capacity,
// the delay mode (0 across, 1 down, 2 radial, 3 a map); params[1].x is 1 when
// the map is a layer in linear light, whose brightness is read encoded, and 0
// for a picture, whose stored numbers, with their coverage in them, are read as
// they are (the level the CPU scan reads). The layer itself is bound at 0 for
// the sampler's sake and not read: the ring holds it.
fragment float4 ollin_fx_slitscan(PresentOut in [[stage_in]],
                                  texture2d<float> src [[texture(0)]],
                                  texture2d_array<float> hist [[texture(1)]],
                                  texture2d<float> map [[texture(2)]],
                                  sampler samp [[sampler(0)]],
                                  constant float4 *params [[buffer(0)]]) {
    int newest = int(params[0].x), count = max(int(params[0].y), 1), capacity = max(int(params[0].z), 1);
    int mode = int(params[0].w);
    float d;
    if (mode == 0) {
        d = in.uv.x;
    } else if (mode == 1) {
        d = in.uv.y;
    } else if (mode == 2) {
        d = distance(in.uv, float2(0.5)) / 0.7071;
    } else {
        float4 m = map.sample(samp, in.uv);
        float3 c = params[1].x > 0.5 ? clamp(linearToSrgb(m.rgb), 0.0, 1.0) : m.rgb;
        d = dot(c, float3(0.2126, 0.7152, 0.0722));
    }
    int age = int(rint(clamp(d, 0.0, 1.0) * float(count - 1)));
    int slice = (newest - age + capacity) % capacity;
    return hist.sample(samp, in.uv, slice);
}

// MARK: - Present: wide gamut and high dynamic range
//
// The twin of `ollin_present_fragment` for a *float* destination (see
// `ColorOutput`). It is a separate function rather than a branch in the one
// above on purpose: that fragment's exact codegen is what every dithered 8-bit
// frame reproduces, and growing it re-contracts under fast math.
//
// Two things differ from the 8-bit path. There is no dither and no sRGB encode,
// because a float target has no quantization step to break up. And the frame's
// linear sRGB primaries are converted to the destination's, which is the whole
// point: a color that sits outside sRGB (a negative component, the way
// `Color(displayP3:)` stores one) comes back positive in the wider space.

// Linear sRGB to linear Rec. 2020 (D65), the primaries an HDR10 file declares.
static inline float3 ollin_srgb_to_rec2020(float3 c) {
    return float3(dot(c, float3( 0.6274039,  0.3292830,  0.0433131)),
                  dot(c, float3( 0.0690973,  0.9195404,  0.0113623)),
                  dot(c, float3( 0.0163914,  0.0880133,  0.8955953)));
}

// The PQ (perceptual quantizer) transfer function, SMPTE ST 2084, written from
// the published equations: absolute luminance in cd/m² to a 0…1 code value,
// with 10000 cd/m² the top of the scale.
static inline float3 ollin_pq_encode(float3 nits) {
    const float m1 = 2610.0 / 16384.0;
    const float m2 = 2523.0 / 4096.0 * 128.0;
    const float c1 = 3424.0 / 4096.0;
    const float c2 = 2413.0 / 4096.0 * 32.0;
    const float c3 = 2392.0 / 4096.0 * 32.0;
    float3 y = clamp(nits * (1.0 / 10000.0), 0.0, 1.0);
    float3 ym = pow(y, m1);
    return pow((c1 + c2 * ym) / (1.0 + c3 * ym), m2);
}

fragment float4 ollin_present_wide_fragment(PresentOut in [[stage_in]],
                                            texture2d<float> src [[texture(0)]],
                                            sampler samp [[sampler(0)]],
                                            constant OllinPresentUniforms &u [[buffer(0)]]) {
    float4 s = src.sample(samp, in.uv);
    float a = ollin_present_alpha(s, u);
    float3 c = ollin_present_map(s.rgb, a, u);

    if (u.outputSpace == 2) {
        // HDR video: absolute luminance in Rec. 2020, PQ-encoded. 1.0 is the
        // standard's reference white, so an exported clip's paper white lands
        // where every other HDR file's does, and the peak is what the file
        // declares it was mastered for. The file has no alpha to say how much of
        // a pixel is covered, so a clear canvas is laid over black.
        float3 wide = max(ollin_srgb_to_rec2020(c * a), 0.0);
        return float4(ollin_pq_encode(min(wide * u.referenceNits, u.peakNits)), 1.0);
    }
    // Screen: linear Display P3, clamped at what the display can actually show
    // (1.0 for a standard-range frame, the reported headroom for an extended
    // one). The negative floor is for the subtractive blend modes, which are the
    // one way the composite can go below zero. HDR video above carries no
    // alpha; the float readback does, as premultiplied linear P3.
    float3 wide = clamp(ollin_srgb_to_display_p3(c), 0.0, u.ceiling);
    if (u.keepsAlpha != 0) wide *= a;   // float components premultiply as they are
    return float4(wide, a);
}

// MARK: - Present: fitted to the wall
//
// The twins again, this time for a piece thrown onto something. A projector is
// almost never square to its wall, so the picture lands as a trapezoid; these
// take the four corners of where it *should* land and read the frame backwards
// through that map, which puts it back on true. Where two projectors overlap,
// each fades out across the shared band so the two beams add to one coat rather
// than a bright bar.
//
// Separate functions rather than a branch in the four above, for the reason the
// wide twin is separate: what those emit is what every shipped frame is made of,
// and growing one re-contracts its arithmetic under fast math. Screen only, so
// nothing here reaches an export.

// One edge's fade, as a fraction of full brightness. `t` is the distance in from
// that edge and `width` is how far the band reaches, both in shown-part units.
// The curve is the published blending function: a straight line at p = 1, and at
// p = 2 an S that leaves the middle at half and meets full brightness flat, so
// two of these back to back add to exactly one at every point across the band.
static inline float ollin_fade_ramp(float t, float width, float p) {
    if (width <= 0.0) { return 1.0; }
    float x = clamp(t / width, 0.0, 1.0);
    return x < 0.5 ? 0.5 * pow(2.0 * x, p)
                   : 1.0 - 0.5 * pow(2.0 * (1.0 - x), p);
}

// Where this fragment reads from and how much of it counts: xy the point on the
// canvas, z how much of the pixel the picture covers (0 outside it), w the fade.
//
// Every step is taken unconditionally, including the ones a fragment outside the
// picture has no use for. `fwidth` reads its neighbors in the same quad, and a
// lane that has already returned has nothing to read, so the guard is applied to
// the answer rather than to the flow.
static inline float4 ollin_projection_at(float2 uv, constant OllinProjectionUniforms &p) {
    float3 h = p.fromOutput * float3(uv, 1.0);
    // Behind the projector: the map sends these off to infinity, so they are
    // held at a small positive divisor here and dropped by `ahead` below.
    float ahead = h.z > 0.0 ? 1.0 : 0.0;
    float2 q = h.xy / max(abs(h.z), 1e-8);

    // How much of this pixel is inside the picture: the distance to the nearest
    // edge, in pixels, through the same map. It is the picture's own outline, so
    // it stays about a pixel wide however far the corners are dragged.
    float2 fw = max(fwidth(q), 1e-6);
    float2 inside = clamp(min(q, 1.0 - q) / fw + 0.5, 0.0, 1.0);

    float fade = ollin_fade_ramp(q.x, p.fade.x, p.curve)
               * ollin_fade_ramp(1.0 - q.x, p.fade.y, p.curve)
               * ollin_fade_ramp(q.y, p.fade.z, p.curve)
               * ollin_fade_ramp(1.0 - q.y, p.fade.w, p.curve);

    float2 source = p.sourceOrigin + clamp(q, 0.0, 1.0) * p.sourceSize;
    return float4(source, inside.x * inside.y * ahead, fade);
}

// How much light this fragment keeps: coverage, and the fade raised by the
// projector's answer to the standard curve. At 2.2, the standard one, the
// exponent is 1 and the fade is applied as it stands, which is exact: the frame
// is still linear light here, so two beams weighted w and 1 - w add to one.
static inline float ollin_projection_weight(float4 place, float exponent) {
    float fade = exponent == 1.0 ? place.w : pow(place.w, exponent);
    return place.z * fade;
}

fragment float4 ollin_present_projected_fragment(PresentOut in [[stage_in]],
                                                 texture2d<float> src [[texture(0)]],
                                                 sampler samp [[sampler(0)]],
                                                 constant OllinPresentUniforms &u [[buffer(0)]],
                                                 constant OllinProjectionUniforms &p [[buffer(1)]]) {
    float4 place = ollin_projection_at(in.uv, p);
    float4 s = src.sample(samp, place.xy);
    float a = ollin_present_alpha(s, u);
    float3 c = ollin_present_map(s.rgb, a, u);
    c *= ollin_projection_weight(place, p.gammaExponent);
    return ollin_present_finish(c, a, in.position.xy, u);
}

fragment float4 ollin_present_wide_projected_fragment(PresentOut in [[stage_in]],
                                                      texture2d<float> src [[texture(0)]],
                                                      sampler samp [[sampler(0)]],
                                                      constant OllinPresentUniforms &u [[buffer(0)]],
                                                      constant OllinProjectionUniforms &p [[buffer(1)]]) {
    float4 place = ollin_projection_at(in.uv, p);
    float4 s = src.sample(samp, place.xy);
    float a = ollin_present_alpha(s, u);
    float3 c = ollin_present_map(s.rgb, a, u);
    c *= ollin_projection_weight(place, p.gammaExponent);

    if (u.outputSpace == 2) {
        float3 wide = max(ollin_srgb_to_rec2020(c * a), 0.0);
        return float4(ollin_pq_encode(min(wide * u.referenceNits, u.peakNits)), 1.0);
    }
    float3 wide = clamp(ollin_srgb_to_display_p3(c), 0.0, u.ceiling);
    if (u.keepsAlpha != 0) wide *= a;   // float components premultiply as they are
    return float4(wide, a);
}

// MARK: - Effects filters (texture -> texture, linear-float intermediate)
//
// These run between resolves on the off-screen effects layers, reusing the
// present fullscreen triangle (PresentOut.uv, top-left origin). They read and
// write the linear `rgba16Float` intermediate directly (no tone-map, no dither;
// that's the present pass's job) and operate on premultiplied-alpha color, the
// form an Ollin render target already holds after source-over compositing.

// The shared helpers these filter/generator fragments use (ollin_luma,
// ollin_unpremul / ollin_premul, ollin_rot2, ollin_vnoise / ollin_fbm, the
// hashes, and srgbToLinear / linearToSrgb) live in OllinShaderLib, the first
// segment, so they're in scope here and available to user shaders alike. They
// read and write premultiplied-linear color, the form an Ollin layer holds
// after compositing.

// Bloom bright-pass: keep the part of each texel above a brightness threshold,
// the glow source. The key is the max channel (HSV "value"), not luminance, so a
// vivid full-brightness mark blooms the same whatever its hue; luminance would
// drop saturated reds and especially blues below the threshold while greens pass,
// which reads as a bug in a tool where colors are picked by brightness. A soft
// knee gives a smooth onset; over the linear-light frame, values above 1 (HDR
// highlights) bloom hardest.
fragment float4 ollin_fx_brightpass(PresentOut in [[stage_in]],
                                    texture2d<float> src [[texture(0)]],
                                    sampler samp [[sampler(0)]],
                                    constant float4 *params [[buffer(0)]]) {
    float4 c = src.sample(samp, in.uv);
    float threshold = params[0].x;
    float key = max(c.r, max(c.g, c.b));
    float knee = max(threshold * 0.5, 1e-3);
    float w = clamp((key - threshold) / knee, 0.0, 1.0);   // 0 below the knee, ramp to 1
    return c * w;
}

// Bloom combine: the original image plus its blurred glow at `intensity`. Both
// inputs are premultiplied linear, so adding rgb is additive light; the result is
// a self-contained glowing copy ready to composite (often additively).
fragment float4 ollin_fx_bloom_combine(PresentOut in [[stage_in]],
                                       texture2d<float> base [[texture(0)]],
                                       texture2d<float> glow [[texture(1)]],
                                       sampler samp [[sampler(0)]],
                                       constant float4 *params [[buffer(0)]]) {
    float4 b = base.sample(samp, in.uv);
    float4 g = glow.sample(samp, in.uv);
    float intensity = params[0].x;
    return float4(b.rgb + g.rgb * intensity, min(1.0, b.a + g.a * intensity));
}

// Halation combine: the original plus its blurred bright pass, colored by the
// tint (params[1], linear) at `amount` (params[0].x), landing only where the
// emulsion has room. Scattered light re-exposes a layer that is already fully
// exposed to no effect, so each channel takes the halo in proportion to how
// far it sits below white: a white core stays white and the halo reads as a
// fringe around it, a mid-tone beside a highlight takes the whole tint. Where
// the bright pass is empty the halo is exactly zero and the input passes
// through byte for byte, which is what lets a frame with no highlight in it
// go untouched. Alpha grows with the halo's own, as bloom's does, so a halo on
// a transparent layer composites, and only by the share of it the tint lights
// (params[1].w, its brightest channel): a halo with no light in it covers nothing.
fragment float4 ollin_fx_halation_combine(PresentOut in [[stage_in]],
                                          texture2d<float> base [[texture(0)]],
                                          texture2d<float> glow [[texture(1)]],
                                          sampler samp [[sampler(0)]],
                                          constant float4 *params [[buffer(0)]]) {
    float4 b = base.sample(samp, in.uv);
    float4 g = glow.sample(samp, in.uv);
    float amount = params[0].x;
    float3 tint = params[1].rgb;
    float3 room = 1.0 - clamp(b.rgb, 0.0, 1.0);
    float key = clamp(max(b.r, max(b.g, b.b)), 0.0, 1.0);
    return float4(b.rgb + g.rgb * tint * amount * room,
                  min(1.0, b.a + g.a * amount * params[1].w * (1.0 - key)));
}

// A stored value as the number a sketch wrote for it, and back. A layer holds
// light, and a sketch names a gray by its display value: `Color(white: 0.5)` is
// stored as 0.214. An effect that takes a gray level (a cut, a black point, a
// pivot), works on tones (a negative, a band), or reads a layer as numbers (a
// map's mid-gray) reads through `ollin_as_written`, does its arithmetic on the
// written values, and writes through `ollin_as_stored`, so 0.5 means the gray
// seen as half on both sides of the call.
//
// The curve is carried past white and mirrored about zero, where `linearToSrgb`
// cuts both off, so light past white and a negative an earlier filter left come
// back from the round trip. It is written to return exactly 1 at 1 (the library's
// form lands one float short), so a white map is a weight of one and not of
// 0.99999994, which a half float stores a whole step lower. The pair lives in
// this segment and not in the library's core, which every program on an exported
// page carries whole.
static inline float3 ollin_as_written(float3 c) {
    float3 v = abs(c);
    float3 lo = v * 12.92;
    float3 hi = 1.055 * (pow(v, float3(1.0 / 2.4)) - 1.0) + 1.0;
    return sign(c) * select(lo, hi, v > 0.0031308);
}
static inline float3 ollin_as_stored(float3 c) { return srgbToLinear(c); }

// The angle of a vector, with an answer for the one input `atan2` has none
// for: the exact middle of a radial effect, or a direction of no length. Every
// angle the effects and the patterns take is taken here (a test reads the two
// segments for a bare `atan2`).
static inline float ollin_angle(float2 v) {
    return (v.x == 0.0 && v.y == 0.0) ? 0.0 : atan2(v.y, v.x);
}

// Two colors as a sketch wrote them, mixed by how much of the pixel each covers:
// `t` of `b` over the rest of `a`. Each is weighted by its own alpha before the
// mix, which is what a layer holds, so a clear color brings no color of its own
// into the pixels it shares (a clear white under black ink leaves the ink's edge
// black, where a mix of the written colors leaves it gray, or white past its
// coverage when nothing weights it afterwards).
static inline float4 ollin_mix_inks(float4 a, float4 b, float t) {
    return mix(float4(a.rgb * a.a, a.a), float4(b.rgb * b.a, b.a), t);
}

// A coordinate folded so the picture repeats as itself and its reflection in
// turn: the first cell is the picture, the next its mirror image. Written so the
// first cell comes back as the same number it went in as.
static inline float2 ollin_mirror_repeat(float2 uv) {
    float2 t = fract(uv * 0.5) * 2.0;
    return min(t, 2.0 - t);
}

// MARK: - Color & tone filters
//
// Each reads premultiplied-linear input, transforms straight color, and writes
// premultiplied-linear out. Parameters arrive in params[0] (and params[1..] for
// the ones that carry colors). The ones that mix light (saturation, the hue turn,
// exposure, white balance) work on the stored values, which keeps them physical.
// The ones that take a gray level or work on tones (contrast, the negative,
// posterize, threshold, solarize, levels, the luma key) work on the values a
// sketch writes, through ollin_as_written and back, so 0.5 is the gray seen as
// half. A color's brightness there is the gray of the same luminance.

// colorGrade: brightness offset, contrast around mid-gray, saturation, hue (turns).
// Contrast spreads the written values about 0.5, so a contrast of 0 is the gray
// seen as half and two grays as far apart as written stay as far apart; at 1 the
// step is skipped, so the default touches nothing.
fragment float4 ollin_fx_color_grade(PresentOut in [[stage_in]],
                                     texture2d<float> src [[texture(0)]],
                                     sampler samp [[sampler(0)]],
                                     constant float4 *params [[buffer(0)]]) {
    float4 s = src.sample(samp, in.uv);
    float3 c = ollin_unpremul(s);
    float brightness = params[0].x, contrast = params[0].y;
    float saturation = params[0].z, hue = params[0].w;
    c += brightness;                                   // additive lift
    if (contrast != 1.0) {                             // contrast pivots on mid-gray, as written
        c = ollin_as_stored((ollin_as_written(c) - 0.5) * contrast + 0.5);
    }
    float l = ollin_luma(max(c, 0.0));
    c = mix(float3(l), c, saturation);                 // toward/away from gray
    if (hue != 0.0) {                                  // rotate about the gray axis
        float a = hue * 6.283185307179586;
        float3 k = float3(0.5773502691896258);         // normalized (1,1,1)
        c = c * cos(a) + cross(k, c) * sin(a) + k * dot(k, c) * (1.0 - cos(a));
    }
    return ollin_premul(max(c, 0.0), s.a);
}

// invert: cross-fade toward the photographic negative of the written values, so
// `Color(white: 0.25)` comes back `Color(white: 0.75)`. An amount of 0 is the texel.
fragment float4 ollin_fx_invert(PresentOut in [[stage_in]],
                                texture2d<float> src [[texture(0)]],
                                sampler samp [[sampler(0)]],
                                constant float4 *params [[buffer(0)]]) {
    float4 s = src.sample(samp, in.uv);
    if (params[0].x <= 0.0) return s;
    float3 c = ollin_as_written(ollin_unpremul(s));
    return ollin_premul(ollin_as_stored(mix(c, 1.0 - c, params[0].x)), s.a);
}

// value map: the value each channel stores, kept as the number a map reads. A
// generator mixes its two colors in light, so the middle of a white-on-black
// pattern stores 0.5 and reads as the gray written 0.735; through this pass it
// stores the gray written 0.5, and a map that reads a gray as written gets the
// pattern's own value back.
fragment float4 ollin_fx_value_map(PresentOut in [[stage_in]],
                                   texture2d<float> src [[texture(0)]],
                                   sampler samp [[sampler(0)]],
                                   constant float4 *params [[buffer(0)]]) {
    float4 s = src.sample(samp, in.uv);
    return ollin_premul(ollin_as_stored(ollin_unpremul(s)), s.a);
}

// posterize: quantize each channel to N flat steps, evenly spaced as written.
fragment float4 ollin_fx_posterize(PresentOut in [[stage_in]],
                                   texture2d<float> src [[texture(0)]],
                                   sampler samp [[sampler(0)]],
                                   constant float4 *params [[buffer(0)]]) {
    float4 s = src.sample(samp, in.uv);
    float3 c = ollin_as_written(ollin_unpremul(s));
    float n = params[0].x;
    c = floor(c * n) / max(n - 1.0, 1.0);
    return ollin_premul(ollin_as_stored(clamp(c, 0.0, 1.0)), s.a);
}

// threshold: two tones at a cut of the written brightness, with a soft ramp that
// is itself a ramp of written grays. The hard cut writes 0 and 1 as they are.
fragment float4 ollin_fx_threshold(PresentOut in [[stage_in]],
                                   texture2d<float> src [[texture(0)]],
                                   sampler samp [[sampler(0)]],
                                   constant float4 *params [[buffer(0)]]) {
    float4 s = src.sample(samp, in.uv);
    float l = ollin_as_written(float3(ollin_luma(ollin_unpremul(s)))).x;
    float t = params[0].x, soft = params[0].y;
    if (soft <= 0.0) return ollin_premul(float3(step(t, l)), s.a);
    float v = smoothstep(t - soft, t + soft, l);
    return ollin_premul(v >= 1.0 ? float3(1.0) : ollin_as_stored(float3(v)), s.a);
}

// sepia: a warm monochrome tone, blended over the original.
fragment float4 ollin_fx_sepia(PresentOut in [[stage_in]],
                               texture2d<float> src [[texture(0)]],
                               sampler samp [[sampler(0)]],
                               constant float4 *params [[buffer(0)]]) {
    float4 s = src.sample(samp, in.uv);
    float3 c = ollin_unpremul(s);
    float3 sep = float3(dot(c, float3(0.393, 0.769, 0.189)),
                        dot(c, float3(0.349, 0.686, 0.168)),
                        dot(c, float3(0.272, 0.534, 0.131)));
    return ollin_premul(mix(c, clamp(sep, 0.0, 1.0), params[0].x), s.a);
}

// colorVision: show the layer as one kind of color vision sees it. Rows 0..2
// hold the transform for colors on the positive side of the separator in row 6,
// rows 3..5 the one for its negative side, the two halves of the dichromat's
// surface, each blended with the identity by severity. They weight the power of
// the display primaries, so they belong in linear light, which is what a layer
// already holds: nothing is decoded on the way in. Only the low end is clamped,
// since a layer may legitimately carry values above one for the tone map.
fragment float4 ollin_fx_color_vision(PresentOut in [[stage_in]],
                                      texture2d<float> src [[texture(0)]],
                                      sampler samp [[sampler(0)]],
                                      constant float4 *params [[buffer(0)]]) {
    float4 s = src.sample(samp, in.uv);
    float3 c = ollin_unpremul(s);
    float3 one = float3(dot(params[0].xyz, c), dot(params[1].xyz, c), dot(params[2].xyz, c));
    float3 two = float3(dot(params[3].xyz, c), dot(params[4].xyz, c), dot(params[5].xyz, c));
    float3 seen = dot(params[6].xyz, c) >= 0.0 ? one : two;
    return ollin_premul(max(seen, 0.0), s.a);
}

// channelMixer: every channel of the result a weighted sum of the input's four
// and an offset, over the straight color in linear light. Rows 0..3 hold the
// input weights for red, green, blue, and alpha in turn, row 4 the offsets.
// The matrix is written over the straight color, but the layer holds it
// premultiplied, and dividing the alpha out and multiplying it back in is exact
// only to a float's last bit, which the 8-bit quantization can see on a rim
// pixel. So the color weights are applied to the premultiplied color as it is
// (a weighted sum scales with the alpha like the color does) and scaled by the
// ratio of the new alpha to the old, which is exactly one when the alpha row is
// the identity; only the alpha weight and the offset, which do not scale with
// the color, are multiplied by the new alpha themselves. The ratio is written
// as exactly one when the two alphas are equal rather than as their quotient,
// since a shader's division is fast math and a value over itself is not always
// one. The identity matrix then changes no byte. Alpha is kept to 0..1; color
// is only kept from going below zero, since a layer may carry light above one
// for the tone map.
fragment float4 ollin_fx_channel_mixer(PresentOut in [[stage_in]],
                                       texture2d<float> src [[texture(0)]],
                                       sampler samp [[sampler(0)]],
                                       constant float4 *params [[buffer(0)]]) {
    float4 s = src.sample(samp, in.uv);
    float a = s.a;
    float3 weighted = float3(dot(params[0].xyz, s.rgb), dot(params[1].xyz, s.rgb),
                             dot(params[2].xyz, s.rgb));
    float3 fromAlpha = float3(params[0].w, params[1].w, params[2].w) * a + params[4].xyz;
    float outA = clamp(dot(params[3], float4(ollin_unpremul(s), a)) + params[4].w, 0.0, 1.0);
    float ratio = outA == a ? 1.0 : (a > 1e-4 ? outA / a : 0.0);
    return float4(max(weighted * ratio + fromAlpha * outA, 0.0), outA);
}

// duotone: map luminance between two colors (params[1] dark, params[2] light).
fragment float4 ollin_fx_duotone(PresentOut in [[stage_in]],
                                 texture2d<float> src [[texture(0)]],
                                 sampler samp [[sampler(0)]],
                                 constant float4 *params [[buffer(0)]]) {
    float4 s = src.sample(samp, in.uv);
    float3 c = ollin_unpremul(s);
    float l = ollin_luma(c);
    float3 duo = mix(params[1].rgb, params[2].rgb, l);
    return ollin_premul(mix(c, duo, params[0].x), s.a);
}

// gradientMap: look luminance up along the 256-step LUT bound at texture(1).
fragment float4 ollin_fx_gradient_map(PresentOut in [[stage_in]],
                                      texture2d<float> src [[texture(0)]],
                                      texture2d<float> lut [[texture(1)]],
                                      sampler samp [[sampler(0)]],
                                      constant float4 *params [[buffer(0)]]) {
    float4 s = src.sample(samp, in.uv);
    float3 c = ollin_unpremul(s);
    float l = clamp(ollin_luma(c), 0.0, 1.0);
    float3 mapped = lut.sample(samp, float2(l, 0.5)).rgb;
    return ollin_premul(mix(c, mapped, params[0].x), s.a);
}

// softProof: show the layer as a printing condition reproduces it, read from
// the baked lattice bound at texture(1). The lattice is indexed by *encoded*
// values (what a color profile speaks) and stores *linear* ones (what the
// effect chain works in), so the encode happens here and no decode is needed.
// Its alpha carries the gamut flag: 1 where the destination cannot hold the
// color at all. params[0].x = amount, .y = 1 when the warning is on, .z = 1
// when the lattice is indexed by Display P3 components (a wide canvas, whose
// colors sRGB components cannot name); params[1].rgb = the warning color.
fragment float4 ollin_fx_soft_proof(PresentOut in [[stage_in]],
                                    texture2d<float> src [[texture(0)]],
                                    texture3d<float> lut [[texture(1)]],
                                    sampler samp [[sampler(0)]],
                                    constant float4 *params [[buffer(0)]]) {
    float4 s = src.sample(samp, in.uv);
    float3 c = ollin_unpremul(s);
    // Ink has no highlights above white, so a value past 1 proofs as 1.
    float3 axes = params[0].z > 0.5 ? ollin_srgb_to_display_p3(c) : c;
    float3 encoded = clamp(linearToSrgb(clamp(axes, 0.0, 1.0)), 0.0, 1.0);
    // Node i of n sits at (i + 0.5) / n in texture coordinates, so the ends of
    // the ramp land on the outermost nodes instead of half a node beyond them.
    float n = float(lut.get_width());
    float3 uvw = encoded * ((n - 1.0) / n) + 0.5 / n;
    float4 table = lut.sample(samp, uvw);
    float3 proofed = mix(c, table.rgb, params[0].x);
    if (params[0].y > 0.5 && table.a > 0.5) proofed = params[1].rgb;
    return ollin_premul(proofed, s.a);
}

// The lookup filters' encode and decode, and how the answer is applied. The
// table is authored on the encoded picture, so the layer goes through the
// transfer curve on the way in and back on the way out, and a table that
// changes nothing must hand back the very value it was given. A round trip
// through pow cannot promise that: measured, it lands a few float steps off,
// which is nothing to the eye but is enough to turn a pixel sitting on an
// eight-bit rounding tie (a channel at 0.9 is 229.5) the other way after the
// dither. So the table's answer is applied as a difference on the encoded
// axis, and a difference under a millionth (a four-thousandth of a level) is
// taken as no difference and left out of the sum exactly. An identity table
// adds nothing, byte for byte; a look adds its change, and the round trip's
// own error cancels out of it. A value above white gets what the table does
// to white and keeps the rest, so a tone map still sees the highlight.
static inline float3 ollin_lut_encode(float3 c) {
    return linearToSrgb(c);
}

static inline float3 ollin_lut_decode(float3 c) {
    return srgbToLinear(c);
}

static inline float4 ollin_lut_apply(float3 c, float3 encoded, float3 mapped, float amount, float alpha) {
    float3 delta = mapped - encoded;
    delta = select(delta, float3(0.0), abs(delta) < 1e-6);
    float3 change = ollin_lut_decode(max(encoded + delta, 0.0)) - ollin_lut_decode(encoded);
    return ollin_premul(max(c + change * amount, 0.0), alpha);
}

// lut3d: a color grade read from a three-dimensional table, the look a grading
// tool exports as a `.cube` file, bound at texture(1) with one texel per node.
// The table was authored on the encoded picture, so the layer is encoded on the
// way in and decoded on the way out, and a value above white reads as white
// (the table has no node past its last). The read is tetrahedral: the cell
// around the input is cut into six tetrahedra along its gray diagonal, the
// order of the three fractions says which one holds the point, and its four
// corners are weighed. Every tetrahedron has the cell's black and white
// corners, so a point on the diagonal reads through those two alone, which is
// what keeps a gray input gray between the nodes of a table that leaves gray
// alone; the sampler's trilinear read would pull the colored corners in.
// params[0].x = amount; params[1].xyz and params[2].xyz scale and offset the
// encoded value into the table's domain.
fragment float4 ollin_fx_lut3d(PresentOut in [[stage_in]],
                               texture2d<float> src [[texture(0)]],
                               texture3d<float> lut [[texture(1)]],
                               sampler samp [[sampler(0)]],
                               constant float4 *params [[buffer(0)]]) {
    float4 s = src.sample(samp, in.uv);
    float3 c = ollin_unpremul(s);
    float3 encoded = ollin_lut_encode(c);
    float3 t = clamp(encoded * params[1].xyz + params[2].xyz, 0.0, 1.0);
    float n = float(lut.get_width());
    float3 p = t * (n - 1.0);
    float3 base = min(floor(p), n - 2.0);
    float3 f = p - base;
    uint3 i0 = uint3(base);
    uint3 i1 = i0 + 1;
    float3 c000 = lut.read(i0).rgb;
    float3 c111 = lut.read(i1).rgb;
    float3 mapped;
    if (f.r > f.g) {
        if (f.g > f.b) {            // r > g > b
            mapped = (1.0 - f.r) * c000 + (f.r - f.g) * lut.read(uint3(i1.x, i0.y, i0.z)).rgb
                   + (f.g - f.b) * lut.read(uint3(i1.x, i1.y, i0.z)).rgb + f.b * c111;
        } else if (f.r > f.b) {     // r > b > g
            mapped = (1.0 - f.r) * c000 + (f.r - f.b) * lut.read(uint3(i1.x, i0.y, i0.z)).rgb
                   + (f.b - f.g) * lut.read(uint3(i1.x, i0.y, i1.z)).rgb + f.g * c111;
        } else {                    // b > r > g
            mapped = (1.0 - f.b) * c000 + (f.b - f.r) * lut.read(uint3(i0.x, i0.y, i1.z)).rgb
                   + (f.r - f.g) * lut.read(uint3(i1.x, i0.y, i1.z)).rgb + f.g * c111;
        }
    } else {
        if (f.b > f.g) {            // b > g > r
            mapped = (1.0 - f.b) * c000 + (f.b - f.g) * lut.read(uint3(i0.x, i0.y, i1.z)).rgb
                   + (f.g - f.r) * lut.read(uint3(i0.x, i1.y, i1.z)).rgb + f.r * c111;
        } else if (f.b > f.r) {     // g > b > r
            mapped = (1.0 - f.g) * c000 + (f.g - f.b) * lut.read(uint3(i0.x, i1.y, i0.z)).rgb
                   + (f.b - f.r) * lut.read(uint3(i0.x, i1.y, i1.z)).rgb + f.r * c111;
        } else {                    // g > r > b
            mapped = (1.0 - f.g) * c000 + (f.g - f.r) * lut.read(uint3(i0.x, i1.y, i0.z)).rgb
                   + (f.r - f.b) * lut.read(uint3(i1.x, i1.y, i0.z)).rgb + f.b * c111;
        }
    }
    return ollin_lut_apply(c, encoded, mapped, params[0].x, s.a);
}

// lut1d: three curves, one per channel, from a `.cube` file with a LUT_1D_SIZE,
// bound at texture(1) as a strip one texel per node. Each channel bends on its
// own and none can see the others. The same encode in, decode out, and domain
// as the cube; linear between nodes, which is all a curve wants.
fragment float4 ollin_fx_lut1d(PresentOut in [[stage_in]],
                               texture2d<float> src [[texture(0)]],
                               texture2d<float> lut [[texture(1)]],
                               sampler samp [[sampler(0)]],
                               constant float4 *params [[buffer(0)]]) {
    float4 s = src.sample(samp, in.uv);
    float3 c = ollin_unpremul(s);
    float3 encoded = ollin_lut_encode(c);
    float3 t = clamp(encoded * params[1].xyz + params[2].xyz, 0.0, 1.0);
    float n = float(lut.get_width());
    float3 p = t * (n - 1.0);
    float3 base = min(floor(p), n - 2.0);
    float3 f = p - base;
    uint3 i0 = uint3(base);
    float3 mapped = float3(
        mix(lut.read(uint2(i0.x, 0u)).r, lut.read(uint2(i0.x + 1u, 0u)).r, f.r),
        mix(lut.read(uint2(i0.y, 0u)).g, lut.read(uint2(i0.y + 1u, 0u)).g, f.g),
        mix(lut.read(uint2(i0.z, 0u)).b, lut.read(uint2(i0.z + 1u, 0u)).b, f.b));
    return ollin_lut_apply(c, encoded, mapped, params[0].x, s.a);
}

// MARK: - Stylize & optical filters

// edges: Sobel magnitude over luminance (params[0].xy = texel size, .z = intensity).
fragment float4 ollin_fx_edges(PresentOut in [[stage_in]],
                               texture2d<float> src [[texture(0)]],
                               sampler samp [[sampler(0)]],
                               constant float4 *params [[buffer(0)]]) {
    float2 t = params[0].xy;
    float intensity = params[0].z;
    float l00 = ollin_luma(ollin_unpremul(src.sample(samp, in.uv + t * float2(-1, -1))));
    float l10 = ollin_luma(ollin_unpremul(src.sample(samp, in.uv + t * float2( 0, -1))));
    float l20 = ollin_luma(ollin_unpremul(src.sample(samp, in.uv + t * float2( 1, -1))));
    float l01 = ollin_luma(ollin_unpremul(src.sample(samp, in.uv + t * float2(-1,  0))));
    float l21 = ollin_luma(ollin_unpremul(src.sample(samp, in.uv + t * float2( 1,  0))));
    float l02 = ollin_luma(ollin_unpremul(src.sample(samp, in.uv + t * float2(-1,  1))));
    float l12 = ollin_luma(ollin_unpremul(src.sample(samp, in.uv + t * float2( 0,  1))));
    float l22 = ollin_luma(ollin_unpremul(src.sample(samp, in.uv + t * float2( 1,  1))));
    float gx = (l20 + 2.0 * l21 + l22) - (l00 + 2.0 * l01 + l02);
    float gy = (l02 + 2.0 * l12 + l22) - (l00 + 2.0 * l10 + l20);
    float mag = clamp(length(float2(gx, gy)) * intensity, 0.0, 1.0);
    return float4(float3(mag), 1.0);
}

// The brightness one antialias tap reads. Two things happen to the sample before it
// becomes a number the thresholds below can be quoted against.
//
// It is composited over a mid-gray backdrop first, because a layer is premultiplied:
// a black shape on a clear layer carries color 0 on both sides of its silhouette, so
// the color alone says there is no edge where a viewer plainly sees one. Over a
// backdrop the alpha step becomes a brightness step, and an opaque layer, whose alpha
// is 1 everywhere, is left exactly as it was.
//
// It is then encoded for display, because the thresholds are contrast a person judges
// and this pass has to agree with the eye about which steps are worth softening. The
// curve is the ordinary sRGB one carried on past 1 rather than clamped there: a layer
// is linear and may run well past 1, since the tone map is later, at the present pass,
// and clamping would make every edge between two bright values read as flat.
static inline float ollin_aa_luma(float4 c) {
    float3 over = max(c.rgb + (1.0 - c.a) * 0.2140, 0.0);   // 0.2140 linear = mid gray
    float l = ollin_luma(over);
    return l > 0.0031308 ? 1.055 * pow(l, 1.0 / 2.4) - 0.055 : l * 12.92;
}

// antialias: soften the stair-steps in a layer a fragment shader wrote per pixel (a
// generator, a raymarched field, an imported shader, a finished chain), which none of
// the renderer's four anti-aliasing paths reach. It works from the image alone, with
// no geometry and no history: read brightness around this pixel, decide whether the
// edge through it runs across or down, walk along that edge to both of its ends, and
// read the layer back a fraction of a pixel toward the side the step falls away on.
// A pixel near the middle of a long edge barely moves; one near an end moves half a
// pixel, which is what turns a staircase into a ramp.
//
// params[0].xy texel size, .z the contrast an edge needs, .w the floor under it in
// the dark (a relative test alone finds edges in near-black that are noise).
// params[1].x how much of the result to keep, .y how many steps each walk may take.
//
// Every tap names level(0). The pass returns early for a pixel with no edge in it,
// which is most of the frame, and a level the sampler derives for itself is formed
// across neighbors that early return has already left undefined.
fragment float4 ollin_fx_antialias(PresentOut in [[stage_in]],
                                   texture2d<float> src [[texture(0)]],
                                   sampler samp [[sampler(0)]],
                                   constant float4 *params [[buffer(0)]]) {
    float2 t = params[0].xy;
    float relative = params[0].z, floorContrast = params[0].w;
    float amount = params[1].x;
    int steps = int(params[1].y);

    float4 center = src.sample(samp, in.uv, level(0));
    float lM = ollin_aa_luma(center);
    float lN = ollin_aa_luma(src.sample(samp, in.uv + float2(0, -t.y), level(0)));
    float lS = ollin_aa_luma(src.sample(samp, in.uv + float2(0,  t.y), level(0)));
    float lW = ollin_aa_luma(src.sample(samp, in.uv + float2(-t.x, 0), level(0)));
    float lE = ollin_aa_luma(src.sample(samp, in.uv + float2( t.x, 0), level(0)));

    float hi = max(lM, max(max(lN, lS), max(lW, lE)));
    float lo = min(lM, min(min(lN, lS), min(lW, lE)));
    float range = hi - lo;
    // Flat enough to leave alone. This is most of a frame, and returning here is
    // also what keeps the pass off detail that was never a stair-step.
    if (range < max(floorContrast, hi * relative)) return center;

    float lNW = ollin_aa_luma(src.sample(samp, in.uv + float2(-t.x, -t.y), level(0)));
    float lNE = ollin_aa_luma(src.sample(samp, in.uv + float2( t.x, -t.y), level(0)));
    float lSW = ollin_aa_luma(src.sample(samp, in.uv + float2(-t.x,  t.y), level(0)));
    float lSE = ollin_aa_luma(src.sample(samp, in.uv + float2( t.x,  t.y), level(0)));

    // Which way does the edge run? Add up how sharply brightness turns over, once
    // for each answer. An edge running across shows as a turn straight up and down
    // through this pixel, which counts double, with the turns along the rows above
    // and below it filling in the rest; an edge running down is the same measure
    // turned a quarter. The larger sum is the answer.
    float runsAcross = abs(lNW - 2.0 * lN + lNE) + 2.0 * abs(lN - 2.0 * lM + lS)
                     + abs(lSW - 2.0 * lS + lSE);
    float runsDown   = abs(lNW - 2.0 * lW + lSW) + 2.0 * abs(lW - 2.0 * lM + lE)
                     + abs(lNE - 2.0 * lE + lSE);
    // The two sums tie whenever the layer holds a hard two-value edge, and that is
    // exactly what a fragment shader writes, so here the tie is the ordinary case
    // rather than a rarity. Taking the larger alone would then answer "across" for
    // every edge, including the ones running down. Break it by which way brightness
    // actually changes through this pixel, which a two-value edge always answers.
    bool across = (abs(runsAcross - runsDown) > 1e-5) ? (runsAcross > runsDown)
                                                     : (abs(lN - lS) >= abs(lW - lE));

    // Of the two sides the edge could fall away on, take the steeper one. Everything
    // after this measures along the edge and steps across it toward that side.
    float lFirst  = across ? lN : lW;
    float lSecond = across ? lS : lE;
    float dropFirst = abs(lFirst - lM), dropSecond = abs(lSecond - lM);
    bool towardFirst = dropFirst >= dropSecond;
    float endContrast = 0.25 * max(dropFirst, dropSecond);

    float stepAcross = across ? t.y : t.x;
    if (towardFirst) stepAcross = -stepAcross;
    float2 acrossUV = across ? float2(0, stepAcross) : float2(stepAcross, 0);
    float2 alongUV  = across ? float2(t.x, 0) : float2(0, t.y);

    // Walk from the edge itself (half a pixel across, so each tap reads the pair of
    // pixels the edge divides) to both of its ends. An end is where the brightness
    // stops matching that pair. The stride grows once the near neighborhood is
    // clear, so a long edge is reached in few taps.
    //
    // What the pair reads is taken from the layer, not worked out from the two
    // brightnesses already in hand, and that is load-bearing. The published form
    // averages them, which is right for a display-encoded image, where the sampler
    // that reads the half-pixel tap averages the same encoded numbers. This layer is
    // linear: the sampler averages there and the encoding happens after, so an
    // averaged brightness and the brightness of the average are two different values.
    // Across black and white they differ by 0.235, against an end test of 0.25, which
    // ends nearly every walk at its first step. One more tap and both sides of the
    // comparison are the same measurement.
    float2 mid = in.uv + acrossUV * 0.5;
    float lPair = ollin_aa_luma(src.sample(samp, mid, level(0)));
    float2 pA = mid - alongUV, pB = mid + alongUV;
    float endA = ollin_aa_luma(src.sample(samp, pA, level(0))) - lPair;
    float endB = ollin_aa_luma(src.sample(samp, pB, level(0))) - lPair;
    bool doneA = abs(endA) >= endContrast, doneB = abs(endB) >= endContrast;
    float traveled = 1.0, reachA = 1.0, reachB = 1.0, stride = 1.0;
    for (int i = 1; i < steps; ++i) {
        if (doneA && doneB) break;
        stride = (i < 4) ? 1.0 : min(stride * 2.0, 4.0);
        traveled += stride;
        if (!doneA) {
            pA -= alongUV * stride;
            endA = ollin_aa_luma(src.sample(samp, pA, level(0))) - lPair;
            doneA = abs(endA) >= endContrast;
            reachA = traveled;
        }
        if (!doneB) {
            pB += alongUV * stride;
            endB = ollin_aa_luma(src.sample(samp, pB, level(0))) - lPair;
            doneB = abs(endB) >= endContrast;
            reachB = traveled;
        }
    }

    // How far across to read: nothing at the middle of the span, half a pixel at
    // either end. That gradient along the run is the ramp.
    float nearest = min(reachA, reachB);
    float offset = 0.5 - nearest / (reachA + reachB);

    // Only the stepped side of the edge moves. If the nearer end turns the same way
    // this pixel does, this pixel sits on the flat side, and moving it would blur
    // something that was never jagged.
    bool centerIsDarker = lM < lPair;
    float nearestEnd = (reachA < reachB) ? endA : endB;
    if ((nearestEnd < 0.0) == centerIsDarker) offset = 0.0;

    // A lone pixel off on its own has no span to walk, so it gets its own answer:
    // how far it sits from the average of its eight neighbors, eased twice so only
    // a pixel that really stands out is moved.
    float lLowPass = (2.0 * (lN + lS + lW + lE) + lNW + lNE + lSW + lSE) / 12.0;
    float alone = clamp(abs(lLowPass - lM) / range, 0.0, 1.0);
    alone = alone * alone * (3.0 - 2.0 * alone);
    offset = max(offset, alone * alone * 0.75);

    float4 smoothed = src.sample(samp, in.uv + acrossUV * offset, level(0));
    return mix(center, smoothed, amount);
}

// sharpen: unsharp mask against a 4-neighbor blur (params[0].xy texel, .z amount).
fragment float4 ollin_fx_sharpen(PresentOut in [[stage_in]],
                                 texture2d<float> src [[texture(0)]],
                                 sampler samp [[sampler(0)]],
                                 constant float4 *params [[buffer(0)]]) {
    float2 t = params[0].xy;
    float amount = params[0].z;
    float4 s = src.sample(samp, in.uv);
    float4 blur = (src.sample(samp, in.uv + float2(t.x, 0)) +
                   src.sample(samp, in.uv - float2(t.x, 0)) +
                   src.sample(samp, in.uv + float2(0, t.y)) +
                   src.sample(samp, in.uv - float2(0, t.y))) * 0.25;
    float4 r = s + (s - blur) * amount;
    return float4(max(r.rgb, 0.0), clamp(r.a, 0.0, 1.0));
}

// vignette: darken toward the corners (params: amount, radius, softness, aspect).
fragment float4 ollin_fx_vignette(PresentOut in [[stage_in]],
                                  texture2d<float> src [[texture(0)]],
                                  sampler samp [[sampler(0)]],
                                  constant float4 *params [[buffer(0)]]) {
    float4 s = src.sample(samp, in.uv);
    float amount = params[0].x, radius = params[0].y, soft = params[0].z, aspect = params[0].w;
    float2 d = (in.uv - 0.5) * float2(aspect, 1.0);    // aspect-correct, so it's circular
    float r = length(d) * 1.41421356;                  // 0 at center, ~1 at the corner
    float v = 1.0 - amount * smoothstep(radius, radius + soft, r);
    return float4(s.rgb * v, s.a);
}

// MARK: - Chromatic aberration (dispersion)
//
// One fragment serves the whole family. The mode decides *where* each spectral
// tap reads from, the tap count decides whether the split reads as three hard
// ghosts or as a continuous smear, and texture 1 (when the driven flag is set)
// scales the amount per pixel so the split can sit only where something is.
//
//   params[0] = (amount, mode, shapeA, shapeB)
//   params[1] = (aspect, taps, driven, 0)
//   params[2] = (texelX, texelY, 0, 0)
//
// Modes: 0 lens (a radial slide shaped by shapeA = radius, shapeB = falloff),
// 1 offset (a flat shift at shapeA radians), 2 magnify (a per-channel scale
// about the center), 3 edges (along the local luminance gradient, scaled by its
// strength), 4 axial (the channels differ in focus rather than in position).
//
// Two rules run through all of it. The split is worked out in a space where one
// unit is one unit in both directions and written back into uv at the end, so a
// wide frame splits by as much vertically as it does horizontally and the
// "radial" direction really is radial. And every tap is unpremultiplied before
// its channel is taken and the result repremultiplied by the coverage the pixel
// already had: taking red from one tap, green from another and alpha from a
// third leaves texels whose color does not match their coverage, which shows as
// a darkened fringe along a layer's own soft edges.

// A tap's spectral response over s in [0,1]: three overlapping cosine lobes with
// red at 0, green at 0.5 and blue at 1. At three taps this is exactly the R/G/B
// basis, so the cheap three-ghost split and the continuous smear are one loop.
// The caller normalizes the accumulated weight per channel, which is what keeps
// a zero amount an identity instead of a tint.
static inline float3 ollin_dispersion_weight(float s) {
    return max(cos((s - float3(0.0, 0.5, 1.0)) * M_PI_F), 0.0);
}

// One tap of the axial mode: a golden-angle disc of `radius` (in the corrected
// space), which is what puts a wavelength out of focus rather than off position.
static inline float3 ollin_dispersion_defocus(texture2d<float> src, sampler samp,
                                              float2 uv, float radius, float aspect) {
    if (radius <= 1e-6) return ollin_unpremul(src.sample(samp, uv));
    const int n = 12;
    float3 sum = float3(0.0);
    for (int j = 0; j < n; ++j) {
        float a = float(j) * 2.39996323;                            // golden angle
        float rr = radius * sqrt((float(j) + 0.5) / float(n));      // uniform over the disc
        float2 o = float2(cos(a), sin(a)) * rr / float2(aspect, 1.0);
        sum += ollin_unpremul(src.sample(samp, uv + o));
    }
    return sum / float(n);
}

fragment float4 ollin_fx_chromatic(PresentOut in [[stage_in]],
                                   texture2d<float> src [[texture(0)]],
                                   texture2d<float> drive [[texture(1)]],
                                   sampler samp [[sampler(0)]],
                                   constant float4 *params [[buffer(0)]]) {
    float amount = params[0].x;
    int mode = int(params[0].y + 0.5);
    float shapeA = params[0].z, shapeB = params[0].w;
    float aspect = params[1].x;
    int taps = max(3, int(params[1].y + 0.5));
    bool driven = params[1].z > 0.5;
    float2 texel = params[2].xy;

    float4 center = src.sample(samp, in.uv);
    if (driven) {
        // The aux as the share of the amount it asks for: its gray as written,
        // under its coverage (the reading `mask` takes of a luminance matte). So
        // `Color(white: 0.5)` asks for half, a texel nothing was drawn into asks
        // for none, and a soft white mark on a clear layer ends in a ramp.
        float4 d = drive.sample(samp, in.uv);
        amount *= saturate(ollin_as_written(float3(ollin_luma(ollin_unpremul(d)))).x) * d.a;
    }
    if (amount == 0.0) return center;

    // What one unit of spectral position moves a sample by, in uv.
    float2 corrected = (in.uv - 0.5) * float2(aspect, 1.0);
    float2 step = float2(0.0);
    float blurSpan = 0.0;
    if (mode == 0) {                        // lens: a radial slide, shaped
        float corner = length(float2(aspect, 1.0)) * 0.5;
        float rn = length(corrected) / max(corner, 1e-5);           // 0 center … 1 corner
        float t = clamp((rn - shapeA) / max(1e-4, 1.0 - shapeA), 0.0, 1.0);
        float2 dir = length(corrected) > 1e-6 ? normalize(corrected) : float2(0.0);
        // Inside the radius `t` is 0, and a falloff of 0 would ask for 0 to the 0.
        float grow = t > 0.0 ? pow(t, shapeB) : 0.0;
        step = dir * (corner * grow * amount) / float2(aspect, 1.0);
    } else if (mode == 1) {                 // offset: a flat shift
        step = float2(cos(shapeA), sin(shapeA)) * amount / float2(aspect, 1.0);
    } else if (mode == 2) {                 // magnify: a per-channel scale
        step = (in.uv - 0.5) * amount;
    } else if (mode == 3) {                 // edges: along the luminance gradient
        float l[9];
        for (int j = 0; j < 9; ++j) {
            float2 o = float2(float(j % 3) - 1.0, float(j / 3) - 1.0) * texel;
            l[j] = ollin_luma(ollin_unpremul(src.sample(samp, in.uv + o)));
        }
        float gx = (l[2] + 2.0 * l[5] + l[8]) - (l[0] + 2.0 * l[3] + l[6]);
        float gy = (l[6] + 2.0 * l[7] + l[8]) - (l[0] + 2.0 * l[1] + l[2]);
        float2 g = float2(gx, gy);
        float m = length(g);
        // The direction is across the edge; the strength is how much of an edge it
        // is, so a flat region keeps its color and only the edge fringes. The
        // gradient is taken over one texel each way, so it already lives in the
        // corrected space and comes back into uv the same way the others do.
        step = (m > 1e-5 ? g / m : float2(0.0)) * (amount * clamp(m, 0.0, 1.0))
             / float2(aspect, 1.0);
    } else {                                // axial: a difference in focus
        blurSpan = abs(amount);
    }
    // Which end of the spectrum stays sharp: red on one side of focus, blue on
    // the other, which is what turns a highlight green one way and magenta the other.
    float sharpEnd = amount > 0.0 ? 0.0 : 1.0;

    float3 acc = float3(0.0), wsum = float3(0.0);
    for (int i = 0; i < taps; ++i) {
        float s = float(i) / float(taps - 1);
        float3 w = ollin_dispersion_weight(s);
        float3 c = (mode == 4)
            ? ollin_dispersion_defocus(src, samp, in.uv, blurSpan * abs(s - sharpEnd), aspect)
            : ollin_unpremul(src.sample(samp, in.uv + step * (1.0 - 2.0 * s)));
        acc += c * w;
        wsum += w;
    }
    return ollin_premul(acc / max(wsum, float3(1e-5)), center.a);
}

// halftone: a rotated dot screen, dot size tracking luminance (params: scale, angle, aspect).
fragment float4 ollin_fx_halftone(PresentOut in [[stage_in]],
                                  texture2d<float> src [[texture(0)]],
                                  sampler samp [[sampler(0)]],
                                  constant float4 *params [[buffer(0)]]) {
    float scale = params[0].x, angle = params[0].y, aspect = params[0].z;
    float l = ollin_luma(ollin_unpremul(src.sample(samp, in.uv)));
    float2 p = float2(in.uv.x * aspect, in.uv.y) * scale;   // square cells
    float2 g = ollin_rot2(p, angle);
    float2 cell = fract(g) - 0.5;
    float d = length(cell) * 2.0;                           // 0 center … ~1 at cell edge
    float radius = sqrt(clamp(l, 0.0, 1.0));                // area ∝ luminance
    float aa = fwidth(d) + 1e-4;
    float disk = smoothstep(radius + aa, radius - aa, d);   // 1 inside the dot
    return float4(float3(disk), 1.0);
}

// dither: ordered Bayer 4×4 threshold, then quantize to N levels per channel.
// N levels are N - 1 steps from black to white of the gray as a sketch writes
// it, the shades `posterize` gives, so four levels are the written grays 0,
// 1/3, 2/3, and 1. A value between two of them takes the upper one over the
// share of the pattern that keeps its mean in light, so a flat field comes
// back as bright as it went in. params[0].y is the cell size in
// pixels (>1 = chunky retro blocks, and survives being drawn at a smaller size:
// a 1px pattern is averaged away by minification).
fragment float4 ollin_fx_dither(PresentOut in [[stage_in]],
                                texture2d<float> src [[texture(0)]],
                                sampler samp [[sampler(0)]],
                                constant float4 *params [[buffer(0)]]) {
    const float bayer[16] = { 0.0, 8.0, 2.0, 10.0, 12.0, 4.0, 14.0, 6.0,
                              3.0, 11.0, 1.0, 9.0, 15.0, 7.0, 13.0, 5.0 };
    float n = params[0].x, pixelSize = max(1.0, params[0].y);
    int2 ip = int2(floor(in.position.xy / pixelSize));
    float threshold = (bayer[(ip.y & 3) * 4 + (ip.x & 3)] + 0.5) / 16.0;
    float4 s = src.sample(samp, in.uv);
    float3 c = ollin_unpremul(s);
    float steps = max(n - 1.0, 1.0);
    // The two written levels the value sits between, as the light each stores.
    float3 written = clamp(ollin_as_written(c), 0.0, 1.0);
    float3 below = min(floor(written * steps), steps - 1.0) / steps;
    float3 lo = ollin_as_stored(below), hi = ollin_as_stored(below + 1.0 / steps);
    // The upper one over the share of the pattern that keeps the mean light.
    float3 share = clamp((c - lo) / (hi - lo), 0.0, 1.0);
    return ollin_premul(select(lo, hi, share >= 1.0 - threshold), s.a);
}

// dither duo: the ordered Bayer pattern mapped onto exactly two colors, cut by the
// image's tone (params[0]: bias, pixelSize; params[1] dark, params[2] light). Tone is
// gamma-encoded luma, so the on/off coverage tracks perceived brightness (a mid-gray
// reads as roughly half-covered, which linear luma would render far darker); `bias`
// shifts the cut point. Either color may carry alpha, so a transparent "dark" drops
// the shadows out entirely.
fragment float4 ollin_fx_dither_duo(PresentOut in [[stage_in]],
                                    texture2d<float> src [[texture(0)]],
                                    sampler samp [[sampler(0)]],
                                    constant float4 *params [[buffer(0)]]) {
    const float bayer[16] = { 0.0, 8.0, 2.0, 10.0, 12.0, 4.0, 14.0, 6.0,
                              3.0, 11.0, 1.0, 9.0, 15.0, 7.0, 13.0, 5.0 };
    float bias = params[0].x, pixelSize = max(1.0, params[0].y);
    int2 ip = int2(floor(in.position.xy / pixelSize));
    float threshold = (bayer[(ip.y & 3) * 4 + (ip.x & 3)] + 0.5) / 16.0;   // (0, 1)
    float4 s = src.sample(samp, in.uv);
    float tone = ollin_luma(linearToSrgb(clamp(ollin_unpremul(s), 0.0, 1.0)));
    float m = step(threshold, tone + bias);
    float4 dark = params[1], light = params[2];
    float4 c = mix(dark, light, m);
    return ollin_premul(c.rgb, c.a * s.a);
}

// grain: add per-pixel hashed noise (params: amount, then where in the noise
// this seed reads). The seed arrives as a place a few thousand pixels away at
// most, picked from its bits on the CPU, so the position keeps its fraction in a
// float whatever the seed is: a seed added to the position as it stands takes
// that fraction away once it is large, and a frame count of 200,000 leaves 16
// values in the whole picture. A seed of 0 reads at 0.
fragment float4 ollin_fx_grain(PresentOut in [[stage_in]],
                               texture2d<float> src [[texture(0)]],
                               sampler samp [[sampler(0)]],
                               constant float4 *params [[buffer(0)]]) {
    float amount = params[0].x;
    float4 s = src.sample(samp, in.uv);
    float3 c = ollin_unpremul(s);
    float n = hash12(in.position.xy + params[0].yz) - 0.5;  // [-0.5, 0.5]
    c += n * amount;
    return ollin_premul(max(c, 0.0), s.a);
}

// film grain: the noise a developed frame carries (params: amount, size,
// pattern). A frame is a scatter of grains, each developed or not, so its
// noise is that of a coverage: zero where nothing developed, zero where every
// grain did, and largest in the middle, with a spread that goes as the square
// root of tone times what is left to white. That is the stochastic grain
// model's Gaussian limit, applied per channel on the displayed (encoded)
// picture, the picture the model describes, with the same draw for all three
// channels so a neutral stays neutral. `amount` is the spread at mid-gray, as
// a fraction of the way to white.
//
// The draw is a lattice of `size`-pixel cells, one triangular value per node
// (two hashes summed, so the grain reads soft rather than salt-and-pepper),
// blended with a quintic fade. A blend of independent draws has less spread
// than one draw, and how much less depends on where in the cell the pixel
// sits, so the blend is divided by the spread its weights predict and every
// pixel carries the same spread whatever its cell position. The lattice is
// set half a pixel back so a size of 1 lands each pixel on its own node, and
// so reads as plain white noise. The change is worked out on the encoded
// picture and added to the linear one as a difference, so a value above white
// (clamped to white on the encoded side, where it gets no grain) keeps its
// excess.
fragment float4 ollin_fx_film_grain(PresentOut in [[stage_in]],
                                    texture2d<float> src [[texture(0)]],
                                    sampler samp [[sampler(0)]],
                                    constant float4 *params [[buffer(0)]]) {
    float amount = params[0].x, size = max(params[0].y, 0.5), pattern = params[0].z;
    float4 s = src.sample(samp, in.uv);
    float3 c = ollin_unpremul(s);
    float3 encoded = linearToSrgb(clamp(c, 0.0, 1.0));

    float2 p = (in.position.xy - 0.5) / size;
    float2 i = floor(p), f = p - i;
    float2 w = f * f * f * (f * (f * 6.0 - 15.0) + 10.0);
    float weights[4] = { (1.0 - w.x) * (1.0 - w.y), w.x * (1.0 - w.y), (1.0 - w.x) * w.y, w.x * w.y };
    // A node's draw is keyed by its whole-number place and the pattern, so no
    // two nodes of a picture share one however far apart they are. The
    // constant is the grain's own, so no other look on the same pixels draws
    // the same number.
    int2 node = int2(i);
    uint stream = uint(pattern) ^ 0x4B4F524Eu;
    float sum = 0.0, power = 0.0;
    for (int k = 0; k < 4; k++) {
        float2 h = random2(uint3(uint(node.x + (k & 1)), uint(node.y + (k >> 1)), stream));
        sum += weights[k] * (h.x + h.y - 1.0);          // triangular, mean 0, variance 1/6
        power += weights[k] * weights[k];
    }
    float n = sum / sqrt(power / 6.0);                   // unit variance at every pixel

    // The tone weight, with a dead zone at both ends: the encode of a white
    // lands a float's rounding under 1, and any nonzero residue there flips
    // eight-bit ties, so black and white must weigh exactly zero.
    float3 tone = encoded * (1.0 - encoded);
    tone = select(tone, float3(0.0), tone < 1e-6);
    float3 spread = 2.0 * amount * sqrt(tone);
    float3 grained = clamp(encoded + spread * n, 0.0, 1.0);
    float3 change = srgbToLinear(grained) - srgbToLinear(encoded);
    return ollin_premul(max(c + change, 0.0), s.a);
}

// pixelate (mosaic): snap to a block grid (params: cols, aspect, channel, hasTint;
// params[1] = tint). channel 0 keeps color; 1 gray; 2/3/4 a single channel as gray.
fragment float4 ollin_fx_pixelate(PresentOut in [[stage_in]],
                                  texture2d<float> src [[texture(0)]],
                                  sampler samp [[sampler(0)]],
                                  constant float4 *params [[buffer(0)]]) {
    float cols = params[0].x, aspect = params[0].y;
    int channel = int(params[0].z); bool hasTint = params[0].w > 0.5;
    float rows = max(1.0, floor(cols / aspect));
    float2 grid = (floor(in.uv * float2(cols, rows)) + 0.5) / float2(cols, rows);
    float4 s = src.sample(samp, grid);
    float3 c = ollin_unpremul(s);
    float v = channel == 4 ? c.b : channel == 3 ? c.g : channel == 2 ? c.r : ollin_luma(c);
    if (channel != 0) c = float3(v);                        // collapse to a gray value
    if (hasTint) {                                          // recolor: dark→tint, light→white
        float3 target = channel != 0 ? float3(1.0) : c;
        c = mix(params[1].rgb, target, v);
    }
    return ollin_premul(c, s.a);
}

// lineScreen: per-cell brightness drives a centered bar's width, painted fg over bg
// (params: scale, softness, angle, aspect; params[1] fg, params[2] bg).
fragment float4 ollin_fx_linescreen(PresentOut in [[stage_in]],
                                    texture2d<float> src [[texture(0)]],
                                    sampler samp [[sampler(0)]],
                                    constant float4 *params [[buffer(0)]]) {
    float scale = params[0].x, soft = params[0].y, angle = params[0].z, aspect = params[0].w;
    float2 p = ollin_rot2(float2(in.uv.x * aspect, in.uv.y), angle) * scale;
    float col = floor(p.x) + 0.5;                           // this column's center
    float l = ollin_luma(ollin_unpremul(src.sample(samp, in.uv)));
    float d = abs(p.x - col) * 2.0;                         // 0 at center … 1 at cell edge
    float val = mix(-soft, 1.0 + soft, clamp(l, 0.0, 1.0)); // brighter → wider bar
    float bar = smoothstep(val - soft, val + soft, d);      // 0 inside the bar
    return ollin_mix_inks(params[1], params[2], bar);       // fg inside, bg outside
}

// MARK: - More color & tone filters

// A hue, saturation, and value as a color (branchless, written from the technique).
static inline float3 ollin_hsv2rgb(float3 c) {
    float4 K = float4(1.0, 2.0 / 3.0, 1.0 / 3.0, 3.0);
    float3 p = abs(fract(c.xxx + K.xyz) * 6.0 - K.www);
    return c.z * mix(K.xxx, clamp(p - K.xxx, 0.0, 1.0), c.y);
}

// solarize (Sabattier): invert the tones above `value` with a soft fold (params:
// value, softness), on the written values: above the cut `Color(white: 0.75)`
// comes back `Color(white: 0.25)`.
fragment float4 ollin_fx_solarize(PresentOut in [[stage_in]],
                                  texture2d<float> src [[texture(0)]],
                                  sampler samp [[sampler(0)]],
                                  constant float4 *params [[buffer(0)]]) {
    float4 s = src.sample(samp, in.uv);
    float3 c = ollin_as_written(ollin_unpremul(s));
    float v = params[0].x, soft = params[0].y;
    float3 w = soft <= 0.0 ? step(v, c) : smoothstep(v - soft, v + soft, c);
    return ollin_premul(ollin_as_stored(clamp(mix(c, 1.0 - c, w), 0.0, 1.0)), s.a);
}

// temperature & tint (white balance): warm/cool by trading red against blue, tint toward
// magenta/green (params: amount, tint).
fragment float4 ollin_fx_temperature(PresentOut in [[stage_in]],
                                     texture2d<float> src [[texture(0)]],
                                     sampler samp [[sampler(0)]],
                                     constant float4 *params [[buffer(0)]]) {
    float4 s = src.sample(samp, in.uv);
    float3 c = ollin_unpremul(s);
    float amount = params[0].x, tint = params[0].y;
    c.r *= 1.0 + amount * 0.25;
    c.b *= 1.0 - amount * 0.25;
    c.g *= 1.0 - tint * 0.25;
    return ollin_premul(max(c, 0.0), s.a);
}

// vibrance: lift saturation most on the muted colors, least on the already-vivid ones
// (params: amount). Negative dulls, the vivid colors first, and stops at gray: the
// share of its color a pixel keeps never goes under zero, since under zero a color
// comes out the other side of gray as its opposite hue (pure red at -1 as cyan).
fragment float4 ollin_fx_vibrance(PresentOut in [[stage_in]],
                                  texture2d<float> src [[texture(0)]],
                                  sampler samp [[sampler(0)]],
                                  constant float4 *params [[buffer(0)]]) {
    float4 s = src.sample(samp, in.uv);
    float3 c = ollin_unpremul(s);
    float amount = params[0].x;
    float sat = max(c.r, max(c.g, c.b)) - min(c.r, min(c.g, c.b));
    float l = ollin_luma(c);
    c = mix(float3(l), c, max(1.0 + amount * (1.0 - sign(amount) * sat), 0.0));
    return ollin_premul(max(c, 0.0), s.a);
}

// exposure: scale linear color by a gain (an exposure stop is 2^stops). Premultiplied:
// scaling rgb and leaving alpha scales the straight color, so it's correct as-is.
fragment float4 ollin_fx_exposure(PresentOut in [[stage_in]],
                                  texture2d<float> src [[texture(0)]],
                                  sampler samp [[sampler(0)]],
                                  constant float4 *params [[buffer(0)]]) {
    float4 s = src.sample(samp, in.uv);
    return float4(s.rgb * params[0].x, s.a);
}

// develop: print a layer of accumulated light. The layer's linear values are
// scaled by an exposure, rolled off by the Reinhard curve x / (1 + x), and laid on
// a ground color added *after* the curve, the whole written as the display value
// itself (no gamma re-encode), which is what gives a sandpainting its deep
// midtones. params[0].x = exposure; params[1] = the ground as display (sRGB) rgb.
fragment float4 ollin_fx_develop(PresentOut in [[stage_in]],
                                 texture2d<float> src [[texture(0)]],
                                 sampler samp [[sampler(0)]],
                                 constant float4 *params [[buffer(0)]]) {
    float3 light = max(src.sample(samp, in.uv).rgb, 0.0) * params[0].x;
    float3 mapped = light / (light + 1.0);
    float3 display = clamp(mapped + params[1].rgb, 0.0, 1.0);
    return float4(srgbToLinear(display), 1.0);
}

// levels: pull [black,white] to [0,1], then bend midtones by gamma, all on the
// written values, so a black point of 0.25 is `Color(white: 0.25)`. A channel
// above the white point is white, as a photo tool leaves it, and the one thing
// let past white is light that came in past it, which stays as bright as it was:
// the result is never brighter than the brighter of white and the texel. So a
// stretch cannot blow a channel out (white through a white point of 0.5 would be
// five times white by the curve alone), a highlight under it is not cut to
// white, and at 0, 1, 1 the texel is handed back as it is.
fragment float4 ollin_fx_levels(PresentOut in [[stage_in]],
                                texture2d<float> src [[texture(0)]],
                                sampler samp [[sampler(0)]],
                                constant float4 *params [[buffer(0)]]) {
    float4 s = src.sample(samp, in.uv);
    float3 c = ollin_unpremul(s);
    float b = params[0].x, w = params[0].y, g = params[0].z;
    if (b == 0.0 && w == 1.0 && g == 1.0) return s;
    float3 leveled = max((ollin_as_written(c) - b) / max(w - b, 1e-4), 0.0);
    leveled = ollin_as_stored(pow(leveled, float3(g)));
    return ollin_premul(min(leveled, max(c, 1.0)), s.a);
}

// colorama: the hue wheel laid along brightness (params: cycles, shift). A pixel
// takes the wheel's color for its own brightness and keeps its own value: the
// hue is `cycles` turns of the wheel from black to white plus `shift`, read on
// the gray a sketch writes for that brightness, so the bands sit evenly along a
// written ramp; the color is the wheel's at full strength, scaled by the pixel's
// largest channel as written. So a gray takes a color (a turn of the pixel's own
// hue would leave a gray gray, since it has none to turn), black stays black, and
// white is the wheel's color where its turns end.
fragment float4 ollin_fx_colorama(PresentOut in [[stage_in]],
                                  texture2d<float> src [[texture(0)]],
                                  sampler samp [[sampler(0)]],
                                  constant float4 *params [[buffer(0)]]) {
    float4 s = src.sample(samp, in.uv);
    float3 c = ollin_unpremul(s);
    float3 written = ollin_as_written(c);
    float value = max(max(written.r, max(written.g, written.b)), 0.0);
    float gray = ollin_as_written(float3(ollin_luma(c))).x;
    float3 wheel = ollin_hsv2rgb(float3(fract(gray * params[0].x + params[0].y), 1.0, 1.0));
    return ollin_premul(ollin_as_stored(wheel * value), s.a);
}

// lumaKey: set alpha from a band of the written brightness (params: low, high,
// invert). Keeps the color, scales alpha, so a too-dark or too-light backdrop drops
// out (premultiplied stays valid). A band that keeps everything is the texel.
fragment float4 ollin_fx_lumakey(PresentOut in [[stage_in]],
                                 texture2d<float> src [[texture(0)]],
                                 sampler samp [[sampler(0)]],
                                 constant float4 *params [[buffer(0)]]) {
    float4 s = src.sample(samp, in.uv);
    float3 c = ollin_unpremul(s);
    float lo = params[0].x, hi = params[0].y; bool inv = params[0].z > 0.5;
    if (!inv && lo <= 0.001 && hi >= 0.999) return s;
    float l = ollin_as_written(float3(ollin_luma(c))).x;
    float soft = 0.03;
    float kLow = lo <= 0.001 ? 1.0 : smoothstep(lo - soft, lo + soft, l);
    float kHigh = hi >= 0.999 ? 1.0 : 1.0 - smoothstep(hi - soft, hi + soft, l);
    float k = kLow * kHigh;
    if (inv) k = 1.0 - k;
    return ollin_premul(c, s.a * clamp(k, 0.0, 1.0));
}

// MARK: - Blur filters

// motion blur: the mean of a row of taps along a line, centered on the pixel
// (params[0].xy: the step from one tap to the next, in the layer's own
// coordinates; .z: how many taps, 64 at most). The CPU lays the row out
// (`Filter.motionBlurTaps`): the step is measured in texels along the angle, so
// the smear is one length whichever way it runs on a layer of any shape, and the
// taps sit a texel apart or closer, so a thin mark comes out a streak and never a
// row of copies. A smear too long for one row runs the fragment twice: a short
// row of close taps first, then a row of taps one short row apart over its
// result, which is the long row taken in two steps.
fragment float4 ollin_fx_motion_blur(PresentOut in [[stage_in]],
                                     texture2d<float> src [[texture(0)]],
                                     sampler samp [[sampler(0)]],
                                     constant float4 *params [[buffer(0)]]) {
    float2 step = params[0].xy;
    int count = clamp(int(params[0].z), 1, 64);
    float middle = 0.5 * float(count - 1);
    float4 acc = float4(0.0);
    for (int i = 0; i < 64; i++) {
        if (i >= count) break;
        acc += src.sample(samp, clamp(in.uv + step * (float(i) - middle), 0.0, 1.0));
    }
    return acc / float(count);
}

// radial (zoom) blur: a row of taps along the ray toward the center, each the
// picture a little smaller. params[0] = (the step from one tap's size to the
// next, as a logarithm; how many taps). The Swift side lays the taps out
// (`Filter.radialBlurPair`): a texel apart or closer at the layer's corner,
// where they are farthest apart, so a thin mark comes out a streak and never a
// row of copies. Steps in size multiply, so a long row is taken in two: a short
// row of close taps, then a row one short row apart over its result. Each tap
// is weighed by its size, which is the plain average over the sizes between
// the first and the last.
fragment float4 ollin_fx_radial_blur(PresentOut in [[stage_in]],
                                     texture2d<float> src [[texture(0)]],
                                     sampler samp [[sampler(0)]],
                                     constant float4 *params [[buffer(0)]]) {
    float step = params[0].x;
    int count = clamp(int(params[0].y), 1, 64);
    float2 dir = in.uv - 0.5;
    float4 acc = float4(0.0);
    float weight = 0.0;
    for (int i = 0; i < 64; i++) {
        if (i >= count) break;
        float size = exp(-step * float(i));
        acc += size * src.sample(samp, 0.5 + dir * size);
        weight += size;
    }
    return acc / weight;
}

// bilateral: edge-preserving smoothing — a spatial Gaussian weighted down where a
// neighbor's color differs (params: texel.xy, radius, sigma). Flat areas blur, edges stay.
fragment float4 ollin_fx_bilateral(PresentOut in [[stage_in]],
                                   texture2d<float> src [[texture(0)]],
                                   sampler samp [[sampler(0)]],
                                   constant float4 *params [[buffer(0)]]) {
    float2 texel = params[0].xy;
    int radius = int(clamp(params[0].z, 1.0, 6.0));
    float sigma = params[0].w;
    float4 center = src.sample(samp, in.uv);
    float3 cc = ollin_unpremul(center);
    float sigS = max(1.0, float(radius)) * 0.5;
    float3 sum = float3(0.0); float wsum = 0.0;
    for (int j = -6; j <= 6; j++) {
        if (j < -radius || j > radius) continue;
        for (int i = -6; i <= 6; i++) {
            if (i < -radius || i > radius) continue;
            float2 off = float2(float(i), float(j));
            float3 s = ollin_unpremul(src.sample(samp, in.uv + off * texel));
            float ws = exp(-dot(off, off) / (2.0 * sigS * sigS));
            float3 dc = s - cc;
            float wr = exp(-dot(dc, dc) / (2.0 * sigma * sigma));
            float w = ws * wr;
            sum += s * w; wsum += w;
        }
    }
    return ollin_premul(sum / max(wsum, 1e-4), center.a);
}

// MARK: - More stylize filters

// emboss: light the luminance slope along `angle` as a gray relief (params: texel.xy, amount, angle).
fragment float4 ollin_fx_emboss(PresentOut in [[stage_in]],
                                texture2d<float> src [[texture(0)]],
                                sampler samp [[sampler(0)]],
                                constant float4 *params [[buffer(0)]]) {
    float2 t = params[0].xy;
    float amount = params[0].z, angle = params[0].w;
    float2 dir = float2(cos(angle), sin(angle)) * t;
    float a = ollin_luma(ollin_unpremul(src.sample(samp, in.uv - dir)));
    float b = ollin_luma(ollin_unpremul(src.sample(samp, in.uv + dir)));
    float e = clamp((b - a) * amount + 0.5, 0.0, 1.0);
    return float4(float3(e), 1.0);
}

// oil paint (Kuwahara region filter, written from the technique): replace each pixel with
// the mean of whichever of its four corner quadrants has the least color variance, so
// detail flattens into paint patches but edges stay crisp (params: texel.xy, radius).
// The means are taken of what the layer holds, color under its alpha, and a
// quadrant's color is its summed light over its summed coverage: an empty texel
// then weighs nothing, where a mean of colors already divided by their alpha
// counts it as black and darkens a see-through shape's rim. A quadrant that
// holds nothing has no color to give and is passed over.
fragment float4 ollin_fx_oilpaint(PresentOut in [[stage_in]],
                                  texture2d<float> src [[texture(0)]],
                                  sampler samp [[sampler(0)]],
                                  constant float4 *params [[buffer(0)]]) {
    float2 t = params[0].xy;
    int radius = int(clamp(params[0].z, 1.0, 8.0));
    float4 center = src.sample(samp, in.uv);
    float n = float((radius + 1) * (radius + 1));
    float3 bestMean = ollin_unpremul(center);
    float bestVar = 1e9;
    int2 quad[4] = { int2(-1, -1), int2(1, -1), int2(-1, 1), int2(1, 1) };
    for (int k = 0; k < 4; k++) {
        float4 m = float4(0.0), s2 = float4(0.0);
        for (int j = 0; j <= 8; j++) {
            if (j > radius) break;
            for (int i = 0; i <= 8; i++) {
                if (i > radius) break;
                float2 off = float2(float(i * quad[k].x), float(j * quad[k].y)) * t;
                float4 c = src.sample(samp, in.uv + off);
                m += c; s2 += c * c;
            }
        }
        float4 mean = m / n;
        float4 v4 = abs(s2 / n - mean * mean);
        float v = v4.r + v4.g + v4.b + v4.a;
        if (m.a > 1e-4 && v < bestVar) { bestVar = v; bestMean = m.rgb / m.a; }
    }
    return ollin_premul(bestMean, center.a);
}

// One AA'd hatch stripe set: ~0 on a stripe, →1 between, oriented by `angle`.
static inline float ollin_hatch(float2 p, float angle, float phase) {
    float v = abs(sin((cos(angle) * p.x + sin(angle) * p.y) * 3.14159265 + phase));
    float aa = fwidth(v) + 1e-4;
    return smoothstep(0.0, aa * 3.0, v);
}

// crosshatch: stack rotated hatch sets at darkening thresholds (params: scale, aspect;
// params[1] fg, params[2] bg) — the pencil-shading look.
fragment float4 ollin_fx_crosshatch(PresentOut in [[stage_in]],
                                    texture2d<float> src [[texture(0)]],
                                    sampler samp [[sampler(0)]],
                                    constant float4 *params [[buffer(0)]]) {
    float scale = params[0].x, aspect = params[0].y;
    float l = ollin_luma(ollin_unpremul(src.sample(samp, in.uv)));
    float2 p = float2(in.uv.x * aspect, in.uv.y) * scale;
    float ink = 1.0;                                   // 1 = paper, 0 = full ink
    if (l < 0.85) ink = min(ink, ollin_hatch(p, 0.785, 0.0));     //  /
    if (l < 0.60) ink = min(ink, ollin_hatch(p, -0.785, 0.0));    //  \
    if (l < 0.35) ink = min(ink, ollin_hatch(p, 0.0, 0.0));       //  |
    if (l < 0.15) ink = min(ink, ollin_hatch(p, 1.5708, 0.0));    //  -
    return ollin_mix_inks(params[1], params[2], ink);
}

// toon: quantize brightness into bands (keeping hue) and ink the Sobel edges over them
// (params: levels, edges, texel.xy).
fragment float4 ollin_fx_toon(PresentOut in [[stage_in]],
                              texture2d<float> src [[texture(0)]],
                              sampler samp [[sampler(0)]],
                              constant float4 *params [[buffer(0)]]) {
    float levels = params[0].x, edgeAmt = params[0].y;
    float2 t = params[0].zw;
    float4 s = src.sample(samp, in.uv);
    float3 c = ollin_unpremul(s);
    float l = ollin_luma(c);
    float ql = floor(l * levels) / levels + 0.5 / levels;
    c *= (l > 1e-4) ? (ql / l) : 1.0;                  // rescale to the band, keep hue
    float l00 = ollin_luma(ollin_unpremul(src.sample(samp, in.uv + t * float2(-1, -1))));
    float l10 = ollin_luma(ollin_unpremul(src.sample(samp, in.uv + t * float2( 0, -1))));
    float l20 = ollin_luma(ollin_unpremul(src.sample(samp, in.uv + t * float2( 1, -1))));
    float l01 = ollin_luma(ollin_unpremul(src.sample(samp, in.uv + t * float2(-1,  0))));
    float l21 = ollin_luma(ollin_unpremul(src.sample(samp, in.uv + t * float2( 1,  0))));
    float l02 = ollin_luma(ollin_unpremul(src.sample(samp, in.uv + t * float2(-1,  1))));
    float l12 = ollin_luma(ollin_unpremul(src.sample(samp, in.uv + t * float2( 0,  1))));
    float l22 = ollin_luma(ollin_unpremul(src.sample(samp, in.uv + t * float2( 1,  1))));
    float gx = (l20 + 2.0 * l21 + l22) - (l00 + 2.0 * l01 + l02);
    float gy = (l02 + 2.0 * l12 + l22) - (l00 + 2.0 * l10 + l20);
    float edge = 1.0 - clamp(length(float2(gx, gy)) * edgeAmt, 0.0, 1.0);
    return ollin_premul(clamp(c * edge, 0.0, 1.0), s.a);
}

// MARK: - XDoG (the flow-based extended difference of Gaussians, written from the technique)
//
// Three fragments and a blur make the filter. The first writes the structure tensor of
// the brightness; the renderer blurs it, so that the direction read at a texel is the
// direction of its neighborhood; the second takes a difference of Gaussians as a
// one-dimensional filter across that direction; the third gathers the response along it
// and cuts the result into ink and paper.

// The brightness one tap reads: the layer over the paper (its premultiplied color plus
// what the paper shows through), encoded the way a display shows it. The thresholds
// are quoted on that scale, and an edge in a shadow should count as much as one in the
// light, which a linear reading does not give.
static inline float ollin_xdog_luma(texture2d<float> src, sampler samp, float2 uv, float paper) {
    float4 s = src.sample(samp, uv, level(0.0));
    float l = ollin_luma(s.rgb) + (1.0 - s.a) * paper;
    return linearToSrgb(float3(l)).x;
}

// The edge tangent at one texel of the smoothed tensor (E, F, G in rgb): the
// perpendicular of the major eigenvector, which points across the edge. That vector
// has two spellings, and each vanishes for one axis-aligned edge (the first when the
// edge runs down, the second when it runs across), so the one that cannot is picked
// by which diagonal term is larger. A flat texel has no direction of its own and
// takes a fixed one, so a walk through it still moves.
static inline float2 ollin_xdog_tangent(float3 g) {
    float E = g.x, F = g.y, G = g.z;
    float root = sqrt(max((E - G) * (E - G) + 4.0 * F * F, 0.0));
    float lambda1 = 0.5 * (E + G + root);
    float2 v = E >= G ? float2(lambda1 - G, F) : float2(F, lambda1 - E);
    float len = length(v);
    return len > 1e-6 ? float2(-v.y, v.x) / len : float2(0.0, 1.0);
}

// xdog, pass 1: the structure tensor of the brightness, the Sobel gradient's outer
// product (E = gx², F = gx gy, G = gy²), with the gradient scaled to one texel so the
// numbers stay inside a half float (params[0].xy = texel size, .z = paper brightness).
fragment float4 ollin_fx_xdog_tensor(PresentOut in [[stage_in]],
                                     texture2d<float> src [[texture(0)]],
                                     sampler samp [[sampler(0)]],
                                     constant float4 *params [[buffer(0)]]) {
    float2 t = params[0].xy;
    float paper = params[0].z;
    float l00 = ollin_xdog_luma(src, samp, in.uv + t * float2(-1, -1), paper);
    float l10 = ollin_xdog_luma(src, samp, in.uv + t * float2( 0, -1), paper);
    float l20 = ollin_xdog_luma(src, samp, in.uv + t * float2( 1, -1), paper);
    float l01 = ollin_xdog_luma(src, samp, in.uv + t * float2(-1,  0), paper);
    float l21 = ollin_xdog_luma(src, samp, in.uv + t * float2( 1,  0), paper);
    float l02 = ollin_xdog_luma(src, samp, in.uv + t * float2(-1,  1), paper);
    float l12 = ollin_xdog_luma(src, samp, in.uv + t * float2( 0,  1), paper);
    float l22 = ollin_xdog_luma(src, samp, in.uv + t * float2( 1,  1), paper);
    float gx = ((l20 + 2.0 * l21 + l22) - (l00 + 2.0 * l01 + l02)) * 0.125;
    float gy = ((l02 + 2.0 * l12 + l22) - (l00 + 2.0 * l10 + l20)) * 0.125;
    return float4(gx * gx, gx * gy, gy * gy, 1.0);
}

// xdog, pass 2: the difference of Gaussians as a one-dimensional filter across the
// edge, along the gradient direction the smoothed tensor gives (params[0].xy = texel
// size, .z = the smaller sigma, .w = the sharpening p; params[1].x = paper brightness).
// Each step advances one texel along the direction's longer axis, the two Gaussians
// are normalized over the taps they reached, and the result is the brightness pushed
// by p times their difference: (1 + p) G_σ - p G_kσ with k = 1.6, the ratio at which a
// difference of Gaussians best stands in for the Laplacian of one. The tangent is carried
// along in gb, so the next pass reads one texture.
fragment float4 ollin_fx_xdog_across(PresentOut in [[stage_in]],
                                     texture2d<float> src [[texture(0)]],
                                     texture2d<float> tensor [[texture(1)]],
                                     sampler samp [[sampler(0)]],
                                     constant float4 *params [[buffer(0)]]) {
    float2 texel = params[0].xy;
    float sigmaE = params[0].z, p = params[0].w;
    float paper = params[1].x;
    float sigmaR = 1.6 * sigmaE;
    float2 tangent = ollin_xdog_tangent(tensor.sample(samp, in.uv, level(0.0)).xyz);
    float2 n = float2(tangent.y, -tangent.x);
    float2 nabs = abs(n);
    float ds = 1.0 / max(max(nabs.x, nabs.y), 1e-4);
    float twoE = 2.0 * sigmaE * sigmaE, twoR = 2.0 * sigmaR * sigmaR;
    float halfWidth = 3.0 * sigmaR;
    float2 sum = float2(ollin_xdog_luma(src, samp, in.uv, paper));
    float2 norm = float2(1.0);
    for (int i = 1; i <= 64; i += 1) {
        float d = float(i) * ds;
        if (d > halfWidth) { break; }
        float2 w = float2(exp(-d * d / twoE), exp(-d * d / twoR));
        float2 offset = n * d * texel;
        float c = ollin_xdog_luma(src, samp, in.uv + offset, paper)
                + ollin_xdog_luma(src, samp, in.uv - offset, paper);
        sum += w * c;
        norm += 2.0 * w;
    }
    sum /= norm;
    float s = (1.0 + p) * sum.x - p * sum.y;
    return float4(s, tangent, 1.0);
}

// The running integral of the cut, so a pixel can average it over its own footprint:
// below the threshold the cut is 1 + tanh((x - threshold) / s), whose integral is
// s ln(1 + e^(2 (x - threshold) / s)); at and above it the cut is 1. A softness of
// zero is the plain step, whose integral is the distance past the threshold.
static inline float ollin_xdog_cut_integral(float x, float threshold, float s) {
    float y = x - threshold;
    if (s <= 0.0) { return max(y, 0.0); }
    return y < 0.0 ? s * log(1.0 + exp(2.0 * y / s)) : s * 0.6931471806 + y;
}

// xdog, pass 3: the response gathered along the edge, walked both ways from the pixel
// in one-texel steps that follow the tangent stored beside it (the walk keeps its
// heading where the stored sign flips, since a tangent has none of its own), each
// step weighted by a Gaussian of params[0].z texels. Then the cut: paper (1) at and
// above the threshold params[0].w, and 1 + tanh((u - threshold) / softness) below it,
// a hard step when params[1].x is zero. The cut is averaged over the pixel's own
// footprint (the response's screen-space derivative), which is what keeps a hard
// step anti-aliased and leaves a ramp wider than a pixel exactly as written. Painted
// foreground (params[2]) over background (params[3]).
fragment float4 ollin_fx_xdog_along(PresentOut in [[stage_in]],
                                    texture2d<float> response [[texture(0)]],
                                    sampler samp [[sampler(0)]],
                                    constant float4 *params [[buffer(0)]]) {
    float2 texel = params[0].xy;
    float sigmaM = params[0].z, threshold = params[0].w;
    float softness = params[1].x;
    float sum = response.sample(samp, in.uv, level(0.0)).x;
    float norm = 1.0;
    int steps = int(ceil(3.0 * sigmaM));
    float twoM = 2.0 * sigmaM * sigmaM;
    for (int way = -1; way <= 1; way += 2) {
        float2 p = in.uv;
        float2 heading = float2(0.0);
        for (int i = 1; i <= steps; i += 1) {
            float2 d = response.sample(samp, p, level(0.0)).yz;
            if (dot(d, heading) < 0.0) { d = -d; }
            p += d * texel * float(way);
            if (any(p < 0.0) || any(p > 1.0)) { break; }
            float w = exp(-float(i * i) / twoM);
            sum += w * response.sample(samp, p, level(0.0)).x;
            norm += w;
            heading = d;
        }
    }
    float u = sum / norm;
    float footprint = max(fwidth(u), 1e-5);
    float v = (ollin_xdog_cut_integral(u + 0.5 * footprint, threshold, softness)
             - ollin_xdog_cut_integral(u - 0.5 * footprint, threshold, softness)) / footprint;
    return ollin_mix_inks(params[2], params[3], clamp(v, 0.0, 1.0));
}

// brushwork: the anisotropic Kuwahara filter, paint patches drawn out along the
// picture's own flow. Written from the technique.

// brushwork, pass 1: the structure tensor of the color. Each channel's Sobel gradient
// is taken over the layer read as a display shows it over white paper (so empty space
// is paper and an edge in a shadow counts as much as one in the light), and the three
// are summed as one outer product (E = fx·fx, F = fx·fy, G = fy·fy), with the gradient
// scaled to one texel so the numbers stay inside a half float (params[0].xy = texel).
// params[0].z asks for the tensor to be normalized to unit length first, which costs
// nothing to a reader that wants only its direction or its anisotropy (both are
// ratios). It is what lets a gradient too gentle to survive a half float at all,
// a tone that crosses the whole canvas, still say which way the picture runs.
static inline float3 ollin_brushwork_read(texture2d<float> src, sampler samp, float2 uv) {
    float4 s = src.sample(samp, uv, level(0.0));
    return linearToSrgb(saturate(s.rgb + (1.0 - s.a)));
}

fragment float4 ollin_fx_brushwork_tensor(PresentOut in [[stage_in]],
                                          texture2d<float> src [[texture(0)]],
                                          sampler samp [[sampler(0)]],
                                          constant float4 *params [[buffer(0)]]) {
    float2 t = params[0].xy;
    float3 c00 = ollin_brushwork_read(src, samp, in.uv + t * float2(-1, -1));
    float3 c10 = ollin_brushwork_read(src, samp, in.uv + t * float2( 0, -1));
    float3 c20 = ollin_brushwork_read(src, samp, in.uv + t * float2( 1, -1));
    float3 c01 = ollin_brushwork_read(src, samp, in.uv + t * float2(-1,  0));
    float3 c21 = ollin_brushwork_read(src, samp, in.uv + t * float2( 1,  0));
    float3 c02 = ollin_brushwork_read(src, samp, in.uv + t * float2(-1,  1));
    float3 c12 = ollin_brushwork_read(src, samp, in.uv + t * float2( 0,  1));
    float3 c22 = ollin_brushwork_read(src, samp, in.uv + t * float2( 1,  1));
    float3 gx = ((c20 + 2.0 * c21 + c22) - (c00 + 2.0 * c01 + c02)) * 0.125;
    float3 gy = ((c02 + 2.0 * c12 + c22) - (c00 + 2.0 * c10 + c20)) * 0.125;
    float3 s = float3(dot(gx, gx), dot(gx, gy), dot(gy, gy));
    if (params[0].z > 0.5) {
        float m = length(s);
        s = m > 1e-24 ? s / m : float3(0.0);
    }
    return float4(s, 1.0);
}

// brushwork, pass 2: the filter over the layer and the smoothed tensor. The tensor's
// eigenvalues give the edge direction and an anisotropy A from 0 (flat) to 1 (one
// clear edge). The brush is an ellipse of radius r drawn out to r·(α+A)/α along the
// edge and squeezed to r·α/(α+A) across it, mapped onto the unit disc and cut into
// eight overlapping sectors by the polynomial weights [(x + ζ) − η·y²]₊² under a
// Gaussian of sigma 0.4, normalized at each tap so the sectors partition the Gaussian.
// Each sector gathers a weighted mean and variance, and the pixel is the means blended
// by 1/(1 + s^q), the spread s on the 8-bit scale the technique quotes, so the flattest
// sector wins by the exponent q. The means are of the premultiplied linear color, so
// the result composites right; the variance is of the display color over paper
// (params[0].xy = texel, .z = r, .w = α; params[1].x = q, .y = ζ, .z = η).
fragment float4 ollin_fx_brushwork(PresentOut in [[stage_in]],
                                   texture2d<float> src [[texture(0)]],
                                   texture2d<float> tensor [[texture(1)]],
                                   sampler samp [[sampler(0)]],
                                   constant float4 *params [[buffer(0)]]) {
    float2 texel = params[0].xy;
    float r = params[0].z, alpha = params[0].w;
    float q = params[1].x, zeta = params[1].y, eta = params[1].z;

    float3 g = tensor.sample(samp, in.uv, level(0.0)).xyz;
    float E = g.x, F = g.y, G = g.z;
    float root = sqrt(max((E - G) * (E - G) + 4.0 * F * F, 0.0));
    float l1 = 0.5 * (E + G + root), l2 = 0.5 * (E + G - root);
    float A = (l1 + l2) > 1e-12 ? clamp((l1 - l2) / (l1 + l2), 0.0, 1.0) : 0.0;
    float2 along = ollin_xdog_tangent(g);
    float2 across = float2(-along.y, along.x);
    float a = r * (alpha + A) / alpha;
    float b = r * alpha / (alpha + A);
    // The ellipse's bounding box in texels: the reach of a·along and b·across per axis.
    int maxX = int(ceil(sqrt(a * a * along.x * along.x + b * b * across.x * across.x)));
    int maxY = int(ceil(sqrt(a * a * along.y * along.y + b * b * across.y * across.y)));

    float4 m[8];
    float3 e1[8], e2[8];
    float wsum[8];
    for (int k = 0; k < 8; k++) { m[k] = 0.0; e1[k] = 0.0; e2[k] = 0.0; wsum[k] = 0.0; }

    for (int j = -maxY; j <= maxY; j++) {
        for (int i = -maxX; i <= maxX; i++) {
            float2 d = float2(i, j);
            float2 v = float2(dot(d, along) / a, dot(d, across) / b);
            float vv = dot(v, v);
            if (vv > 1.0) { continue; }
            float4 c = src.sample(samp, in.uv + d * texel, level(0.0));
            float3 e = linearToSrgb(saturate(c.rgb + (1.0 - c.a)));
            float w[8];
            float z;
            float vxx = zeta - eta * v.x * v.x;
            float vyy = zeta - eta * v.y * v.y;
            z = max(0.0,  v.y + vxx); w[0] = z * z;
            z = max(0.0, -v.x + vyy); w[2] = z * z;
            z = max(0.0, -v.y + vxx); w[4] = z * z;
            z = max(0.0,  v.x + vyy); w[6] = z * z;
            float2 u = 0.70710678 * float2(v.x - v.y, v.x + v.y);
            vxx = zeta - eta * u.x * u.x;
            vyy = zeta - eta * u.y * u.y;
            z = max(0.0,  u.y + vxx); w[1] = z * z;
            z = max(0.0, -u.x + vyy); w[3] = z * z;
            z = max(0.0, -u.y + vxx); w[5] = z * z;
            z = max(0.0,  u.x + vyy); w[7] = z * z;
            float sum = w[0] + w[1] + w[2] + w[3] + w[4] + w[5] + w[6] + w[7];
            float gauss = exp(-3.125 * vv) / max(sum, 1e-8);
            for (int k = 0; k < 8; k++) {
                float wk = w[k] * gauss;
                m[k] += c * wk;
                e1[k] += e * wk;
                e2[k] += e * e * wk;
                wsum[k] += wk;
            }
        }
    }

    float4 out = 0.0;
    float total = 0.0;
    for (int k = 0; k < 8; k++) {
        if (wsum[k] <= 1e-8) { continue; }
        float inv = 1.0 / wsum[k];
        float3 mean = e1[k] * inv;
        float3 var = max(e2[k] * inv - mean * mean, 0.0);
        float spread = 255.0 * sqrt(var.r + var.g + var.b);
        // A sharpness of 0 weighs every sector alike, flat ones included (0 to the 0).
        float ak = 1.0 / (1.0 + (q > 0.0 ? pow(spread, q) : 1.0));
        out += m[k] * inv * ak;
        total += ak;
    }
    return total > 0.0 ? out / total : src.sample(samp, in.uv, level(0.0));
}

// MARK: - Shock (coherence-enhancing filtering, written from the technique)
//
// Smoothing along the picture's flow and a shock across it, round after round. A
// round reads the structure tensor of the color, smooths the layer by line integral
// convolution along the tensor's minor eigenvector (the direction of least change),
// reads the tensor again over the smoothed layer, and sharpens across its major
// eigenvector with a shock filter: a pixel on the bright side of an inflection
// takes the brightest pixel within reach along that direction, one on the dark side
// the darkest, so a soft transition snaps to a step while everything along an edge
// is drawn out into one coherent stroke. A last convolution along the flow at a
// small sigma anti-aliases the steps.

// The anisotropy of a tensor: 0 in a flat or isotropic texel, 1 on one clear edge.
static inline float ollin_shock_anisotropy(float3 g) {
    float E = g.x, F = g.y, G = g.z;
    float root = sqrt(max((E - G) * (E - G) + 4.0 * F * F, 0.0));
    float sum = E + G;
    return sum > 1e-12 ? clamp(root / sum, 0.0, 1.0) : 0.0;
}

// The brightness the shock reads: the layer as a display shows it over white paper.
static inline float ollin_shock_gray(texture2d<float> src, sampler samp, float2 uv) {
    float4 s = src.sample(samp, uv, level(0.0));
    float l = ollin_luma(s.rgb) + (1.0 - s.a);
    return linearToSrgb(float3(saturate(l))).x;
}

// shock, pass 1: the structure tensor of the color, taken the way brushwork takes it
// (each channel's Sobel gradient over the display color on white paper, the outer
// products summed, scaled to one texel). Where the gradient is too small to say
// which way the picture runs (its magnitude under params[0].z) the texel keeps the
// direction the previous estimate found, read from the previous smoothed tensor in
// texture 1 when params[0].w says there is one, so a region the rounds have
// flattened still knows its flow.
fragment float4 ollin_fx_shock_tensor(PresentOut in [[stage_in]],
                                      texture2d<float> src [[texture(0)]],
                                      texture2d<float> previous [[texture(1)]],
                                      sampler samp [[sampler(0)]],
                                      constant float4 *params [[buffer(0)]]) {
    float2 t = params[0].xy;
    float floorMagnitude = params[0].z;
    bool hasPrevious = params[0].w > 0.5;
    float3 c00 = ollin_brushwork_read(src, samp, in.uv + t * float2(-1, -1));
    float3 c10 = ollin_brushwork_read(src, samp, in.uv + t * float2( 0, -1));
    float3 c20 = ollin_brushwork_read(src, samp, in.uv + t * float2( 1, -1));
    float3 c01 = ollin_brushwork_read(src, samp, in.uv + t * float2(-1,  0));
    float3 c21 = ollin_brushwork_read(src, samp, in.uv + t * float2( 1,  0));
    float3 c02 = ollin_brushwork_read(src, samp, in.uv + t * float2(-1,  1));
    float3 c12 = ollin_brushwork_read(src, samp, in.uv + t * float2( 0,  1));
    float3 c22 = ollin_brushwork_read(src, samp, in.uv + t * float2( 1,  1));
    float3 gx = ((c20 + 2.0 * c21 + c22) - (c00 + 2.0 * c01 + c02)) * 0.125;
    float3 gy = ((c02 + 2.0 * c12 + c22) - (c00 + 2.0 * c10 + c20)) * 0.125;
    float3 s = float3(dot(gx, gx), dot(gx, gy), dot(gy, gy));
    if (hasPrevious && sqrt(s.x * s.x + s.z * s.z + 2.0 * s.y * s.y) < floorMagnitude) {
        s = previous.sample(samp, in.uv, level(0.0)).xyz;
    }
    return float4(s, 1.0);
}

// shock, pass 2: line integral convolution along the flow. From the pixel, a walk
// each way along the smoothed tensor's minor eigenvector in one-texel steps, each a
// second-order Runge-Kutta step (the direction re-read at the half step, the tensor
// sampled bilinearly), the heading kept through the eigenvector's sign flips since
// a tensor has orientation but no direction. The layer's color is gathered under a
// Gaussian whose sigma adapts to the pixel's anisotropy, σ̃ = ¼ σ (1 + A)², so a
// clear straight edge is smoothed the whole reach and a flat or curved
// neighborhood a quarter of it (params[0].xy = texel, .z = σ, .w = 1 to adapt or 0
// to hold σ as given, the edge-smoothing pass).
fragment float4 ollin_fx_shock_flow(PresentOut in [[stage_in]],
                                    texture2d<float> src [[texture(0)]],
                                    texture2d<float> tensor [[texture(1)]],
                                    sampler samp [[sampler(0)]],
                                    constant float4 *params [[buffer(0)]]) {
    float2 texel = params[0].xy;
    float sigma = params[0].z;
    bool adaptive = params[0].w > 0.5;
    float3 g0 = tensor.sample(samp, in.uv, level(0.0)).xyz;
    float A = ollin_shock_anisotropy(g0);
    float s = adaptive ? 0.25 * sigma * (1.0 + A) * (1.0 + A) : sigma;
    int steps = min(int(ceil(2.0 * s)), 64);
    float two = 2.0 * s * s;
    float4 sum = src.sample(samp, in.uv, level(0.0));
    float norm = 1.0;
    float2 t0 = ollin_xdog_tangent(g0);
    for (int way = -1; way <= 1; way += 2) {
        float2 p = in.uv;
        float2 heading = t0 * float(way);
        for (int i = 1; i <= steps; i += 1) {
            float2 d = ollin_xdog_tangent(tensor.sample(samp, p, level(0.0)).xyz);
            if (dot(d, heading) < 0.0) { d = -d; }
            float2 dm = ollin_xdog_tangent(tensor.sample(samp, p + 0.5 * d * texel, level(0.0)).xyz);
            if (dot(dm, d) < 0.0) { dm = -dm; }
            p += dm * texel;
            if (any(p < 0.0) || any(p > 1.0)) { break; }
            float w = exp(-float(i * i) / two);
            sum += w * src.sample(samp, p, level(0.0));
            norm += w;
            heading = dm;
        }
    }
    return sum / norm;
}

// shock, pass 3: the shock across the flow. The sign is read from a one-dimensional
// Laplacian of Gaussian of the brightness (texture 2: the layer, or the layer
// blurred) along the major eigenvector, scale-normalized, σ² G''(t) = (t² − σ²) /
// (√(2π) σ³) e^{−t²/2σ²}, sampled at a step of one texel along the direction's
// longer axis and made zero-sum, so a ramp reads as no curvature and only a bend
// counts. Negative past the threshold (the bright side of an inflection) takes the
// brightest pixel within `radius` texels along that direction, positive the darkest,
// and anything in between keeps the pixel; the candidates are texel centers, so the
// pixel taken is one the layer holds (params[0].xy = texel, .z = σ, .w = radius;
// params[1].x = threshold).
fragment float4 ollin_fx_shock_sharpen(PresentOut in [[stage_in]],
                                       texture2d<float> src [[texture(0)]],
                                       texture2d<float> tensor [[texture(1)]],
                                       texture2d<float> gray [[texture(2)]],
                                       sampler samp [[sampler(0)]],
                                       constant float4 *params [[buffer(0)]]) {
    float2 texel = params[0].xy;
    float sigma = params[0].z;
    int radius = int(params[0].w);
    float threshold = params[1].x;
    float2 tangent = ollin_xdog_tangent(tensor.sample(samp, in.uv, level(0.0)).xyz);
    float2 n = float2(tangent.y, -tangent.x);
    float2 nabs = abs(n);
    float ds = 1.0 / max(max(nabs.x, nabs.y), 1e-4);
    int taps = min(int(ceil(3.0 * sigma / ds)), 32);
    float twoS = 2.0 * sigma * sigma;
    float wv = -sigma * sigma * ollin_shock_gray(gray, samp, in.uv);
    float wsum = -sigma * sigma;
    float vsum = ollin_shock_gray(gray, samp, in.uv);
    float count = 1.0;
    for (int k = 1; k <= taps; k += 1) {
        float d = float(k) * ds;
        float w = (d * d - sigma * sigma) * exp(-d * d / twoS);
        float2 offset = n * d * texel;
        float v = ollin_shock_gray(gray, samp, in.uv + offset) + ollin_shock_gray(gray, samp, in.uv - offset);
        wv += w * v;
        wsum += 2.0 * w;
        vsum += v;
        count += 2.0;
    }
    float z = (wv - wsum / count * vsum) * ds / (2.5066283 * sigma * sigma * sigma);

    float4 out = src.sample(samp, in.uv, level(0.0));
    if (z > threshold || z < -threshold) {
        bool wantDarkest = z > 0.0;
        float best = ollin_shock_gray(src, samp, in.uv);
        float2 size = 1.0 / texel;
        for (int k = -radius; k <= radius; k += 1) {
            if (k == 0) { continue; }
            float2 q = (floor(in.uv * size + float(k) * n) + 0.5) * texel;
            float gq = ollin_shock_gray(src, samp, q);
            if (wantDarkest ? gq < best : gq > best) {
                best = gq;
                out = src.sample(samp, q, level(0.0));
            }
        }
    }
    return out;
}

// MARK: - Hatching (pen strokes along the picture's own flow, written from the technique)
//
// The picture drawn as pen work. A stroke texture comes from a line integral
// convolution of value noise along the smoothed structure tensor's minor
// eigenvector: the walk averages the noise along the flow and leaves it untouched
// across it, so the noise comes out combed into marks about one spacing wide and
// one length long, and the marks bend with whatever the picture is made of. Tone
// then decides which marks are inked. The convolution's value is turned into its
// own rank, near enough uniform over 0…1, and every mark under the pixel's
// darkness is drawn, so the share of paper the ink covers is the share the picture
// is dark. Layers past the first run across the flow, and at three between the
// two, each taking on what the layer before it left, which is how a pen reaches a
// tone one direction cannot.

// The direction layer `k` hatches in: along the flow, across it, or between them.
static inline float2 ollin_hatch_direction(float3 g, int layer) {
    float2 t = ollin_xdog_tangent(g);
    float2 n = float2(-t.y, t.x);
    if (layer == 1) { return n; }
    if (layer >= 2) { return normalize(t + n); }
    return t;
}

// The spread of the value noise the strokes are combed out of: the variance of a
// smoothstep-blended draw of four uniform per-cell values, 0.046 measured over
// four million samples. It is what turns a convolution into a rank below.
constant float ollin_hatch_spread = 0.046;

// One layer's stroke texture at a pixel. Value noise of cell size `spacing` is
// averaged along the layer's own direction field over 2·steps + 1 one-texel
// second-order Runge-Kutta steps (the direction re-read at the half step, the
// heading carried through the eigenvector's sign flips, since a tensor has an
// orientation and no direction), then standardized and pushed through the normal
// distribution so the answer is a rank: cutting it at a darkness inks that share
// of the paper. Only one sample in `spacing` is telling the average anything new,
// since that is how far the walk travels before it reaches a new cell, and the
// count of independent draws is what sets the spread of the average. `salt` moves
// one layer's noise off the next one's.
static inline float ollin_hatch_rank(texture2d<float> tensor, sampler samp, float2 uv,
                                     float2 texel, float spacing, int steps,
                                     int layer, float salt) {
    float2 size = 1.0 / texel;
    float scale = 1.0 / max(spacing, 1.0);
    float sum = ollin_vnoise(uv * size * scale + salt);
    float count = 1.0;
    float2 d0 = ollin_hatch_direction(tensor.sample(samp, uv, level(0.0)).xyz, layer);
    for (int way = -1; way <= 1; way += 2) {
        float2 p = uv;
        float2 heading = d0 * float(way);
        for (int i = 1; i <= steps; i += 1) {
            float2 d = ollin_hatch_direction(tensor.sample(samp, p, level(0.0)).xyz, layer);
            if (dot(d, heading) < 0.0) { d = -d; }
            float2 dm = ollin_hatch_direction(tensor.sample(samp, p + 0.5 * d * texel, level(0.0)).xyz, layer);
            if (dot(dm, d) < 0.0) { dm = -dm; }
            p += dm * texel;
            if (any(p < 0.0) || any(p > 1.0)) { break; }
            sum += ollin_vnoise(p * size * scale + salt);
            count += 1.0;
            heading = dm;
        }
    }
    float independent = max(count / max(spacing, 1.0), 1.0);
    float sigma = sqrt(ollin_hatch_spread / independent);
    float z = (sum / count - 0.5) / max(sigma, 1e-5);
    // The normal distribution's own tail, as the hyperbolic tangent standing in for
    // the error function (which Metal does not carry), √(2/π)(z + 0.044715 z³),
    // right to a third of a thousandth over the whole range.
    return saturate(0.5 * (1.0 + tanh(0.7978845608 * (z + 0.044715 * z * z * z))));
}

// hatching: the layers laid down in order over the paper. Each covers the share of
// it the darkness left over asks for, capped short of a full cover for every layer
// but the last so a second direction has something to do, and each cut is
// anti-aliased over the pixel's own footprint in the rank. The picture is read as
// the colors a display shows over white paper, so empty space on a transparent
// layer is paper and never reads as ink. Painted foreground (params[2]) over
// background (params[3]); params[0].xy = texel, .z = spacing in texels, .w = steps
// each way; params[1].x = how many directions, .y = the cap on one layer's cover.
fragment float4 ollin_fx_hatching(PresentOut in [[stage_in]],
                                  texture2d<float> src [[texture(0)]],
                                  texture2d<float> tensor [[texture(1)]],
                                  sampler samp [[sampler(0)]],
                                  constant float4 *params [[buffer(0)]]) {
    float2 texel = params[0].xy;
    float spacing = params[0].z;
    int steps = int(params[0].w);
    int directions = clamp(int(params[1].x), 1, 3);
    float cap = params[1].y;
    float darkness = saturate(1.0 - ollin_luma(ollin_brushwork_read(src, samp, in.uv)));

    // The ranks come first, all of them, because the cut's width is a screen-space
    // derivative and a walk skipped where the paper is light would take the pixel
    // beside it out of the quad the derivative is read from.
    float rank[3] = { 0.0, 0.0, 0.0 };
    float width[3] = { 0.0, 0.0, 0.0 };
    for (int k = 0; k < directions; k += 1) {
        float r = ollin_hatch_rank(tensor, samp, in.uv, texel, spacing, steps, k, float(k) * 37.0);
        rank[k] = r;
        width[k] = max(0.5 * fwidth(r), 0.002);
    }

    float remaining = darkness;
    float ink = 0.0;
    for (int k = 0; k < directions; k += 1) {
        float share = (k == directions - 1) ? remaining : min(remaining, cap);
        float mark = 1.0 - smoothstep(share - width[k], share + width[k], rank[k]);
        ink += (1.0 - ink) * mark;
        remaining = saturate((remaining - share) / max(1.0 - share, 1e-4));
    }
    return ollin_mix_inks(params[3], params[2], saturate(ink));
}

// 3×3 median via a min/max sorting network (written from the technique), per-channel,
// so speckle drops while edges hold (params: texel.xy).
#define OLLIN_S2(a, b) { float3 _t = a; a = min(a, b); b = max(_t, b); }
#define OLLIN_MN3(a, b, c) OLLIN_S2(a, b); OLLIN_S2(a, c);
#define OLLIN_MX3(a, b, c) OLLIN_S2(b, c); OLLIN_S2(a, c);
#define OLLIN_MNMX3(a, b, c) OLLIN_MX3(a, b, c); OLLIN_S2(a, b);
#define OLLIN_MNMX4(a, b, c, d) OLLIN_S2(a, b); OLLIN_S2(c, d); OLLIN_S2(a, c); OLLIN_S2(b, d);
#define OLLIN_MNMX5(a, b, c, d, e) OLLIN_S2(a, b); OLLIN_S2(c, d); OLLIN_MN3(a, c, e); OLLIN_MX3(b, d, e);
#define OLLIN_MNMX6(a, b, c, d, e, f) OLLIN_S2(a, d); OLLIN_S2(b, e); OLLIN_S2(c, f); OLLIN_MN3(a, b, c); OLLIN_MX3(d, e, f);
fragment float4 ollin_fx_median(PresentOut in [[stage_in]],
                                texture2d<float> src [[texture(0)]],
                                sampler samp [[sampler(0)]],
                                constant float4 *params [[buffer(0)]]) {
    float2 t = params[0].xy;
    float a0 = src.sample(samp, in.uv).a;
    float3 v[9];
    int idx = 0;
    for (int j = -1; j <= 1; j++)
        for (int i = -1; i <= 1; i++)
            v[idx++] = ollin_unpremul(src.sample(samp, in.uv + float2(float(i), float(j)) * t));
    OLLIN_MNMX6(v[0], v[1], v[2], v[3], v[4], v[5]);
    OLLIN_MNMX5(v[1], v[2], v[3], v[4], v[6]);
    OLLIN_MNMX4(v[2], v[3], v[4], v[7]);
    OLLIN_MNMX3(v[3], v[4], v[8]);
    return ollin_premul(v[4], a0);
}
#undef OLLIN_S2
#undef OLLIN_MN3
#undef OLLIN_MX3
#undef OLLIN_MNMX3
#undef OLLIN_MNMX4
#undef OLLIN_MNMX5
#undef OLLIN_MNMX6

// contour: darken iso-luminance lines (params: levels, intensity) — the topographic look.
fragment float4 ollin_fx_contour(PresentOut in [[stage_in]],
                                 texture2d<float> src [[texture(0)]],
                                 sampler samp [[sampler(0)]],
                                 constant float4 *params [[buffer(0)]]) {
    float4 s = src.sample(samp, in.uv);
    float3 c = ollin_unpremul(s);
    float levels = params[0].x, intensity = params[0].y;
    float f = ollin_luma(c) * levels;
    float ff = fract(f);
    float dist = min(ff, 1.0 - ff);                    // 0 on a contour line
    // A line is where the brightness crosses a level, a pixel wide. A field with
    // no slope crosses nothing, so it has no line, whatever level it sits on:
    // flat white sits on the top one and stays white.
    float aa = fwidth(f);
    float line = aa > 0.0 ? 1.0 - smoothstep(0.0, aa, dist) : 0.0;
    return ollin_premul(mix(c, c * (1.0 - intensity), line), s.a);
}

// One channel's halftone dot (1 = ink) at a screen angle, dot area ∝ value.
static inline float ollin_screen_dot(float2 uv, float angle, float scale, float aspect, float value) {
    float2 p = float2(uv.x * aspect, uv.y) * scale;
    float2 g = ollin_rot2(p, angle);
    float2 cell = fract(g) - 0.5;
    float d = length(cell) * 2.0;
    float radius = sqrt(clamp(value, 0.0, 1.0));
    float aa = fwidth(d) + 1e-4;
    return smoothstep(radius + aa, radius - aa, d);
}

// cmyk halftone: separate into CMYK, screen each as rotated dots at the classic print
// angles, composite subtractively over white (params: scale, aspect).
fragment float4 ollin_fx_cmyk_halftone(PresentOut in [[stage_in]],
                                       texture2d<float> src [[texture(0)]],
                                       sampler samp [[sampler(0)]],
                                       constant float4 *params [[buffer(0)]]) {
    float scale = params[0].x, aspect = params[0].y;
    float3 rgb = ollin_unpremul(src.sample(samp, in.uv));
    float k = 1.0 - max(rgb.r, max(rgb.g, rgb.b));
    float3 cmy = (1.0 - rgb - k) / max(1.0 - k, 1e-4);
    float dc = ollin_screen_dot(in.uv, 0.2618, scale, aspect, cmy.x);   // C 15°
    float dm = ollin_screen_dot(in.uv, 1.3090, scale, aspect, cmy.y);   // M 75°
    float dy = ollin_screen_dot(in.uv, 0.0,    scale, aspect, cmy.z);   // Y 0°
    float dk = ollin_screen_dot(in.uv, 0.7854, scale, aspect, k);       // K 45°
    float3 col = float3(1.0);
    col *= mix(float3(1.0), float3(0.0, 1.0, 1.0), dc);
    col *= mix(float3(1.0), float3(1.0, 0.0, 1.0), dm);
    col *= mix(float3(1.0), float3(1.0, 1.0, 0.0), dy);
    col *= mix(float3(1.0), float3(0.0, 0.0, 0.0), dk);
    return float4(col, 1.0);
}

// normal map: encode the luma gradient as an RGB surface normal (params: texel.xy, strength).
// Written as a color a sketch could have written, flat being (0.5, 0.5, 1), which is
// what `displace` and the vector field of the line integral convolution read.
fragment float4 ollin_fx_normal_map(PresentOut in [[stage_in]],
                                    texture2d<float> src [[texture(0)]],
                                    sampler samp [[sampler(0)]],
                                    constant float4 *params [[buffer(0)]]) {
    float2 t = params[0].xy;
    float strength = params[0].z;
    float l00 = ollin_luma(ollin_unpremul(src.sample(samp, in.uv + t * float2(-1, -1))));
    float l10 = ollin_luma(ollin_unpremul(src.sample(samp, in.uv + t * float2( 0, -1))));
    float l20 = ollin_luma(ollin_unpremul(src.sample(samp, in.uv + t * float2( 1, -1))));
    float l01 = ollin_luma(ollin_unpremul(src.sample(samp, in.uv + t * float2(-1,  0))));
    float l21 = ollin_luma(ollin_unpremul(src.sample(samp, in.uv + t * float2( 1,  0))));
    float l02 = ollin_luma(ollin_unpremul(src.sample(samp, in.uv + t * float2(-1,  1))));
    float l12 = ollin_luma(ollin_unpremul(src.sample(samp, in.uv + t * float2( 0,  1))));
    float l22 = ollin_luma(ollin_unpremul(src.sample(samp, in.uv + t * float2( 1,  1))));
    float gx = (l20 + 2.0 * l21 + l22) - (l00 + 2.0 * l01 + l02);
    float gy = (l02 + 2.0 * l12 + l22) - (l00 + 2.0 * l10 + l20);
    float3 nrm = normalize(float3(-gx * strength, -gy * strength, 1.0));
    return float4(ollin_as_stored(nrm * 0.5 + 0.5), 1.0);
}

// relight: read the layer as a height map (luma, Sobel gradient -> screen-space
// normal) and light it with a curated material finish, so a flat field reads as
// embossed physical matter (params[0]: texel.xy, height, finish; params[1]: angle,
// elevation, intensity, hasColor; params[2]: material color). Blinn-Phong over the
// height normal with the viewer straight above the layer; each finish is a tuned
// diffuse/specular/rim recipe (0 matte, 1 metal, 2 glass, 3 sand, 4 liquid). Sand
// roughens the normal with per-pixel grain before lighting (the glints fall out of
// the specular naturally); glass and liquid refract the sample by the surface slope.
fragment float4 ollin_fx_relight(PresentOut in [[stage_in]],
                                 texture2d<float> src [[texture(0)]],
                                 sampler samp [[sampler(0)]],
                                 constant float4 *params [[buffer(0)]]) {
    float2 t = params[0].xy;
    float height = params[0].z;
    int finish = int(params[0].w);
    float angle = params[1].x, elevation = params[1].y, intensity = params[1].z;
    bool hasColor = params[1].w > 0.5;

    // The slope is measured over a span, not over one texel, and the taps sit on the
    // half-texel grid so each bilinear fetch averages a 2x2 block for free. Both
    // matter: slope weights a wavelength by 1/L, so content a few texels across
    // produces as steep a normal as the relief the layer is actually made of, and a
    // one-texel difference passes that content at ~0.4-0.8 of full strength. Together
    // the span and the box roll it off (a 3-texel ripple reads ~0, a 4-texel one ~0.2)
    // while relief 20 texels and wider keeps 95%+ of its strength, so a smooth input
    // shades as it did before. The span grows with resolution past the default canvas
    // so relief stays a fixed fraction of the image instead of tracking texel size.
    float texels = 1.0 / max(t.x, 1e-6);
    float span = max(1.0, texels / 720.0);   // never below a texel: no data down there
    float2 d = t * span;
    float2 halfTexel = t * 0.5;
    float l00 = ollin_luma(ollin_unpremul(src.sample(samp, in.uv + halfTexel + d * float2(-1, -1))));
    float l10 = ollin_luma(ollin_unpremul(src.sample(samp, in.uv + halfTexel + d * float2( 0, -1))));
    float l20 = ollin_luma(ollin_unpremul(src.sample(samp, in.uv + halfTexel + d * float2( 1, -1))));
    float l01 = ollin_luma(ollin_unpremul(src.sample(samp, in.uv + halfTexel + d * float2(-1,  0))));
    float l21 = ollin_luma(ollin_unpremul(src.sample(samp, in.uv + halfTexel + d * float2( 1,  0))));
    float l02 = ollin_luma(ollin_unpremul(src.sample(samp, in.uv + halfTexel + d * float2(-1,  1))));
    float l12 = ollin_luma(ollin_unpremul(src.sample(samp, in.uv + halfTexel + d * float2( 0,  1))));
    float l22 = ollin_luma(ollin_unpremul(src.sample(samp, in.uv + halfTexel + d * float2( 1,  1))));
    float gx = (l20 + 2.0 * l21 + l22) - (l00 + 2.0 * l01 + l02);
    float gy = (l02 + 2.0 * l12 + l22) - (l00 + 2.0 * l10 + l20);
    // Normalize the gradient to uv space (per-texel differences shrink with
    // resolution, which would flatten a smooth field's relief at high res) and by the
    // span, so widening the stencil leaves smooth relief exactly where it was, then
    // tune so the default height reads as gentle hills on a soft noise cloud.
    float2 slope = float2(gx, gy) * (0.03 / (max(t.x, 1e-6) * span)) * height;
    float3 n = normalize(float3(-slope, 1.0));

    if (finish == 3) {                                        // sand: grain the surface
        float2 g = (hash22(in.position.xy) - 0.5) * 0.8;
        n = normalize(n + float3(g, 0.0));
    }

    // Light from `angle` (canvas convention, y down) raked at `elevation`; the
    // viewer looks straight down the layer's z.
    float ce = cos(elevation);
    float3 L = normalize(float3(cos(angle) * ce, sin(angle) * ce, sin(elevation)));
    float3 V = float3(0.0, 0.0, 1.0);
    float3 H = normalize(L + V);
    float diff = max(dot(n, L), 0.0);
    float sh = max(dot(n, H), 0.0);
    float rim = pow(clamp(1.0 - n.z, 0.0, 1.0), 2.0);         // slope-facing fresnel

    float4 s = src.sample(samp, in.uv);
    float3 own = ollin_unpremul(s);
    float3 base = hasColor ? params[2].rgb : own;

    float3 lit;
    if (finish == 1) {                                        // metal: tinted reflection
        lit = base * (0.10 + 0.30 * diff)
            + base * pow(sh, 22.0) * 1.1
            + float3(1.0) * pow(sh, 90.0) * 0.55;
    } else if (finish == 2) {                                 // glass: glint + bright rim
        float3 refr = hasColor ? base
                               : ollin_unpremul(src.sample(samp, in.uv - n.xy * 0.012));
        lit = refr * (0.45 + 0.40 * diff)
            + float3(1.0) * (rim * 0.45 + pow(sh, 130.0) * 0.9);
    } else if (finish == 3) {                                 // sand: rough, tiny glints
        lit = base * (0.28 + 0.72 * diff)
            + float3(1.0) * pow(sh, 42.0) * 0.5;
    } else if (finish == 4) {                                 // liquid: wet sheen + refraction
        float3 refr = hasColor ? base
                               : ollin_unpremul(src.sample(samp, in.uv - n.xy * 0.02));
        // The exponent stays tight. A pinpoint lobe only speckles when the normal
        // itself rattles, which is the slope's job to prevent; broadening it here
        // instead would lift the highlight on flat, unrippled areas and wash out
        // whatever sits under them.
        lit = refr * (0.35 + 0.65 * diff)
            + float3(1.0) * (pow(sh, 140.0) * 1.2 + rim * 0.12);
    } else {                                                  // matte clay
        lit = base * (0.22 + 0.78 * diff)
            + float3(1.0) * pow(sh, 8.0) * 0.06;
    }
    // `intensity` scales how far the lighting departs from the flat base color
    // (0 flat, 1 the full recipe, above 1 pushes the departure further).
    lit = base + (lit - base) * intensity;
    return ollin_premul(max(lit, 0.0), s.a);
}

// iridescence: a thin-film rainbow sheen washed over the content (params[0]: amount,
// scale, bands, shift; params[1].x: aspect). The color is wavelength-dependent
// interference (per-channel reflectance 0.5 - 0.5*cos(2π·t·λg/λ) at one
// representative wavelength per primary), so blue cycles faster than red and the
// bands run through the soap-film color order rather than a plain hue wheel. The
// film "thickness" t is an fbm field plus the content's own luminance, so the sheen
// swirls across flat fills and follows the shading of graded ones; `shift` slides
// the whole spectrum (animate it for a living sheen).
fragment float4 ollin_fx_iridescence(PresentOut in [[stage_in]],
                                     texture2d<float> src [[texture(0)]],
                                     sampler samp [[sampler(0)]],
                                     constant float4 *params [[buffer(0)]]) {
    float amount = params[0].x, scale = params[0].y, bands = params[0].z, shift = params[0].w;
    float aspect = params[1].x;
    float4 s = src.sample(samp, in.uv);
    float3 c = ollin_unpremul(s);
    float l = ollin_luma(c);
    // The thickness field, in interference cycles: a domain-warped fbm (fbm fed
    // its own noise), so the bands stretch and flow like a draining film instead
    // of sitting as round blobs; deepened where the content is bright. fbm
    // clusters around its middle, so the field is contrast-stretched to sweep
    // the full band range.
    float2 p = float2(in.uv.x * aspect, in.uv.y) * scale;
    float2 drift = float2(shift * 0.31, -shift * 0.17);
    float warp = ollin_fbm(p * 1.7 + drift * 1.3 + 3.7);
    float field = ollin_fbm(p + 1.4 * float2(warp, warp * 0.6) + drift);
    field = clamp((field - 0.5) * 1.8 + 0.5, 0.0, 1.0);
    float t = (0.15 + field * 0.85 + l * 0.35) * bands + shift;
    float3 rate = 532.0 / float3(650.0, 532.0, 450.0);  // λ green / λ (r, g, b)
    float3 film = 0.5 - 0.5 * cos(6.2831853 * t * rate);
    // Push the interference colors apart a little: the blend toward the sheen
    // (and the AA average underneath) reads pastel without it.
    film = clamp(mix(float3(ollin_luma(film)), film, 1.3), 0.0, 1.0);
    // The sheen carries the content's brightness (with a faint floor, so shadowed
    // regions still shimmer instead of going flat black).
    float3 sheen = film * (0.15 + 0.85 * l);
    return ollin_premul(mix(c, sheen, clamp(amount, 0.0, 1.0)), s.a);
}

// A soft round glint at offset `f` from a fleck, radius `r` in cell units. Fades
// fully out well inside the cell, so the dust layer needs no neighbor scan.
static inline float ollin_glint(float2 f, float r) {
    return smoothstep(r, r * 0.25, length(f));
}

// glitter: twinkling sparkle flecks over the content (params[0]: cells, amount,
// phase, aspect; params[1]: saturation, size). Two hash-cell layers: a dense dust
// of small round glints (one candidate fleck per cell, jittered, most cells dark),
// and sparse 4-point cross flares on a coarser grid, scanned over the 3×3 neighbor
// cells so a flare can straddle its cell border. Every fleck twinkles on its own
// random phase and rate (animate `phase` for the sparkle), flecks tint from white
// toward per-fleck colors by `saturation`, and the flashes run past 1.0 in linear
// light so a following .bloom makes them glow. The output re-premultiplies by the
// content's alpha, so sparkles land only where something is drawn.
fragment float4 ollin_fx_glitter(PresentOut in [[stage_in]],
                                 texture2d<float> src [[texture(0)]],
                                 sampler samp [[sampler(0)]],
                                 constant float4 *params [[buffer(0)]]) {
    float cells = max(params[0].x, 4.0), amount = params[0].y;
    float phase = params[0].z, aspect = params[0].w;
    float saturation = clamp(params[1].x, 0.0, 1.0);
    float size = clamp(params[1].y, 0.25, 3.0);
    float2 uvA = float2(in.uv.x * aspect, in.uv.y);
    float2 q = uvA * cells;
    // When a cell falls under ~2 pixels the flecks alias into crawling shimmer:
    // fade the whole effect out by the on-screen cell size instead. (Derivatives
    // are taken before any branching.)
    float cellPx = 1.0 / max(fwidth(q.x), 1e-5);
    float fade = smoothstep(1.5, 4.0, cellPx);

    float3 sparkle = float3(0.0);

    // Dust: one candidate fleck per cell, kept inside it (no neighbor scan).
    {
        float2 id = floor(q), f = fract(q) - 0.5;
        float2 rnd = hash22(id);
        float keep = step(0.62, hash12(id + 19.7));           // ~1/3 of cells hold a fleck
        float rate = 0.7 + 0.6 * hash12(id + 7.3);            // per-fleck twinkle speed
        float tw = 0.5 + 0.5 * sin(phase * rate + rnd.x * 6.2831853);
        tw = pow(tw, 6.0);                                    // mostly dim, brief glints
        float r = (0.10 + 0.14 * hash12(id + 29.3)) * size;   // fleck sizes vary
        float g = ollin_glint(f - (rnd - 0.5) * 0.5, r) * keep * tw;
        float3 tint = mix(float3(1.0),
                          0.5 + 0.5 * cos(6.2831853 * (rnd.y + float3(0.0, 0.3333, 0.6667))),
                          saturation);
        sparkle += g * tint;
    }

    // Flares: sparse bright flashes with hyperbola cross arms on a coarser grid.
    {
        float2 q2 = q * 0.25;
        float2 id2 = floor(q2), f2 = fract(q2) - 0.5;
        for (int dy = -1; dy <= 1; dy++) {
            for (int dx = -1; dx <= 1; dx++) {
                float2 cell = id2 + float2(dx, dy);
                float2 rnd = hash22(cell);
                float keep = step(0.75, hash12(cell + 3.1));  // ~1/4 of cells flash
                float2 off = float2(dx, dy) + (rnd - 0.5) * 0.6 - f2;
                float rate = 0.5 + 0.5 * hash12(cell + 11.9);
                float tw = 0.5 + 0.5 * sin(phase * rate + rnd.x * 6.2831853);
                tw = pow(tw, 12.0);                           // rare, sharp flashes
                float core = ollin_glint(off, 0.12 * size);
                float arms = max(0.0, 1.0 - abs(off.x * off.y) * 700.0 / (size * size));
                arms *= smoothstep(0.65, 0.1, length(off));
                float3 tint = mix(float3(1.0),
                                  0.5 + 0.5 * cos(6.2831853 * (rnd.y + float3(0.0, 0.3333, 0.6667))),
                                  saturation);
                sparkle += (core + arms * 0.7) * tw * 1.8 * keep * tint;
            }
        }
    }

    float4 s = src.sample(samp, in.uv);
    float3 c = ollin_unpremul(s);
    return ollin_premul(c + sparkle * amount * fade, s.a);
}

// MARK: - Spectral filters
//
// Thin film and diffraction work per wavelength rather than per channel. The
// CPU appends a spectral tap block after the op's own params, cooked from the
// tables behind Spectrum:
//
//   params[o]                   (taps, 0, 0, 0)
//   params[o + 1 + i]           the reflectance basis at tap i, wavelength (nm) in .w
//   params[o + 1 + taps + i]    the daylight-weighted observer (XYZ) at tap i
//   params[o + 1 + 2*taps + r]  row r of the taps' own XYZ-to-linear-RGB inverse
//
// The inverse comes from the same taps the pass integrates over, so a spectrum
// built from a color converts back to exactly that color at any tap count:
// zero-amount passes and equal inputs stay identities.

// The XYZ-to-linear-RGB matrix from its three packed rows.
static inline float3x3 ollin_spectral_matrix(constant float4 *rows) {
    return float3x3(float3(rows[0].x, rows[1].x, rows[2].x),
                    float3(rows[0].y, rows[1].y, rows[2].y),
                    float3(rows[0].z, rows[1].z, rows[2].z));
}

// thin film: the content washed with a measured interference film (params[0]:
// amount, thickness nm, variation nm, ior; params[1]: scale, shift, aspect;
// spectral block at offset 2). The film depth is the same domain-warped fbm
// field the stylized iridescence uses, but in nanometers, and the color is the
// real two-beam interference reflectance of a symmetric film integrated over
// the wavelength taps, so thin runs clear, the strong colors arrive in the
// film color order, and a thick film crowds its bands into the washed-out
// pastel a real bubble shows just before it pops.
fragment float4 ollin_fx_thin_film(PresentOut in [[stage_in]],
                                   texture2d<float> src [[texture(0)]],
                                   sampler samp [[sampler(0)]],
                                   constant float4 *params [[buffer(0)]]) {
    float amount = params[0].x, thickness = params[0].y;
    float variation = params[0].z, ior = params[0].w;
    float scale = params[1].x, shift = params[1].y, aspect = params[1].z;
    int taps = int(params[2].x + 0.5);
    constant float4 *basis = params + 3;
    constant float4 *weight = basis + taps;
    float3x3 rgbFromXYZ = ollin_spectral_matrix(weight + taps);

    float4 s = src.sample(samp, in.uv);
    if (amount <= 0.0) return s;   // zero is an exact identity, not a round trip
    float3 c = ollin_unpremul(s);
    float l = ollin_luma(c);

    // The depth field, in nanometers: domain-warped fbm (contrast-stretched, as
    // the iridescence field is) swinging the mean thickness by the variation,
    // deepened a little where the content is bright.
    float2 p = float2(in.uv.x * aspect, in.uv.y) * scale;
    float2 drift = float2(shift * 0.31, -shift * 0.17);
    float warp = ollin_fbm(p * 1.7 + drift * 1.3 + 3.7);
    float field = ollin_fbm(p + 1.4 * float2(warp, warp * 0.6) + drift);
    field = clamp((field - 0.5) * 1.8 + 0.5, 0.0, 1.0);
    float depth = max(0.0, thickness + (field - 0.5) * 2.0 * variation
                             + l * 0.35 * variation);

    // Two-beam interference of a symmetric lossless film at normal incidence:
    // per tap, the phase 4 pi n d / lambda and the exact reflectance for one
    // boundary amplitude r = (n - 1) / (n + 1).
    float r = (ior - 1.0) / (ior + 1.0);
    float r2 = r * r;
    float3 xyz = float3(0.0);
    for (int i = 0; i < taps; ++i) {
        float lambda = basis[i].w;
        float cosd = cos(12.566370614 * ior * depth / lambda);
        float filmR = 2.0 * r2 * (1.0 - cosd)
                    / (1.0 + r2 * r2 - 2.0 * r2 * cosd);
        xyz += weight[i].xyz * filmR;
    }
    // Normalize by the peak a single boundary pair can reach, so full
    // constructive interference reads as full brightness and the thickness
    // keeps its own contrast (a thick film's crowded bands average pale).
    float peak = 4.0 * r2 / ((1.0 + r2) * (1.0 + r2));
    float3 film = max(rgbFromXYZ * xyz, 0.0) / max(peak, 1e-6);
    float3 sheen = film * (0.15 + 0.85 * l);
    return ollin_premul(mix(c, sheen, clamp(amount, 0.0, 1.0)), s.a);
}

// diffraction: rainbow-split grating orders along an axis (params[0]: amount,
// angle, orders, falloff; params[1]: aspect; spectral block at offset 2). Each
// order repeats the image offset along the axis in proportion to wavelength
// (the grating equation, small angles), tinted by that tap's own display
// color; the zero order keeps the image itself. Accumulation runs on the
// premultiplied samples, light spreading as light, so a bright mark streaks
// past its own silhouette, and the per-channel weight normalization makes a
// zero amount (every sample landing on the same texel) an exact identity. The
// tap colors sum to white by construction, so a flat field keeps its color.
fragment float4 ollin_fx_diffraction(PresentOut in [[stage_in]],
                                     texture2d<float> src [[texture(0)]],
                                     sampler samp [[sampler(0)]],
                                     constant float4 *params [[buffer(0)]]) {
    float amount = params[0].x, angle = params[0].y, falloff = params[0].w;
    int orders = int(params[0].z + 0.5);
    float aspect = params[1].x;
    int taps = int(params[2].x + 0.5);
    constant float4 *basis = params + 3;
    constant float4 *weight = basis + taps;
    float3x3 rgbFromXYZ = ollin_spectral_matrix(weight + taps);

    float2 axis = float2(cos(angle), sin(angle)) / float2(aspect, 1.0);
    float4 s0 = src.sample(samp, in.uv);
    if (amount <= 0.0) return s0;   // zero is an exact identity, not a round trip
    float3 acc = s0.rgb;
    float accA = s0.a;
    float3 wsum = float3(1.0);
    float wsumA = 1.0;
    for (int i = 0; i < taps; ++i) {
        float lambda = basis[i].w;
        float3 tapColor = max(rgbFromXYZ * weight[i].xyz, 0.0);
        float2 reach = axis * amount * (lambda / 550.0);
        float fall = 1.0;
        for (int m = 1; m <= orders; ++m) {
            fall *= falloff;
            float3 w = tapColor * fall;
            float4 sPlus = src.sample(samp, in.uv + reach * float(m));
            float4 sMinus = src.sample(samp, in.uv - reach * float(m));
            acc += (sPlus.rgb + sMinus.rgb) * w;
            wsum += 2.0 * w;
            float lw = ollin_luma(w);
            accA += (sPlus.a + sMinus.a) * lw;
            wsumA += 2.0 * lw;
        }
    }
    return float4(acc / wsum, accA / max(wsumA, 1e-6));
}

// MARK: - Retro / optical filters

// scanlines: darken alternating rows (params: count, intensity).
fragment float4 ollin_fx_scanlines(PresentOut in [[stage_in]],
                                   texture2d<float> src [[texture(0)]],
                                   sampler samp [[sampler(0)]],
                                   constant float4 *params [[buffer(0)]]) {
    float count = params[0].x, intensity = params[0].y;
    float4 s = src.sample(samp, in.uv);
    float3 c = ollin_unpremul(s);
    float line = 0.5 + 0.5 * sin(in.uv.y * count * 6.28318530718);
    return ollin_premul(c * (1.0 - intensity * (1.0 - line)), s.a);
}

// glitch: shove random bands of rows sideways and split their channels (params: amount, seed).
// The three channels are read from three places, so the pixel is covered wherever
// any of them is: its alpha is the largest of the three, and no channel is then
// brighter than its own coverage.
fragment float4 ollin_fx_glitch(PresentOut in [[stage_in]],
                                texture2d<float> src [[texture(0)]],
                                sampler samp [[sampler(0)]],
                                constant float4 *params [[buffer(0)]]) {
    float amount = params[0].x, seed = params[0].y;
    float band = floor(in.uv.y * 24.0);
    // Two draws a band, keyed by the band and the whole part of the seed.
    float2 roll = random2(uint3(uint(band), uint(int(floor(seed))), 0x474C4954u));
    float active = step(0.7, roll.x);
    float shift = (roll.y - 0.5) * amount * active;
    float2 uv = float2(fract(in.uv.x + shift), in.uv.y);
    float split = amount * 0.05 * active;
    float4 r = src.sample(samp, float2(fract(uv.x + split), uv.y));
    float4 g = src.sample(samp, uv);
    float4 b = src.sample(samp, float2(fract(uv.x - split), uv.y));
    return float4(r.r, g.g, b.b, max(g.a, max(r.a, b.a)));
}

// crt: barrel-warp, scanline, corner vignette, and a touch of aberration in one pass
// (params: curvature, scanline, aberration).
fragment float4 ollin_fx_crt(PresentOut in [[stage_in]],
                             texture2d<float> src [[texture(0)]],
                             sampler samp [[sampler(0)]],
                             constant float4 *params [[buffer(0)]]) {
    float curv = params[0].x, scan = params[0].y, ab = params[0].z;
    float2 uv = in.uv * 2.0 - 1.0;
    uv += uv * (uv.yx * uv.yx) * curv;                 // barrel bow
    uv = uv * 0.5 + 0.5;
    if (uv.x < 0.0 || uv.x > 1.0 || uv.y < 0.0 || uv.y > 1.0) return float4(0.0, 0.0, 0.0, 1.0);
    float2 dir = uv - 0.5;
    float3 c = float3(src.sample(samp, uv + dir * ab).r,
                      src.sample(samp, uv).g,
                      src.sample(samp, uv - dir * ab).b);
    float line = 0.5 + 0.5 * sin(uv.y * 3.14159265 * 480.0);
    c *= 1.0 - scan * (1.0 - line);
    c *= clamp(1.0 - dot(dir, dir) * 1.2, 0.0, 1.0);   // vignette
    return float4(c, 1.0);
}

// MARK: - Distortion filters (uv warps: re-sample the source at a remapped coordinate)
//
// These don't touch a texel's value, they re-sample at a transformed uv, so the
// premultiplied-linear color passes through untouched (like displace/chromatic above).
// Center-relative coords are aspect-corrected so the warp stays round on a non-square layer.

// kaleidoscope: fold into `segments` mirrored wedges, rotated by `angle`; outside coords
// mirror-repeat back in (params: segments, angle, aspect).
fragment float4 ollin_fx_kaleidoscope(PresentOut in [[stage_in]],
                                      texture2d<float> src [[texture(0)]],
                                      sampler samp [[sampler(0)]],
                                      constant float4 *params [[buffer(0)]]) {
    float segments = max(1.0, params[0].x);
    float angle = params[0].y, aspect = params[0].z;
    float2 p = (in.uv - 0.5) * float2(aspect, 1.0);
    float r = length(p);
    float a = ollin_angle(p) - angle;
    float seg = 6.28318530718 / segments;
    a = a - seg * floor(a / seg);                      // into [0, seg)
    a = abs(a - seg * 0.5);                             // mirror within the wedge
    float2 uv = float2(cos(a), sin(a)) * r / float2(aspect, 1.0) + 0.5;
    return src.sample(samp, ollin_mirror_repeat(uv));  // past the edge, the picture's reflection
}

// swirl (twirl): rotate around `center`, strongest at the middle, fading to `radius`
// (params[0]: angle, radius, aspect; params[1].xy: center in layer fractions).
fragment float4 ollin_fx_swirl(PresentOut in [[stage_in]],
                               texture2d<float> src [[texture(0)]],
                               sampler samp [[sampler(0)]],
                               constant float4 *params [[buffer(0)]]) {
    float angle = params[0].x, radius = max(1e-3, params[0].y), aspect = params[0].z;
    float2 ctr = params[1].xy;
    float2 p = (in.uv - ctr) * float2(aspect, 1.0);
    float t = clamp(1.0 - length(p) / radius, 0.0, 1.0);
    float2 q = ollin_rot2(p, angle * t * t) / float2(aspect, 1.0) + ctr;
    return src.sample(samp, clamp(q, 0.0, 1.0));
}

// bulge / pinch: radial magnification within `radius`, easing to identity at the rim
// (params[0]: amount, radius, aspect; params[1].xy: center in layer fractions).
// amount>0 bulges, <0 pinches.
fragment float4 ollin_fx_bulge(PresentOut in [[stage_in]],
                               texture2d<float> src [[texture(0)]],
                               sampler samp [[sampler(0)]],
                               constant float4 *params [[buffer(0)]]) {
    float amount = params[0].x, radius = max(1e-3, params[0].y), aspect = params[0].z;
    float2 ctr = params[1].xy;
    float2 d = (in.uv - ctr) * float2(aspect, 1.0);
    float r = length(d);
    float rn = r / radius;
    if (rn < 1.0 && r > 1e-5) {
        float rp = pow(rn, 1.0 + amount);
        d *= (rp * radius) / r;
    }
    return src.sample(samp, clamp(d / float2(aspect, 1.0) + ctr, 0.0, 1.0));
}

// wave: sinusoidal row/column displacement (params: amplitude in the axis it
// moves along, frequency, phase, vertical). The amplitude arrives already
// turned into that axis's own coordinates, so a row moves as far as a column.
fragment float4 ollin_fx_wave(PresentOut in [[stage_in]],
                              texture2d<float> src [[texture(0)]],
                              sampler samp [[sampler(0)]],
                              constant float4 *params [[buffer(0)]]) {
    float amp = params[0].x, freq = params[0].y, phase = params[0].z;
    bool vertical = params[0].w > 0.5;
    float2 uv = in.uv;
    if (vertical) uv.y += sin(uv.x * freq * 6.28318530718 + phase) * amp;
    else          uv.x += sin(uv.y * freq * 6.28318530718 + phase) * amp;
    return src.sample(samp, clamp(uv, 0.0, 1.0));
}

// mirage: the shimmer over a hot road. Above the horizon every row is shifted
// sideways by a wavering amount that grows toward the horizon (the square of
// the row's nearness to it): two slow waves down the rows plus a stepped jump
// at every fault, a band of rows sharing one hashed offset, `faults` scaling
// the steps. Below the horizon the picture is inverted (the row mirrored about
// the line) and shifted by a wave that grows with the distance down, fading
// back to the ground over the band under the line. `ollin_mirage_shift` is the row
// shift above the horizon, in pixels, and `Filter.mirageShift` on the CPU is
// the same numbers. params[0]: horizon (a fraction of the height), faults,
// amount (pixels), phase; params[1]: the layer's width and height. An amount
// of zero returns the layer untouched.
static inline float ollin_mirage_shift(float y, float h, float faults, float amount, float phase) {
    float near = y / h;
    float strength = near * near;
    float wander = 0.6 * sin(y * 31.0 + phase * 2.1) + 0.4 * sin(y * 73.0 - phase * 3.3);
    float band = floor(y * 9.0 + phase * 0.5);
    float fault = (hash11(band + 0.5) * 2.0 - 1.0) * faults;
    return amount * strength * (wander + fault);
}

fragment float4 ollin_fx_mirage(PresentOut in [[stage_in]],
                                texture2d<float> src [[texture(0)]],
                                sampler samp [[sampler(0)]],
                                constant float4 *params [[buffer(0)]]) {
    float h = params[0].x, faults = params[0].y, amount = params[0].z, phase = params[0].w;
    float2 size = float2(max(params[1].x, 1.0), max(params[1].y, 1.0));
    if (amount <= 0.0) return src.sample(samp, in.uv);   // zero is an exact identity
    float y = in.uv.y;
    if (y < h) {
        float shift = ollin_mirage_shift(y, h, faults, amount, phase) / size.x;
        return src.sample(samp, clamp(float2(in.uv.x + shift, y), 0.0, 1.0), level(0.0));
    }
    float t = (y - h) / max(1.0 - h, 1e-4);             // 0 at the line, 1 at the bottom
    float wave = amount * (0.5 + 2.5 * t) * sin(t * 55.0 + phase * 4.0) / size.x;
    float ym = max(2.0 * h - y, 0.0);                   // the row mirrored about the line
    float4 mirrored = src.sample(samp, clamp(float2(in.uv.x + wave, ym), 0.0, 1.0), level(0.0));
    float4 ground = src.sample(samp, clamp(float2(in.uv.x + wave * 0.3, y), 0.0, 1.0), level(0.0));
    float w = 1.0 - smoothstep(0.18, 0.7, t);   // the mirrored band, then the ground returns
    return mix(ground, mirrored, w);
}

// schlieren: the knife-edge shading of a density field. The layer's luminance
// (premultiplied, so a transparent pixel is no density) is the density, its
// gradient by central differences is projected on the knife's direction, and
// that slope is mapped to brightness about a mid-gray: light where the density
// climbs along the knife, dark where it falls, with a razor flip at every
// spine. `amount` is the gain (1 maps a full change over ten pixels to full
// light). The alpha is the widest of the taps, so the shading shows just
// past a transparent layer's edge. params[0]: the texel size, the knife's
// angle, the amount.
fragment float4 ollin_fx_schlieren(PresentOut in [[stage_in]],
                                   texture2d<float> src [[texture(0)]],
                                   sampler samp [[sampler(0)]],
                                   constant float4 *params [[buffer(0)]]) {
    float2 t = params[0].xy;
    float angle = params[0].z, amount = params[0].w;
    float4 s = src.sample(samp, in.uv);
    float4 xp = src.sample(samp, clamp(in.uv + float2(t.x, 0.0), 0.0, 1.0));
    float4 xm = src.sample(samp, clamp(in.uv - float2(t.x, 0.0), 0.0, 1.0));
    float4 yp = src.sample(samp, clamp(in.uv + float2(0.0, t.y), 0.0, 1.0));
    float4 ym = src.sample(samp, clamp(in.uv - float2(0.0, t.y), 0.0, 1.0));
    float2 g = 0.5 * float2(ollin_luma(xp.rgb) - ollin_luma(xm.rgb),
                            ollin_luma(yp.rgb) - ollin_luma(ym.rgb));
    float slope = dot(g, float2(cos(angle), sin(angle)));
    // The gray is mid-gray to the eye (sRGB 0.5), and the slope is mapped
    // symmetrically about it in that space before the result goes to linear.
    float v = 0.5 + 0.5 * clamp(slope * 10.0 * amount, -1.0, 1.0);
    float a = max(max(s.a, xp.a), max(max(xm.a, yp.a), ym.a));
    return ollin_premul(srgbToLinear(float3(v)), a);
}

// MARK: - Tape and lens looks

// vhs: a worn videotape. The picture is read through the tape's warped
// coordinates: every one of the tape's lines shifted by its own jitter, a slow
// wobble that comes and goes in bursts, a crease (a band of torn lines)
// rolling down the frame while a burst lasts, and the head-switch band at the
// bottom, where the last lines tear sideways. The color is split into luma
// and chroma (YIQ, over the encoded values a video signal carries): the luma
// is read at the warped point alone and the chroma averaged over a trail of
// taps behind it, so color bleeds past its edges while the detail stays put.
// A slow brightness beat rolls over the result. params[0]: smear (pixels,
// signed: positive trails color to the right), jitter (pixels), damage,
// amount; params[1]: phase (seconds), the layer's width and height. An amount
// of zero returns the layer untouched.
static inline float ollin_vhs_burst(float t) {
    return smoothstep(0.55, 0.75, ollin_vnoise(float2(t * 0.35, 7.3)));
}

static inline float3 ollin_rgb_to_yiq(float3 c) {
    return float3(dot(c, float3(0.299, 0.587, 0.114)),
                  dot(c, float3(0.596, -0.274, -0.322)),
                  dot(c, float3(0.211, -0.523, 0.312)));
}

static inline float3 ollin_yiq_to_rgb(float3 c) {
    return float3(c.x + 0.956 * c.y + 0.621 * c.z,
                  c.x - 0.272 * c.y - 0.647 * c.z,
                  c.x - 1.106 * c.y + 1.703 * c.z);
}

fragment float4 ollin_fx_vhs(PresentOut in [[stage_in]],
                             texture2d<float> src [[texture(0)]],
                             sampler samp [[sampler(0)]],
                             constant float4 *params [[buffer(0)]]) {
    float smear = params[0].x, jitter = params[0].y, damage = params[0].z, amount = params[0].w;
    float t = params[1].x;
    float2 size = float2(max(params[1].y, 1.0), max(params[1].z, 1.0));
    if (amount <= 0.0) return src.sample(samp, in.uv);   // zero is an exact identity
    float2 px = in.uv * size;
    float y = in.uv.y;
    float frame = floor(t * 29.97);
    float line = floor(px.y / max(1.0, size.y / 480.0));   // the tape's own lines
    float burst = ollin_vhs_burst(t) * damage;
    // Three draws a line, re-rolled every frame of the tape.
    float3 roll = random3(uint3(uint(line), uint(int(frame)), 0x54415045u));
    // Each line's own sideways step.
    float dx = (roll.x - 0.5) * 2.0 * jitter;
    // The wobble, a slow wave down the frame that swells with the burst.
    dx += burst * (3.0 * sin(y * 11.0 + t * 2.3) + 1.2 * sin(y * 37.0 - t * 5.1));
    // The crease, a band of torn lines rolling down while the burst lasts.
    float crease = burst * (1.0 - smoothstep(0.0, 0.025, abs(y - fract(t * 0.11 + 0.3))));
    dx += crease * (roll.y - 0.5) * 40.0;
    // Head switching: the bottom lines tear sideways, more toward the bottom.
    float head = smoothstep(0.965, 1.0, y) * min(damage, 1.0);
    dx += head * (10.0 + 16.0 * roll.z);
    dx *= amount;
    float2 uv = clamp(float2(px.x + dx, px.y) / size, 0.0, 1.0);

    float4 center = src.sample(samp, uv, level(0.0));
    float3 yiq = ollin_rgb_to_yiq(linearToSrgb(saturate(ollin_unpremul(center))));
    // The chroma's trail: taps behind the warped point, weighted toward it and
    // by their own coverage, so a transparent tap lends no color.
    float2 chroma = float2(0.0);
    float weight = 0.0;
    float step = smear * amount / 10.0;
    for (int k = 0; k < 10; k++) {
        float2 tuv = clamp(float2(uv.x - float(k) * step / size.x, uv.y), 0.0, 1.0);
        float4 c = src.sample(samp, tuv, level(0.0));
        float w = exp(-0.3 * float(k)) * c.a;
        chroma += w * ollin_rgb_to_yiq(linearToSrgb(saturate(ollin_unpremul(c)))).yz;
        weight += w;
    }
    yiq.yz = weight > 1e-5 ? chroma / weight : yiq.yz;
    // A torn line is noisier and loses some of its color. The constant is the
    // tear's own, so a grain laid over the tape draws other numbers.
    float tear = max(crease, head) * amount;
    yiq.x += tear * (random(uint3(uint(px.x), uint(px.y), uint(int(frame)) ^ 0x52495053u)) - 0.5) * 0.35;
    yiq.yz *= 1.0 - 0.5 * tear;
    // The beat: a slow bar of brightness rolling up the frame.
    yiq.x *= 1.0 + 0.04 * amount * sin(6.28318530718 * (y * 1.5 - t * 0.6));
    float3 rgb = srgbToLinear(saturate(ollin_yiq_to_rgb(yiq)));
    return ollin_premul(rgb, center.a);
}

// jpeg: the block transform of baseline JPEG, in two passes. The forward pass
// writes, for every 8 by 8 block of the layer (anchored at its top-left, a
// partial block at an edge padded by repeating the edge, as an encoder pads),
// the block's discrete cosine transform: the texel at (u, v) inside the block
// holds coefficient (u, v) of the luma and the two chroma channels (JFIF
// YCbCr over the encoded values, level-shifted by a half), each divided by
// its step in the quantization table, rounded, and multiplied back, which is
// all the loss there is. With the chroma subsampled, as most encoders store
// it, the chroma is averaged over 2 by 2 pixels first, so one 8 by 8 chroma
// block covers a 16 by 16 macroblock, and its coefficients sit in the
// macroblock's top-left 8 by 8 texels. The coefficients land in a texture
// padded to whole blocks (whole macroblocks when subsampled). params[0]: the
// layer's width and height, the padded width and height; params[1...16]: the
// luma table, params[17...32]: the chroma table, sixty-four steps each in
// row-major order (v then u), in levels of the eight-bit range; params[33].x:
// 1 when the chroma is subsampled.
static inline float3 ollin_rgb_to_ycc(float3 c) {
    return float3(dot(c, float3(0.299, 0.587, 0.114)),
                  dot(c, float3(-0.168736, -0.331264, 0.5)),
                  dot(c, float3(0.5, -0.418688, -0.081312)));
}

static inline float3 ollin_ycc_to_rgb(float3 c) {
    return float3(c.x + 1.402 * c.z,
                  c.x - 0.344136 * c.y - 0.714136 * c.z,
                  c.x + 1.772 * c.y);
}

// The level-shifted YCbCr of the layer's pixel at `at` (clamped to the layer).
static inline float3 ollin_jpeg_sample(texture2d<float> src, sampler samp, float2 at, float2 size) {
    float4 c = src.sample(samp, (min(at, size - 1.0) + 0.5) / size, level(0.0));
    float3 ycc = ollin_rgb_to_ycc(linearToSrgb(saturate(ollin_unpremul(c))));
    ycc.x -= 0.5;
    return ycc;
}

fragment float4 ollin_fx_jpeg_forward(PresentOut in [[stage_in]],
                                      texture2d<float> src [[texture(0)]],
                                      sampler samp [[sampler(0)]],
                                      constant float4 *params [[buffer(0)]]) {
    float2 size = params[0].xy, padded = params[0].zw;
    bool subsampled = params[33].x > 0.5;
    float2 px = floor(in.uv * padded);
    float2 block = floor(px / 8.0) * 8.0;
    float2 uv = px - block;
    float3 sum = float3(0.0);
    for (int y = 0; y < 8; y++) {
        float cy = cos((2.0 * float(y) + 1.0) * uv.y * 0.19634954085);
        for (int x = 0; x < 8; x++) {
            float cx = cos((2.0 * float(x) + 1.0) * uv.x * 0.19634954085);
            sum += ollin_jpeg_sample(src, samp, block + float2(float(x), float(y)), size) * (cx * cy);
        }
    }
    float cu = uv.x < 0.5 ? 0.70710678118 : 1.0;
    float cv = uv.y < 0.5 ? 0.70710678118 : 1.0;
    float3 coefficient = 0.25 * cu * cv * sum;
    // The chroma's block position: the luma's, or the place inside the macroblock.
    float2 cuv = uv;
    if (subsampled) {
        float2 macro = floor(px / 16.0) * 16.0;
        cuv = px - macro;
        float2 chroma = float2(0.0);
        if (cuv.x < 8.0 && cuv.y < 8.0) {
            for (int y = 0; y < 8; y++) {
                float cy = cos((2.0 * float(y) + 1.0) * cuv.y * 0.19634954085);
                for (int x = 0; x < 8; x++) {
                    float cx = cos((2.0 * float(x) + 1.0) * cuv.x * 0.19634954085);
                    float2 at = macro + 2.0 * float2(float(x), float(y));
                    float2 mean = 0.25 * (ollin_jpeg_sample(src, samp, at, size).yz
                                        + ollin_jpeg_sample(src, samp, at + float2(1.0, 0.0), size).yz
                                        + ollin_jpeg_sample(src, samp, at + float2(0.0, 1.0), size).yz
                                        + ollin_jpeg_sample(src, samp, at + float2(1.0, 1.0), size).yz);
                    chroma += mean * (cx * cy);
                }
            }
            float ccu = cuv.x < 0.5 ? 0.70710678118 : 1.0;
            float ccv = cuv.y < 0.5 ? 0.70710678118 : 1.0;
            coefficient.yz = 0.25 * ccu * ccv * chroma;
        } else {
            coefficient.yz = float2(0.0);
            cuv = float2(0.0);
        }
    }
    int i = int(uv.y) * 8 + int(uv.x);
    int j = int(cuv.y) * 8 + int(cuv.x);
    float qLuma = params[1 + i / 4][i % 4] / 255.0;
    float qChroma = params[17 + j / 4][j % 4] / 255.0;
    float3 q = float3(qLuma, qChroma, qChroma);
    return float4(round(coefficient / q) * q, 1.0);
}

// The inverse pass: every pixel sums its block's quantized coefficients back
// through the cosines, undoes the level shift and the color transform, and
// clamps to the eight-bit range the format holds. Subsampled chroma is read
// from the pixel's macroblock with the cosines taken at the pixel's place in
// the half-resolution grid, which spreads it smoothly across the 2 by 2
// pixels it stood for. The layer's own alpha is kept (the format carries
// none). Inputs: the layer, the coefficients. params[0]: the layer's width
// and height, the padded width and height; params[1].x: 1 when the chroma is
// subsampled.
fragment float4 ollin_fx_jpeg_inverse(PresentOut in [[stage_in]],
                                      texture2d<float> src [[texture(0)]],
                                      texture2d<float> coefficients [[texture(1)]],
                                      sampler samp [[sampler(0)]],
                                      constant float4 *params [[buffer(0)]]) {
    float2 size = params[0].xy, padded = params[0].zw;
    bool subsampled = params[1].x > 0.5;
    float2 px = floor(in.uv * size);
    float2 block = floor(px / 8.0) * 8.0;
    float2 xy = px - block;
    float2 macro = floor(px / 16.0) * 16.0;
    float2 half_xy = (px - macro + 0.5) * 0.5 - 0.5;
    float3 sum = float3(0.0);
    for (int v = 0; v < 8; v++) {
        float cv = (v == 0 ? 0.70710678118 : 1.0) * cos((2.0 * xy.y + 1.0) * float(v) * 0.19634954085);
        float hv = (v == 0 ? 0.70710678118 : 1.0) * cos((2.0 * half_xy.y + 1.0) * float(v) * 0.19634954085);
        for (int u = 0; u < 8; u++) {
            float cu = (u == 0 ? 0.70710678118 : 1.0) * cos((2.0 * xy.x + 1.0) * float(u) * 0.19634954085);
            float2 at = block + float2(float(u), float(v));
            float3 c = coefficients.sample(samp, (at + 0.5) / padded, level(0.0)).rgb;
            if (subsampled) {
                float hu = (u == 0 ? 0.70710678118 : 1.0) * cos((2.0 * half_xy.x + 1.0) * float(u) * 0.19634954085);
                float2 cat = macro + float2(float(u), float(v));
                float2 cc = coefficients.sample(samp, (cat + 0.5) / padded, level(0.0)).gb;
                sum += float3(c.x * (cu * cv), cc * (hu * hv));
            } else {
                sum += c * (cu * cv);
            }
        }
    }
    float3 ycc = 0.25 * sum;
    ycc.x += 0.5;
    float3 rgb = srgbToLinear(saturate(ollin_ycc_to_rgb(ycc)));
    float a = src.sample(samp, in.uv, level(0.0)).a;
    return ollin_premul(rgb, a);
}

// The blur radius a tilt-shift or a progressive blur gives a pixel, as the
// Gaussian's sigma in pixels. params[0]: the mode (0 tilt-shift, 1
// progressive), the full radius, the layer's width and height; params[1]:
// the tilt-shift's focus (a fraction of the height where the line crosses
// the middle column), its angle, the half-width of the sharp band and the
// distance the blur takes to reach full, both fractions of the height; or
// the progressive blur's angle, and where along that direction it starts and
// reaches full, as fractions of the layer's extent along it.
static inline float ollin_varblur_sigma(float2 px, float4 head, float4 shape) {
    float radius = head.y;
    float2 size = head.zw;
    if (head.x < 0.5) {
        float2 normal = float2(-sin(shape.y), cos(shape.y));
        float d = abs(dot(px - float2(0.5 * size.x, shape.x * size.y), normal)) / size.y;
        float t = saturate((d - shape.z) / max(shape.w, 1e-4));
        return radius * t * t * (3.0 - 2.0 * t);
    }
    float2 dir = float2(cos(shape.x), sin(shape.x));
    float reach = 0.5 * (abs(dir.x) * size.x + abs(dir.y) * size.y);
    float s = (dot(px - 0.5 * size, dir) + reach) / max(2.0 * reach, 1e-4);
    return radius * saturate((s - shape.y) / max(shape.z - shape.y, 1e-4));
}

// varblur: one direction of a Gaussian whose sigma varies over the layer. The
// sigma is constant along the lines square to the way it grows, and the order of
// the two passes rests on that: the first runs along the growth, each pixel with
// its own sigma, and the second runs along those lines, where every row it
// gathers was blurred by the sigma it uses itself. The other way round, a pixel
// where the blur is full gathers rows the first pass left sharper. A pixel whose
// sigma is zero is its own texel read at its center, so the band a tilt-shift
// keeps in focus comes through byte for byte. params[0], params[1]: as
// `ollin_varblur_sigma`; params[2].x: 0 the first pass, 1 the second. The direction
// is worked out here from the angle, so a page that eases the angle between two
// frames turns the passes with it.
static inline float2 ollin_varblur_direction(float4 head, float4 shape, float pass) {
    float angle = head.x < 0.5 ? shape.y : shape.x;
    float2 d = float2(cos(angle), sin(angle));
    // An angle along an axis is that axis, so the taps land on the texels' middles.
    if (abs(d.x) < 1e-6) { d.x = 0.0; }
    if (abs(d.y) < 1e-6) { d.y = 0.0; }
    float2 square = float2(-d.y, d.x);
    // A tilt-shift's angle is its focus line's, and the blur grows square to it.
    bool along = head.x < 0.5 ? pass > 0.5 : pass < 0.5;
    return along ? d : square;
}

fragment float4 ollin_fx_varblur(PresentOut in [[stage_in]],
                                 texture2d<float> src [[texture(0)]],
                                 sampler samp [[sampler(0)]],
                                 constant float4 *params [[buffer(0)]]) {
    float2 size = params[0].zw;
    float sigma = ollin_varblur_sigma(in.uv * size, params[0], params[1]);
    float4 center = src.sample(samp, in.uv, level(0.0));
    if (sigma < 0.05) return center;
    float2 direction = ollin_varblur_direction(params[0], params[1], params[2].x);
    float2 step = direction / size;
    // Out to three sigma. Along a row or a column two texels go to a tap: one read
    // between them, nearer the one that weighs more, is the pair weighed by the
    // Gaussian. On a slant every tap already falls between texels, and reading pairs
    // there steps over fine detail, so it takes them one by one. The limit is a full
    // blur on a layer kept at four times its size.
    bool straight = direction.x == 0.0 || direction.y == 0.0;
    int stride = straight ? 2 : 1;
    int reach = min(int(ceil(3.0 * sigma)), 960);
    float4 sum = center;
    float weight = 1.0;
    float k = -0.5 / (sigma * sigma);
    for (int i = 1; i <= reach; i += stride) {
        float far = straight ? exp(k * float(2 * i + 1)) : 0.0;
        float at = float(i) + far / (1.0 + far);
        float w = exp(k * float(i * i)) * (1.0 + far);
        sum += w * (src.sample(samp, clamp(in.uv + step * at, 0.0, 1.0), level(0.0))
                  + src.sample(samp, clamp(in.uv - step * at, 0.0, 1.0), level(0.0)));
        weight += 2.0 * w;
    }
    return sum / weight;
}

// lightLeak: light bleeding into the frame from an anchor, the way it leaks
// past a camera's seal onto film. A heat field gathers a hot bloom at the
// anchor (stretched along the beam toward the middle of the frame), a broad
// shoulder around it, and streak bands parallel to the beam that fade with the
// distance in; the beam's angle and the whole field's strength drift slowly
// with the phase. The heat is dithered, mapped through a ramp (fringe, then
// mid, then hot, then white where it overexposes), and screened over the layer
// as emitted light: it adds where the layer is dark, raises the alpha over a
// transparent layer, and never darkens a pixel. params[0]: the anchor (layer
// fractions), spread, intensity; params[1]: streaks, flicker, phase, seed;
// params[2]: aspect, width, height; params[3...5]: fringe, mid, and hot, in
// encoded values.
fragment float4 ollin_fx_light_leak(PresentOut in [[stage_in]],
                                    texture2d<float> src [[texture(0)]],
                                    sampler samp [[sampler(0)]],
                                    constant float4 *params [[buffer(0)]]) {
    float4 base = src.sample(samp, in.uv);
    float spread = max(params[0].z, 1e-3), intensity = params[0].w;
    float streaks = params[1].x, flicker = params[1].y, seed = params[1].w;
    float aspect = params[2].x;
    float t = params[1].z * 0.6 + seed * 7.9;
    float2 scale = float2(aspect, 1.0);
    float2 p = in.uv * scale, anchor = params[0].xy * scale, center = 0.5 * scale;
    // The slow drift: the beam's heading wanders and the light breathes.
    float breathe = 1.0 - flicker * ollin_vnoise(float2(t * 0.8, seed + 3.1));
    float2 toward = center - anchor;
    float heading = ollin_angle(toward) + 0.35 * (ollin_vnoise(float2(t * 0.3, seed)) - 0.5);
    float2 dir = float2(cos(heading), sin(heading));
    float along = dot(p - anchor, dir);
    float across = dot(p - anchor, float2(-dir.y, dir.x));
    float r = length(float2(along * 0.6, across));
    float bloom = exp(-pow(r / (spread * 0.45), 2.0));
    float shoulder = 0.6 * exp(-r / (spread * 0.9));
    float bands = 0.0;
    for (int k = 0; k < 3; k++) {
        float f = 9.0 + 7.0 * float(k);
        float wave = 0.5 + 0.5 * sin(across * f / spread + t * (0.7 + 0.4 * float(k)) + float(k) * 1.7 + seed);
        bands += pow(wave, 6.0);
    }
    float reach = exp(-max(along, 0.0) / (spread * 1.5)) * smoothstep(-0.05, 0.1, along);
    float heat = (1.25 * bloom + shoulder + 0.85 * streaks * reach * bands / 3.0) * intensity * 2.2 * breathe;
    // The dither is weighed by the heat it breaks up, up to one step of a display
    // byte, so it stirs the light that is there and adds none where there is none:
    // an intensity of 0 is the layer, and the heat never goes under zero.
    heat += (hash12(in.uv * params[2].yz + fract(t)) - 0.5) / 255.0 * saturate(heat * 255.0);
    float3 tint = mix(params[3].rgb, params[4].rgb, smoothstep(0.0, 0.45, heat));
    tint = mix(tint, params[5].rgb, smoothstep(0.45, 1.0, heat));
    tint = mix(tint, float3(1.0), smoothstep(1.0, 2.0, heat));
    float lit = saturate(heat);
    float3 light = srgbToLinear(tint) * lit;
    return float4(base.rgb + light * max(1.0 - base.rgb, 0.0), base.a + lit * (1.0 - base.a));
}

// pagePeel: the layer as a sheet of paper curling up from a corner (or any
// point on its edge) around a cylinder. Past the fold line the sheet wraps
// the cylinder and, beyond half a turn, lies flat on top heading back, so a
// pixel can see the flipped flap, the top of the curl (the sheet's back), the
// curl's underside (the front, darkening into the crook), the flat sheet, or
// nothing where the sheet has lifted away. It is a gather: each candidate
// reads the layer at the page point that lands there, and they composite back
// to front with coverage, so the curl's edge is antialiased. The back is
// `back` with a trace of the print showing through, lit from above with a
// sheen along the curl; the flat sheet darkens under the curl and beside the
// flap, and the revealed ground takes a soft shadow just past the curl and is
// transparent beyond it. params[0]: the corner (layer fractions), amount (0
// flat, 1 peeled to the far side), radius (a fraction of the diagonal);
// params[1]: shading, sheen, shadow, width; params[2]: height; params[3]:
// the back's color (linear).
static inline float ollin_peel_inside(float2 q, float2 size) {
    float2 d = abs(q - 0.5 * size) - 0.5 * size;
    float outside = length(max(d, 0.0)) + min(max(d.x, d.y), 0.0);
    return saturate(0.5 - outside);
}

static inline float ollin_peel_box(float2 q, float2 size) {
    float2 d = abs(q - 0.5 * size) - 0.5 * size;
    return length(max(d, 0.0)) + min(max(d.x, d.y), 0.0);
}

static inline float4 ollin_over(float4 top, float4 under) {
    return top + under * (1.0 - top.a);
}

fragment float4 ollin_fx_page_peel(PresentOut in [[stage_in]],
                                   texture2d<float> src [[texture(0)]],
                                   sampler samp [[sampler(0)]],
                                   constant float4 *params [[buffer(0)]]) {
    float amount = params[0].z;
    if (amount <= 0.0) return src.sample(samp, in.uv);   // zero is an exact identity
    float2 size = float2(max(params[1].w, 1.0), max(params[2].x, 1.0));
    float shading = params[1].x, sheen = params[1].y, shadow = params[1].z;
    float R = max(params[0].w * length(size), 0.5);
    float2 P = in.uv * size, c = 0.5 * size;
    float2 toward = params[0].xy * size - c;
    float2 n = length(toward) > 1e-3 ? normalize(toward) : float2(0.70710678118);
    float extent = 0.5 * (abs(n.x) * size.x + abs(n.y) * size.y);
    float fold = extent - amount * 2.0 * extent;
    float s = dot(P - c, n) - fold;
    float gate = saturate(amount * 20.0);
    float pi = 3.14159265359;

    // The ground the sheet lifted off: transparent, with a soft shadow just past the curl.
    float4 out = float4(0.0);
    if (s > 0.0) {
        float fall = exp(-max(s - R, 0.0) / (0.7 * R)) * (1.0 - smoothstep(R, 3.0 * R, s));
        out = float4(0.0, 0.0, 0.0, 0.45 * shadow * gate * fall);
    }
    // The flat sheet, darkened under the curl's crease and beside the flap.
    if (s <= 0.0) {
        float4 flat = src.sample(samp, in.uv, level(0.0));
        float crease = 0.35 * exp(s / (0.5 * R));
        float2 mirrored = P + (pi * R - 2.0 * s) * n;
        float beside = 0.5 * (1.0 - smoothstep(0.0, 0.8 * R, ollin_peel_box(mirrored, size)));
        flat.rgb *= 1.0 - shadow * gate * saturate(crease + beside);
        out = ollin_over(flat, out);
    }
    // The curl's underside: the front of the sheet, darkening into the crook.
    if (s > 0.0 && s <= R) {
        float theta = asin(saturate(s / R));
        float2 q = P + (R * theta - s) * n;
        float4 front = src.sample(samp, clamp(q / size, 0.0, 1.0), level(0.0));
        front.rgb *= 1.0 - shading * 0.6 * pow(sin(theta), 1.5);
        out = ollin_over(front * ollin_peel_inside(q, size), out);
    }
    // The sheet's back: the top of the curl, then the flap lying flat on top.
    float2 q = P;
    float lit = 1.0, glint = 0.0;
    bool hasBack = false;
    if (s > 0.0 && s <= R) {
        float theta = pi - asin(saturate(s / R));
        q = P + (R * theta - s) * n;
        lit = mix(1.0, saturate(-cos(theta)), shading);
        float off = (theta - 0.72 * pi) / 0.12;
        glint = sheen * exp(-off * off);
        hasBack = true;
    } else if (s <= 0.0) {
        q = P + (pi * R - 2.0 * s) * n;
        hasBack = true;
    }
    if (hasBack) {
        float cover = ollin_peel_inside(q, size);
        if (cover > 0.0) {
            float4 print = src.sample(samp, clamp(q / size, 0.0, 1.0), level(0.0));
            float3 paper = mix(params[3].rgb, ollin_unpremul(print), 0.12);
            float3 rgb = paper * lit + glint;
            out = ollin_over(ollin_premul(rgb, print.a * cover), out);
        }
    }
    return out;
}

// ripple: concentric radial sine displacement from `center` (params[0]: amplitude,
// frequency, phase, aspect; params[1].xy: center in layer fractions).
fragment float4 ollin_fx_ripple(PresentOut in [[stage_in]],
                                texture2d<float> src [[texture(0)]],
                                sampler samp [[sampler(0)]],
                                constant float4 *params [[buffer(0)]]) {
    float amp = params[0].x, freq = params[0].y, phase = params[0].z, aspect = params[0].w;
    float2 ctr = params[1].xy;
    float2 d = (in.uv - ctr) * float2(aspect, 1.0);
    float r = length(d);
    float2 dir = r > 1e-5 ? d / r : float2(0.0);
    float offset = sin(r * freq * 6.28318530718 - phase) * amp;
    float2 uv = (d + dir * offset) / float2(aspect, 1.0) + ctr;
    return src.sample(samp, clamp(uv, 0.0, 1.0));
}

// mirror: reflect one half onto the other (params: vertical, flip).
fragment float4 ollin_fx_mirror(PresentOut in [[stage_in]],
                                texture2d<float> src [[texture(0)]],
                                sampler samp [[sampler(0)]],
                                constant float4 *params [[buffer(0)]]) {
    bool vertical = params[0].x > 0.5, flip = params[0].y > 0.5;
    float2 uv = in.uv;
    if (!vertical) uv.x = flip ? 0.5 + abs(uv.x - 0.5) : 0.5 - abs(uv.x - 0.5);
    else           uv.y = flip ? 0.5 + abs(uv.y - 0.5) : 0.5 - abs(uv.y - 0.5);
    return src.sample(samp, uv);
}

// polar: blend toward a polar remap of the image (params: amount, aspect) — a tunnel/fold.
fragment float4 ollin_fx_polar(PresentOut in [[stage_in]],
                               texture2d<float> src [[texture(0)]],
                               sampler samp [[sampler(0)]],
                               constant float4 *params [[buffer(0)]]) {
    float amount = params[0].x, aspect = params[0].y;
    float2 d = (in.uv - 0.5) * float2(aspect, 1.0);
    float r = length(d) * 2.0;
    float a = ollin_angle(d) / 6.28318530718 + 0.5;
    float2 uv = mix(in.uv, float2(a, r), amount);
    return src.sample(samp, clamp(uv, 0.0, 1.0));
}

// tile: repeat the image count×count, optionally mirror-tiled (params: count, mirror).
fragment float4 ollin_fx_tile(PresentOut in [[stage_in]],
                              texture2d<float> src [[texture(0)]],
                              sampler samp [[sampler(0)]],
                              constant float4 *params [[buffer(0)]]) {
    float count = params[0].x; bool mir = params[0].y > 0.5;
    float2 uv = in.uv * count;
    uv = mir ? ollin_mirror_repeat(uv) : fract(uv);
    return src.sample(samp, uv);
}

// perturb: displace by internal fbm noise — an organic heat-haze warp, no map needed
// (params: amount, scale, phase, aspect).
fragment float4 ollin_fx_perturb(PresentOut in [[stage_in]],
                                 texture2d<float> src [[texture(0)]],
                                 sampler samp [[sampler(0)]],
                                 constant float4 *params [[buffer(0)]]) {
    float amount = params[0].x, scale = params[0].y, phase = params[0].z, aspect = params[0].w;
    float2 p = float2(in.uv.x * aspect, in.uv.y) * scale;
    float nx = ollin_fbm(p + float2(phase, 0.0));
    float ny = ollin_fbm(p + float2(0.0, phase) + 31.4);
    // The push is a fraction of the layer's height along both axes.
    float2 off = (float2(nx, ny) - 0.5) * 2.0 * amount / float2(aspect, 1.0);
    return src.sample(samp, clamp(in.uv + off, 0.0, 1.0));
}

// droste: the picture inside itself, without end. The ring between `inner` and the
// layer's edge becomes a straight strip under a complex logarithm, and the strip is
// repeated along its length, which is what puts a smaller copy inside every copy.
// `twist` shears the strip first, so one turn around the middle also steps that many
// copies down in size and the rings wind into one spiral (the Escher construction).
// `zoom` slides the strip along itself: at 1 the picture is back where it started.
// (params[0]: inner, twist, aspect, zoom; params[1]: center.xy, rotation)
fragment float4 ollin_fx_droste(PresentOut in [[stage_in]],
                                texture2d<float> src [[texture(0)]],
                                sampler samp [[sampler(0)]],
                                constant float4 *params [[buffer(0)]]) {
    float inner = clamp(params[0].x, 1e-3, 0.99);
    float twist = params[0].y, aspect = params[0].z, zoom = params[0].w;
    float2 ctr = params[1].xy;
    float spin = params[1].z;

    // Center-relative and aspect-corrected, scaled so half the layer's shorter
    // side is 1: the ring then ends inside the layer whichever way it is turned.
    float2 shape = float2(aspect, 1.0) / min(aspect, 1.0);
    float2 p = (in.uv - ctr) * shape * 2.0;
    float radius = max(length(p), 1e-6);
    float angle = ollin_angle(p) - spin;

    float period = -log(inner);                 // one step down in size, along the strip
    float k = twist * period / 6.28318530718;

    // The complex log, then the rotation that shears one turn into `twist` steps:
    // (1 - i k) * (x + i y). Going around once moves the strip along by twist * period
    // and turns the source once, so the picture still closes on itself.
    float2 w = float2(log(radius), angle);
    float2 v = float2(w.x + k * w.y, w.y - k * w.x);

    // Repeat along the strip, which is the endless zoom, and land back in the ring.
    float x = v.x - zoom * period;
    x -= period * ceil(x / period);             // into [-period, 0), so exp is in [inner, 1)
    float2 z = float2(cos(v.y), sin(v.y)) * exp(x);

    float2 uv = ctr + z / shape * 0.5;
    return src.sample(samp, clamp(uv, 0.0, 1.0));
}

// Read the layer at `q`, which a warp may have sent past its edge: transparent
// there, with a pixel of fade across the rim so a curved edge does not stair-step.
// The fade is placed a quarter pixel past the edge, so a read that never left the
// layer (an identity warp) keeps every byte: the nearest a pixel center comes to
// the edge is half a pixel, and half plus three quarters is past full.
static inline float4 ollin_fx_read_within(texture2d<float> src, sampler samp, float2 q) {
    float2 fw = max(fwidth(q), 1e-6);
    float2 inside = min(q, 1.0 - q) / fw;           // to the nearest edge, in pixels
    float coverage = clamp(min(inside.x, inside.y) + 0.75, 0.0, 1.0);
    return src.sample(samp, clamp(q, 0.0, 1.0)) * coverage;
}

// lensDistortion: the radial distortion of a lens. A pixel at a distance r from
// the center reads the layer at r (1 + k1 r^2 + k2 r^4), with r a fraction of the
// distance to the farthest corner: above zero the corners read past the edge and
// straight lines bow out (a barrel), below zero they read inside and lines bow in
// (a pincushion). `scale` is the factor that keeps the frame full when asked,
// worked out on the CPU. The read is the pixel's own coordinate plus a
// displacement that is exactly zero at zero coefficients, so zero touches no byte.
// (params[0]: k1, k2, aspect, scale; params[1]: center.xy, the far corner's distance)
fragment float4 ollin_fx_lens_distortion(PresentOut in [[stage_in]],
                                         texture2d<float> src [[texture(0)]],
                                         sampler samp [[sampler(0)]],
                                         constant float4 *params [[buffer(0)]]) {
    float k1 = params[0].x, k2 = params[0].y, aspect = params[0].z, scale = params[0].w;
    float2 ctr = params[1].xy;
    float far = max(params[1].z, 1e-6);
    float2 p = (in.uv - ctr) * float2(aspect, 1.0);
    float r2 = dot(p, p) / (far * far);
    float factor = (1.0 + k1 * r2 + k2 * r2 * r2) * scale;
    float2 q = in.uv + p * (factor - 1.0) / float2(aspect, 1.0);
    return ollin_fx_read_within(src, samp, q);
}

// cornerPin: the layer laid onto four points. The three columns of the map that
// takes the output's fraction coordinates back to the layer's own (the inverse of
// the square-to-quadrilateral map, worked out on the CPU) arrive in
// params[0..2].xyz. A point carries a third number through the multiply and is
// divided by it after, which is what lets two parallel edges of the layer meet on
// the way to a vanishing point. A point on or behind the horizon (w at or below
// zero) shows nothing, and so does a pin with no area, which arrives as zeros.
// The identity map divides by exactly one, so the square pinned to itself touches
// no byte.
fragment float4 ollin_fx_corner_pin(PresentOut in [[stage_in]],
                                    texture2d<float> src [[texture(0)]],
                                    sampler samp [[sampler(0)]],
                                    constant float4 *params [[buffer(0)]]) {
    float3x3 m = float3x3(params[0].xyz, params[1].xyz, params[2].xyz);
    float3 h = m * float3(in.uv, 1.0);
    float2 q = h.xy / max(h.z, 1e-6);
    return ollin_fx_read_within(src, samp, q) * step(1e-6, h.z);
}

// MARK: - Measured distance fields (jump flooding)
//
// The counterpart of the field a sketch *writes* with `SDF`: this one is *measured*
// back out of a layer somebody drew. Three fragment kinds run in sequence, ping-ponging
// through an `rg32Float` pair that holds, per pixel, the position of the nearest place
// the layer crosses its threshold (or (-1, -1) for "none found yet"):
//
//   seed     mark the crossings themselves, at sub-pixel precision
//   flood    pass those positions outward over a ladder of halving step sizes
//   resolve  turn the nearest position into a signed distance and a direction
//
// The flood is the jump-flooding algorithm (Rong & Tan 2006), and the ladder carries one
// extra step-1 pass at its head (the 1+JFA variant, Rong & Tan 2007); both are credited in
// ATTRIBUTION.md. Positions are kept in 32-bit float because the whole point of the seed
// pass is sub-pixel accuracy, and a half float spaces integers a whole unit apart past
// 1024, which would quantize the measurement back onto the pixel grid. Every tap is a
// `read`, never a `sample`: these are exact texel lookups, and a filtered fetch would
// average two unrelated positions into a third place that has no seed at all. A tap past
// the border reads the nearest texel inside it, through `ollin_field_tap`. Each pass
// returns a `float4` (the field targets keep the first two components) so the page can
// run the same fragments over its own float targets.

// A texel at `p`, clamped onto the texture. A clamped tap is still a real position (the
// flood keeps the nearest of them), so the border needs no branch.
static inline float4 ollin_field_tap(texture2d<float> t, int2 p) {
    int2 last = int2(int(t.get_width()) - 1, int(t.get_height()) - 1);
    return t.read(uint2(clamp(p, int2(0), last)));
}

// The value the threshold cuts. Modes match `Filter.FieldSource.rawIndex`.
// Alpha is the coverage as it is stored. Brightness and a single channel are
// read as written, so a threshold of 0.5 cuts where the layer holds
// `Color(white: 0.5)`, the gray `threshold(0.5)` cuts at.
static inline float ollin_field_value(float4 c, float mode) {
    if (mode < 0.5) { return c.a; }
    float3 u = ollin_unpremul(c);
    if (mode < 1.5) { return ollin_as_written(float3(ollin_luma(u))).x; }
    float3 w = ollin_as_written(u);
    if (mode < 2.5) { return w.r; }
    if (mode < 3.5) { return w.g; }
    return w.b;
}

// Seed: find where the layer crosses `threshold` and store the crossing point itself,
// not the pixel that holds it. Each pixel looks at its four axial neighbors; where the
// two sides fall on opposite sides of the threshold the crossing lies a fraction of a
// texel away, and that fraction is what a linear interpolation between the two values
// reads off. For a hard mask it lands half a texel out, which is the true edge of a
// hard-edged shape; for an antialiased one it follows the coverage. Snapping to the pixel
// center instead biases every measurement by up to half a pixel and steps the whole field
// along the pixel grid, which is visible the moment the field drives an outline.
// params[0] = (threshold, source mode, -, -)
fragment float4 ollin_field_seed(PresentOut in [[stage_in]],
                                 texture2d<float> src [[texture(0)]],
                                 constant float4 *params [[buffer(0)]]) {
    float threshold = params[0].x;
    float mode = params[0].y;
    int2 p = int2(in.position.xy);
    float2 here = float2(p) + 0.5;
    float v = ollin_field_value(src.read(uint2(p)), mode);
    bool inside = v >= threshold;
    const int2 axes[4] = { int2(1, 0), int2(-1, 0), int2(0, 1), int2(0, -1) };
    float2 best = float2(-1.0);
    float bestT = 2.0;
    for (int i = 0; i < 4; ++i) {
        // Clamping at the border reads this pixel again, which cannot cross its own
        // threshold, so the layer's outer edge is not an edge the field measures to.
        float n = ollin_field_value(ollin_field_tap(src, p + axes[i]), mode);
        if ((n >= threshold) == inside) { continue; }        // no crossing this way
        float drop = v - n;
        float t = (abs(drop) > 1e-6) ? (v - threshold) / drop : 0.5;
        t = clamp(t, 0.0, 1.0);
        if (t < bestT) { bestT = t; best = here + float2(axes[i]) * t; }
    }
    return float4(best, 0.0, 0.0);
}

// Flood: one rung of the ladder. The pixel keeps the nearest seed position among its own
// and the eight neighbors `step` texels away, so a seed reaches the whole layer in a
// number of passes that grows with the logarithm of its size rather than its width.
// params[0] = (step in texels, -, -, -)
fragment float4 ollin_field_flood(PresentOut in [[stage_in]],
                                  texture2d<float> src [[texture(0)]],
                                  constant float4 *params [[buffer(0)]]) {
    // Clamping each tap onto the texture rather than bounds-checking it: the same answer
    // (a clamped tap hands back a seed position that is real, and the pass keeps the
    // nearest of them) for less GPU time, since a ladder this long is bound by how fast
    // it can read.
    int step = int(params[0].x);
    int2 p = int2(in.position.xy);
    float2 here = float2(p) + 0.5;
    float2 best = src.read(uint2(p)).xy;
    float bestD = (best.x < 0.0) ? FLT_MAX : distance_squared(here, best);
    for (int j = -1; j <= 1; ++j) {
        for (int i = -1; i <= 1; ++i) {
            if (i == 0 && j == 0) { continue; }
            float2 s = ollin_field_tap(src, p + int2(i * step, j * step)).xy;
            if (s.x < 0.0) { continue; }
            float d = distance_squared(here, s);
            if (d < bestD) { bestD = d; best = s; }
        }
    }
    return float4(best, 0.0, 0.0);
}

// Resolve: the flooded positions read out as the field a sketch uses. Red is the distance
// in canvas pixels, signed negative inside the shape; green and blue are the unit direction
// from this pixel toward the nearest edge, so `pixel + direction * abs(distance)` lands on
// the edge point itself and a sketch can look up whatever was drawn there. The ladder works
// in the layer's texels, and the last slot says how many canvas pixels one texel is, so a
// layer kept at half size reports the distances a full-size one does. A pixel the ladder
// never reached (an empty layer, or a seed farther away than the caller asked for) reads
// the far value with a zero direction, which says "nothing within reach" rather than
// pointing somewhere untrue.
// params[0] = (threshold, source mode, far distance in texels, canvas pixels to a texel)
fragment float4 ollin_field_resolve(PresentOut in [[stage_in]],
                                    texture2d<float> seeds [[texture(0)]],
                                    texture2d<float> src [[texture(1)]],
                                    constant float4 *params [[buffer(0)]]) {
    float threshold = params[0].x;
    float mode = params[0].y;
    float far = params[0].z;
    float unit = params[0].w;
    int2 p = int2(in.position.xy);
    bool inside = ollin_field_value(src.read(uint2(p)), mode) >= threshold;
    float2 seed = seeds.read(uint2(p)).xy;
    if (seed.x < 0.0) { return float4((inside ? -far : far) * unit, 0.0, 0.0, 1.0); }
    float2 toEdge = seed - (float2(p) + 0.5);
    float d = length(toEdge);
    // The ladder carries a seed about twice as far as it was asked to, so a seed
    // can arrive from past the reach: its distance is held there, and its
    // direction is dropped with it.
    float2 dir = (d > 1e-6 && d < far) ? toEdge / d : float2(0.0);
    d = min(d, far) * unit;
    return float4(inside ? -d : d, dir.x, dir.y, 1.0);
}

// Read a measured field back as a picture: the signed distance mapped through a 256-step
// ramp over `from`…`to` pixels. Repeating wraps the ramp instead of clamping it, which
// draws the field as contour bands. The field is `read`, not sampled: its red channel is a
// distance in pixels, and averaging two of those is only meaningful by accident.
// params[0] = (from, to, repeating, -)
fragment float4 ollin_fx_field_map(PresentOut in [[stage_in]],
                                   texture2d<float> field [[texture(0)]],
                                   texture2d<float> lut [[texture(1)]],
                                   sampler samp [[sampler(0)]],
                                   constant float4 *params [[buffer(0)]]) {
    float from = params[0].x;
    float to = params[0].y;
    bool repeats = params[0].z > 0.5;
    float d = field.read(uint2(in.position.xy)).r;
    float span = to - from;
    if (abs(span) < 1e-6) { span = 1e-6; }
    float t = (d - from) / span;
    t = repeats ? fract(t) : clamp(t, 0.0, 1.0);
    float4 c = lut.sample(samp, float2(t, 0.5));
    return ollin_premul(c.rgb, c.a);
}

// MARK: - Layer styles
//
// A layer's own edge given an outline, a glow, a shadow, or a bevel. Each style reads the
// layer and one prepared texture beside it: the distance field measured from the layer's
// alpha (the outline, both glows, the bevel) or the layer blurred (both shadows). Every
// style is one of two composites, both in premultiplied linear light:
//
//   under   paint laid beneath the layer, showing only where the layer is not opaque
//           (an outer outline, an outer glow, a drop shadow)
//   inside  the layer's own color moved toward a paint, within the layer's coverage
//           (an inner outline, an inner glow, an inner shadow, a bevel's light and shade)
//
// Both are written so a weight of zero hands back the layer's own bytes: `c + 0` is `c`.
// A style that reaches a pixel at all reaches it through these two, so the layer's
// antialiased edge is composited once, by the coverage it already has, and no seam opens
// between the layer and what was laid under or over it.

// Paint laid under a premultiplied layer `c`, `k` of it.
static inline float4 ollin_style_under(float4 c, float3 paint, float k) {
    return c + float4(paint, 1.0) * (k * (1.0 - c.a));
}

// The layer's color moved `k` of the way toward `paint`, inside its own coverage.
static inline float4 ollin_style_inside(float4 c, float3 paint, float k) {
    return c + (float4(paint * c.a, c.a) - c) * k;
}

// A strength that fades in over the first pixel of a style's reach, so a reach of zero
// leaves the layer's own bytes.
static inline float ollin_style_fade(float reach) {
    return clamp(reach, 0.0, 1.0);
}

// The scale that keeps a band's ink equal to its width below a pixel, the way a thin
// stroke's is kept. A band's outer edge is a one-pixel ramp off the measured distance and
// its inner edge is the layer's own antialiased edge, so across a box-filtered edge a band
// `w` wide carries w^2/2 + w/2 + 1/6 - w^3/6 of ink: `w` exactly from a pixel up, but a
// sixth of a pixel at a width of zero. Dividing that out conserves the ink, and a band of
// zero width draws nothing at all.
static inline float ollin_style_band_ink(float width) {
    float w = clamp(width, 0.0, 1.0);
    return 6.0 * w / (1.0 + 3.0 * w + 3.0 * w * w - w * w * w);
}

// Outline: a band of paint `width` pixels wide along the layer's edge, outside it, inside
// it, or centered on it, each side's edge antialiased off the measured distance.
// params[0] = (width, align: 0 center 1 inside 2 outside, -, -); params[1] = paint (linear
// rgb, opacity)
fragment float4 ollin_fx_outline(PresentOut in [[stage_in]],
                                 texture2d<float> src [[texture(0)]],
                                 texture2d<float> field [[texture(1)]],
                                 constant float4 *params [[buffer(0)]]) {
    uint2 p = uint2(in.position.xy);
    float4 c = src.read(p);
    float d = field.read(p).r;
    float width = max(params[0].x, 0.0);
    float align = params[0].y;
    float3 paint = params[1].rgb;
    float opacity = params[1].a;
    if (align > 1.5) {
        float k = clamp(width - d + 0.5, 0.0, 1.0) * ollin_style_band_ink(width) * opacity;
        return ollin_style_under(c, paint, k);
    }
    if (align > 0.5) {
        float k = clamp(d + width + 0.5, 0.0, 1.0) * ollin_style_band_ink(width) * opacity;
        return ollin_style_inside(c, paint, k);
    }
    // Centered: half the width on each side of the edge, each half its own band.
    float half_width = 0.5 * width;
    float ink = ollin_style_band_ink(half_width) * opacity;
    float4 inner = ollin_style_inside(c, paint, clamp(d + half_width + 0.5, 0.0, 1.0) * ink);
    return ollin_style_under(inner, paint, clamp(half_width - d + 0.5, 0.0, 1.0) * ink);
}

// Glow: paint fading with the distance from the edge, as the square of the share of
// `radius` still left to cross, so it starts at full strength on the edge and reaches
// nothing at `radius` without a visible end. Outside, it is laid under the layer; inside,
// it tints the layer inward from its edge.
// params[0] = (radius, inside 0/1, -, -); params[1] = paint (linear rgb, opacity)
fragment float4 ollin_fx_glow(PresentOut in [[stage_in]],
                              texture2d<float> src [[texture(0)]],
                              texture2d<float> field [[texture(1)]],
                              constant float4 *params [[buffer(0)]]) {
    uint2 p = uint2(in.position.xy);
    float4 c = src.read(p);
    float d = field.read(p).r;
    float radius = max(params[0].x, 0.0);
    bool inside = params[0].y > 0.5;
    float3 paint = params[1].rgb;
    float ink = params[1].a * ollin_style_fade(radius);
    float across = inside ? -d : d;
    float left = 1.0 - clamp(across / max(radius, 1e-4), 0.0, 1.0);
    float k = left * left * ink;
    return inside ? ollin_style_inside(c, paint, k) : ollin_style_under(c, paint, k);
}

// How steeply a bevel climbs at `s` pixels in from the edge, as rise over run: a quarter
// sine (rounded), steepest at the edge and level where it meets the top, or a straight ramp
// (chiseled), whose crease with the top is antialiased over the pixel it falls in. Just
// outside the edge the slope is the edge's own, so the antialiased rim takes the edge's
// light rather than none.
static inline float ollin_bevel_slope(float s, float width, float depth, bool chiseled) {
    float t = max(s, 0.0) / max(width, 1e-4);
    if (chiseled) { return depth * clamp(width - s + 0.5, 0.0, 1.0); }
    return (t >= 1.0) ? 0.0 : depth * (M_PI_F * 0.5) * cos(t * M_PI_F * 0.5);
}

// Bevel: the band `width` pixels in from the edge raised into a slope and lit.
//
// The slope's steepness is the profile's, read at the pixel's measured distance; its
// direction is the gradient of that distance taken by a Sobel stencil two pixels wide,
// never the field's direction channel. The field is the distance to a row of discrete edge
// points, so both its direction and the gradient across one pixel turn by up to a pixel's
// width over the distance (about ten degrees three pixels in, measured 7 degrees RMS on a
// disc, which draws as radial streaks once the light divides it out); the wider stencil
// averages along the edge and holds the error under one degree (2.5 at worst). Where two
// edges meet at a ridge the averaged gradient shrinks, so the slope levels off across the
// ridge the way a sampled height does.
//
// The light comes from `angle` (canvas convention, y down) raised `elevation` above the
// layer. A slope turned toward it moves toward the highlight by how much more light it
// takes than the flat top does, reaching the full highlight facing the light; one turned
// away moves toward the shadow by how much less, reaching the full shadow when it takes
// none. The flat top keeps the layer's own bytes.
// params[0] = (width, depth, profile: 0 rounded 1 chiseled, -); params[1] = (angle,
// elevation, -, -); params[2] = highlight (linear rgb, opacity); params[3] = shadow
fragment float4 ollin_fx_bevel(PresentOut in [[stage_in]],
                               texture2d<float> src [[texture(0)]],
                               texture2d<float> field [[texture(1)]],
                               constant float4 *params [[buffer(0)]]) {
    int2 p = int2(in.position.xy);
    float4 c = src.read(uint2(p));
    float width = max(params[0].x, 0.0);
    float depth = max(params[0].y, 0.0);
    bool chiseled = params[0].z > 0.5;
    float d = field.read(uint2(p)).r;
    float slope = ollin_bevel_slope(-d, width, depth, chiseled) * ollin_style_fade(width);
    // On the flat top, or under no paint, there is nothing to light.
    if (slope <= 0.0 || c.a <= 0.0) { return c; }
    float2 g = float2(0.0);
    const int2 taps[8] = { int2(-2, -2), int2(0, -2), int2(2, -2), int2(-2, 0),
                           int2(2, 0), int2(-2, 2), int2(0, 2), int2(2, 2) };
    const float2 weights[8] = { float2(-1, -1), float2(0, -2), float2(1, -1), float2(-2, 0),
                                float2(2, 0), float2(-1, 1), float2(0, 2), float2(1, 1) };
    for (int i = 0; i < 8; ++i) { g += weights[i] * ollin_field_tap(field, p + taps[i]).r; }
    g /= 16.0;                                   // the stencil's weight times its four-pixel span
    float reach = length(g);
    if (reach <= 0.0) { return c; }
    // The distance grows outward, so its gradient is the outward direction; a ridge's
    // shorter gradient levels the slope there.
    float2 outward = g / max(reach, 1.0);
    float3 n = normalize(float3(outward * slope, 1.0));
    float angle = params[1].x, elevation = params[1].y;
    float ce = cos(elevation);
    float3 L = float3(cos(angle) * ce, sin(angle) * ce, sin(elevation));
    float facing = dot(n, L);
    float toward = clamp((facing - L.z) / max(1.0 - L.z, 1e-4), 0.0, 1.0);
    float away = clamp((L.z - facing) / max(L.z, 1e-4), 0.0, 1.0);
    float4 out = ollin_style_inside(c, params[2].rgb, toward * params[2].a);
    return ollin_style_inside(out, params[3].rgb, away * params[3].a);
}

// The alpha of a layer at pixel position `q` (pixel units, y down), read bilinearly from
// four texels with nothing past the border, so a whole-pixel offset lands on one texel
// exactly and a shadow slides off the canvas rather than smearing its edge.
static inline float ollin_style_alpha_at(texture2d<float> t, float2 q) {
    float2 g = q - 0.5;
    float2 base = floor(g);
    float2 w = g - base;
    int2 corner = int2(base);
    int2 size = int2(int(t.get_width()), int(t.get_height()));
    float a = 0.0;
    for (int j = 0; j < 2; ++j) {
        for (int i = 0; i < 2; ++i) {
            int2 at = corner + int2(i, j);
            if (at.x < 0 || at.y < 0 || at.x >= size.x || at.y >= size.y) { continue; }
            float weight = (i == 0 ? 1.0 - w.x : w.x) * (j == 0 ? 1.0 - w.y : w.y);
            a += weight * t.read(uint2(at)).a;
        }
    }
    return a;
}

// Carry: a layer's alpha moved by `offset` pixels, for a shadow to blur where it lands. The
// texture written may have room before the layer's first column and row, `origin` texels of it.
// params[0] = (offset x, offset y, origin x, origin y)
fragment float4 ollin_fx_carry(PresentOut in [[stage_in]],
                               texture2d<float> src [[texture(0)]],
                               constant float4 *params [[buffer(0)]]) {
    return float4(0.0, 0.0, 0.0, ollin_style_alpha_at(src, in.position.xy - params[0].zw - params[0].xy));
}

// Shadow: the layer's alpha, moved by `offset` pixels and blurred there, then painted. The
// blurred texture may be larger than the layer, with its room on the side the shadow moves
// toward, so a shadow that moves left or up finds the layer past that room. A drop shadow
// lies under the layer; an inner shadow is the same blur read the other way round (what
// the layer does not cover, blurred and moved), held inside the layer.
// params[0] = (offset x, offset y, inside 0/1, -); params[1] = paint (linear rgb, opacity)
fragment float4 ollin_fx_shadow(PresentOut in [[stage_in]],
                                texture2d<float> src [[texture(0)]],
                                texture2d<float> blurred [[texture(1)]],
                                constant float4 *params [[buffer(0)]]) {
    uint2 p = uint2(in.position.xy);
    float4 c = src.read(p);
    int2 room = int2(int(blurred.get_width()), int(blurred.get_height()))
              - int2(int(src.get_width()), int(src.get_height()));
    if (params[0].x >= 0.0) { room.x = 0; }
    if (params[0].y >= 0.0) { room.y = 0; }
    float a = blurred.read(p + uint2(room)).a;
    bool inside = params[0].z > 0.5;
    float3 paint = params[1].rgb;
    if (inside) { return ollin_style_inside(c, paint, (1.0 - a) * params[1].a); }
    return ollin_style_under(c, paint, a * params[1].a);
}

// MARK: - Summed-area tables
//
// A table in which every texel holds the sum of everything above and to the left of
// it, itself included (Crow 1984). Once it is built, the sum over any axis-aligned
// rectangle is four reads and three additions, so a box average over a thousand-pixel
// window costs exactly what a three-pixel one costs. That flat cost is the point, and
// it is what the box blur and the adaptive threshold below both stand on.
//
// The table is built by recursive doubling (Hensley et al. 2005): one pass adds what
// sits `step` texels back, and doubling `step` each pass carries a row's whole prefix
// in a number of passes that grows with the logarithm of its width. The same ladder
// then runs down the columns.
//
// Two facts decide the storage, and both are load-bearing. The table holds sums rather
// than colors, so it runs in `rgba32Float`: a canvas of ones adds up past a million,
// and a half float spaces integers a whole unit apart long before that. And every
// element is biased by -0.5 before it goes in (Hensley's own recommendation), which
// halves the largest magnitude the table must hold and hands one bit of mantissa back
// to the data. The consumers add the bias back after they divide by the area, because
// the mean of (v - 0.5) over a window is the mean of v less 0.5, whatever the window.

// Seed: the layer's own texels, biased, ready to accumulate.
fragment float4 ollin_sat_seed(PresentOut in [[stage_in]],
                               texture2d<float> src [[texture(0)]]) {
    return src.read(uint2(in.position.xy)) - 0.5;
}

// One rung of the ladder: add what sits `step` texels back along the axis. Nothing sits
// back of the first `step` texels, so those keep what they already carry.
// params[0] = (step in texels, 1 for the vertical axis, -, -)
fragment float4 ollin_sat_scan(PresentOut in [[stage_in]],
                               texture2d<float> src [[texture(0)]],
                               constant float4 *params [[buffer(0)]]) {
    int step = int(params[0].x);
    bool vertical = params[0].y > 0.5;
    int2 p = int2(in.position.xy);
    float4 sum = src.read(uint2(p));
    int2 back = vertical ? int2(p.x, p.y - step) : int2(p.x - step, p.y);
    if (back.x >= 0 && back.y >= 0) { sum += src.read(uint2(back)); }
    return sum;
}

// The sum over the inclusive rectangle `lo`…`hi`, and the area it really covered. The
// rectangle is clamped to the table, and `area` reports the clamped size rather than the
// asked-for one, so a window that hangs over the border averages what is actually there
// instead of darkening toward the edges.
static inline float4 ollin_sat_box(texture2d<float> sat, int2 lo, int2 hi,
                                   thread float &area) {
    int2 last = int2(int(sat.get_width()) - 1, int(sat.get_height()) - 1);
    lo = clamp(lo, int2(0), last);
    hi = clamp(hi, lo, last);
    area = float(hi.x - lo.x + 1) * float(hi.y - lo.y + 1);
    float4 s = sat.read(uint2(hi));
    if (lo.x > 0) { s -= sat.read(uint2(lo.x - 1, hi.y)); }
    if (lo.y > 0) { s -= sat.read(uint2(hi.x, lo.y - 1)); }
    if (lo.x > 0 && lo.y > 0) { s += sat.read(uint2(lo.x - 1, lo.y - 1)); }
    return s;
}

// The mean over a square window of the given radius, with the bias added back.
static inline float4 ollin_sat_mean(texture2d<float> sat, int2 p, int radius) {
    float area;
    float4 s = ollin_sat_box(sat, p - radius, p + radius, area);
    return s / max(area, 1.0) + 0.5;
}

// Box blur: every pixel becomes the average of the square around it. Four reads whatever
// the radius, so a blur that reaches across the canvas costs what a three-pixel one does.
// params[0] = (radius in texels, -, -, -)
fragment float4 ollin_fx_box_blur(PresentOut in [[stage_in]],
                                  texture2d<float> sat [[texture(0)]],
                                  texture2d<float> src [[texture(1)]],
                                  constant float4 *params [[buffer(0)]]) {
    int radius = int(params[0].x);
    // A radius of zero is the pixel itself, and it comes out of the layer rather than out
    // of the table on purpose. A one-texel window is a difference between four running
    // totals that are each about as large as the table gets, which is the worst case there
    // is for its precision, and it would be spent disturbing a picture meant to come
    // through untouched.
    if (radius < 1) { return src.read(uint2(in.position.xy)); }
    return ollin_sat_mean(sat, int2(in.position.xy), radius);
}

// Adaptive threshold (Bradley & Roth 2007): cut each pixel against the average of its own
// neighborhood rather than against one number for the whole picture. A pixel goes dark
// where it falls a fraction `bias` below that local average, which keeps hard contrast
// and ignores a slow change in illumination, so lettering comes out of a photograph that
// is lit from one side.
//
// The test is a *fraction* of the local mean rather than a distance below it, and that is
// the property the whole technique rests on: light falling unevenly on a page multiplies
// what comes back, so only a test that scales with the mean survives it unchanged. It is
// also why the comparison is made here in linear light, where that multiplication is a
// plain scale. (The published form works on gamma-encoded bytes, where it is not.)
//
// The value read is luminance as the layer composites, which is why the mean can come
// straight out of the table: luminance is a linear function of the channels, so the
// luminance of the mean is the mean of the luminance. Unpremultiplying first would not
// have that property, and the mean would then be of a different quantity than the sample.
// The two tones carry the layer's own alpha, so a mark on an empty layer binarizes
// without the empty part turning into a black rectangle.
// params[0] = (radius in texels, bias, 1 to invert, -)
fragment float4 ollin_fx_adaptive_threshold(PresentOut in [[stage_in]],
                                            texture2d<float> sat [[texture(0)]],
                                            texture2d<float> src [[texture(1)]],
                                            constant float4 *params [[buffer(0)]]) {
    int2 p = int2(in.position.xy);
    float bias = params[0].y;
    bool invert = params[0].z > 0.5;
    float4 here = src.read(uint2(p));
    float mean = ollin_luma(ollin_sat_mean(sat, p, int(params[0].x)).rgb);
    bool lit = ollin_luma(here.rgb) >= mean * (1.0 - bias);
    if (invert) { lit = !lit; }
    return ollin_premul(float3(lit ? 1.0 : 0.0), here.a);
}

// MARK: - Procedural generators (no input texture)
//
// Each fills a layer from its parameters alone (params[0] geometry + aspect,
// params[1] foreground, params[2] background), keeping cells square via aspect.
// The two colors arrive as a sketch wrote them and leave weighted by their own
// alpha (`ollin_mix_inks`), as everything a layer holds is, so a see-through
// color composites as that much of itself and never as added light.

// checkers: a two-color board, `scale` cells down the layer.
fragment float4 ollin_gen_checkers(PresentOut in [[stage_in]],
                                   constant float4 *params [[buffer(0)]]) {
    float scale = params[0].x, aspect = params[0].y;
    float2 cell = floor(float2(in.uv.x * aspect, in.uv.y) * scale);
    float m = fmod(cell.x + cell.y, 2.0);
    return ollin_mix_inks(params[1], params[2], m < 1.0 ? 0.0 : 1.0);
}

// gridLines: a line grid, `scale` cells down the layer, lines params[0].y of a
// cell wide, one through the middle of each cell. A pixel takes the share of
// itself the lines cover: across each axis, the overlap of the line's band with
// the pixel's own span, so a line's ink is its width at any size, a weight of 0
// draws nothing, and a line thinner than a pixel is that much fainter. The
// pixel's span is the step of the coordinate before it wraps into a cell: the
// step of the wrapped one is a whole cell wherever the wrap falls inside one 2
// by 2 block of pixels, which draws a faint second line at such a cell edge.
fragment float4 ollin_gen_grid(PresentOut in [[stage_in]],
                               constant float4 *params [[buffer(0)]]) {
    float scale = params[0].x, weight = params[0].y, aspect = params[0].z;
    float2 q = float2(in.uv.x * aspect, in.uv.y) * scale;
    float2 g = abs(fract(q) - 0.5);                         // distance from the cell's line
    float2 px = max(fwidth(q), 1e-6);
    float hw = max(weight, 0.0) * 0.5;
    float2 cover = clamp((min(g + 0.5 * px, hw) - max(g - 0.5 * px, -hw)) / px, 0.0, 1.0);
    float lines = cover.x + cover.y - cover.x * cover.y;    // either line, counted once where they cross
    return ollin_mix_inks(params[2], params[1], lines);     // fg lines over bg
}

// bars: parallel stripes, `scale` of them down the layer's height (and as wide
// when they stand upright); params[0].y selects the axis.
fragment float4 ollin_gen_bars(PresentOut in [[stage_in]],
                               constant float4 *params [[buffer(0)]]) {
    float scale = params[0].x, aspect = params[0].z;
    bool vertical = params[0].y > 0.5;
    float coord = vertical ? in.uv.x * aspect : in.uv.y;
    float m = fmod(floor(coord * scale), 2.0);
    return ollin_mix_inks(params[1], params[2], m < 1.0 ? 0.0 : 1.0);
}

// noise: fractal value noise, soft cloud (sharpness 0) to hard two-tone (1).
// params[0].w > 0 domain-warps the field (0 takes the exact plain-fbm path).
fragment float4 ollin_gen_noise(PresentOut in [[stage_in]],
                                constant float4 *params [[buffer(0)]]) {
    float scale = params[0].x, sharpness = params[0].y, aspect = params[0].z;
    float warp = params[0].w;
    float2 p = float2(in.uv.x * aspect, in.uv.y) * scale;
    float n = warp > 0.0 ? ollin_warped_fbm(p, warp) : ollin_fbm(p);
    // sharpness widens the smoothstep from a full ramp (soft) to a hard edge at 0.5.
    float w = mix(0.5, 0.002, sharpness);
    float t = smoothstep(0.5 - w, 0.5 + w, n);
    return ollin_mix_inks(params[2], params[1], t);
}

// cellular: Worley cell distances, styled. params[0] = (scale, jitter, aspect,
// phase), params[1].x = style: 0 cells (nearest-distance ramp), 1 borders
// (thin lines where nearest and second-nearest meet), 2 mosaic (flat per-cell
// hash blend). Feature points wander sinusoidally on hashed orbits, so the
// field is periodic in phase over 2π and a whole lap loops seamlessly.
fragment float4 ollin_gen_cellular(PresentOut in [[stage_in]],
                                   constant float4 *params [[buffer(0)]]) {
    float scale = params[0].x, jitter = params[0].y, aspect = params[0].z;
    float phase = params[0].w, style = params[1].x;
    float2 p = float2(in.uv.x * aspect, in.uv.y) * scale;
    // The search `worley2` makes, with each cell's point circling inside its
    // cell on an offset of its own as the phase runs. Jitter scales the
    // circle, so 0 pins every point to its cell's center.
    float4 hit = ollin_worley_search(p, jitter, phase, true);
    float f1 = sqrt(hit.x), f2 = sqrt(hit.y);
    float t;
    if (style < 0.5) {
        t = clamp(f1, 0.0, 1.0);
    } else if (style < 1.5) {
        float b = f2 - f1;
        float aa = fwidth(b) + 1e-3;
        t = 1.0 - smoothstep(0.05 - aa, 0.05 + aa, b);
    } else {
        // A tone for the winning cell: a second word from the cell's own.
        uint tone = ollin_mix_bits(ollin_worley_word(int2(hit.zw)) ^ 0x544F4E45u);
        t = float(tone >> 8u) * (1.0 / 16777216.0);
    }
    return ollin_mix_inks(params[3], params[2], t);
}

// gaborNoise: sparse Gabor convolution (see `gaborNoise` in the library).
// params[0] = (wavelength in pixels, bandwidth, angle, spread), params[1] =
// (impulses per kernel, phase, seed), params[2] = the layer's pixel size, so
// the field is measured in pixels and the CPU `gaborNoise` reads the same
// value at the same pixel. params[3] foreground, params[4] background.
fragment float4 ollin_gen_gabor(PresentOut in [[stage_in]],
                                constant float4 *params [[buffer(0)]]) {
    float2 p = in.uv * params[2].xy;
    OllinGabor g = ollin_gabor_setup(params[0].x, params[0].y, params[0].z, params[0].w,
                                     params[1].x, params[1].y, uint(params[1].z));
    float t = clamp(0.5 + 0.5 * ollin_gabor_sum(g, p) * g.norm, 0.0, 1.0);
    return ollin_mix_inks(params[4], params[3], t);
}

// arrows: a two-channel field drawn as arrows, one per cell of `spacing` pixels
// (params[1].x), the vector at the cell's center (red across, green down, the
// field's own units) scaled by params[1].y into pixels and drawn from that center
// as a shaft with two barbs, params[1].z wide, in params[2] (linear rgb + alpha).
// A pixel asks the arrows of its own cell and the eight around it, which is every
// arrow that can reach it once a shaft is held to the spacing (a longer vector is
// cut to it, since the arrows say direction and the scale says how much is drawn).
// Coverage is a ramp about the half width, one canvas pixel wide or one texel
// of a coarser layer (params[0].z, a texel's width in canvas pixels), so the
// ink anti-aliases and composites over anything; a vector shorter than half
// that ramp (half a pixel, or half a texel of a coarser layer) draws nothing.
// Every length here is in canvas pixels: params[0].xy is one of them in the
// layer's coordinates.
fragment float4 ollin_fx_arrows(PresentOut in [[stage_in]],
                                texture2d<float> src [[texture(0)]],
                                sampler samp [[sampler(0)]],
                                constant float4 *params [[buffer(0)]]) {
    float2 texel = params[0].xy;
    float2 size = 1.0 / texel;
    float spacing = max(2.0, params[1].x);
    float scale = params[1].y;
    float width = max(0.5, params[1].z);
    float soft = 0.5 * max(params[0].z, 1.0);
    float4 color = params[2];
    float2 p = in.uv * size;
    float2 home = floor(p / spacing);
    float coverage = 0.0;
    for (int dy = -1; dy <= 1; dy++) {
        for (int dx = -1; dx <= 1; dx++) {
            float2 c = (home + float2(float(dx), float(dy)) + 0.5) * spacing;
            if (c.x < 0.0 || c.y < 0.0 || c.x >= size.x || c.y >= size.y) { continue; }
            float2 v = src.sample(samp, c * texel, level(0.0)).xy * scale;
            float len = length(v);
            if (len < soft) { continue; }
            float shown = min(len, spacing * 0.9);
            float2 dir = v / len;
            float2 head = c + dir * shown;
            float d = sdSegment(p, c, head);
            float barb = min(shown * 0.4, spacing * 0.3);
            float2 n = float2(-dir.y, dir.x);
            float2 b1 = head - dir * barb + n * barb * 0.55;
            float2 b2 = head - dir * barb - n * barb * 0.55;
            d = min(d, min(sdSegment(p, head, b1), sdSegment(p, head, b2)));
            coverage = max(coverage, 1.0 - smoothstep(width * 0.5 - soft, width * 0.5 + soft, d));
        }
    }
    float a = color.a * coverage;
    return float4(color.rgb * a, a);
}

// MARK: - Wipes: a layer taken in an order
//
// A wipe's order is a number per pixel from 0 (goes first) to 1 (goes last).
// Five shapes make it (a straight edge, a growing circle, a clock hand, a grid
// of cells, smooth noise) and the modifiers reshape it in one fixed order: the
// fold, the tiling, the bands, the shuffle (a slot read from a permutation strip
// the CPU drew from the seed), the checkerboard, the diamonds, the reversal.
// Rows (kept in step with WipeOrder.rows): w0 = (shape, three numbers), w1 =
// (folded, tiles, bands, pieces shuffled or 0), w2 = (checker, diamond,
// reversed, the layer's aspect). Distances are in layer heights, so a circle
// stays round on a wide layer.
static inline float ollin_wipe_order(float2 uv, float4 w0, float4 w1, float4 w2,
                                     texture2d<float> perm) {
    float aspect = max(w2.w, 1e-6);
    float2 p = float2((uv.x - 0.5) * aspect, uv.y - 0.5);
    float t = 0.0;
    float slot = -1.0;
    float slots = 0.0;
    float parity = 0.0;
    float2 local = float2(0.0);
    bool isCells = false;
    if (w0.x < 0.5) {
        // A straight edge: the projection on the direction, the corner farthest
        // back at 0 and the one farthest ahead at 1.
        float span = abs(w0.y) * aspect + abs(w0.z);
        t = dot(p, w0.yz) / max(span, 1e-6) + 0.5;
    } else if (w0.x < 2.5) {
        float2 q = p - float2((w0.y - 0.5) * aspect, w0.z - 0.5);
        if (w0.x < 1.5) {
            // A circle, reaching 1 at the layer's farthest corner.
            float2 far = float2(0.5 * aspect, 0.5) + abs(float2((w0.y - 0.5) * aspect, w0.z - 0.5));
            t = length(q) / max(length(far), 1e-6);
        } else {
            // A clock hand from the start angle, clockwise on the canvas.
            t = fract((ollin_angle(q) - w0.w) / 6.283185307);
        }
    } else if (w0.x < 3.5) {
        // Cells in reading order, each one slot.
        float2 dims = max(w0.yz, float2(1.0));
        float2 g = uv * dims;
        float2 cell = clamp(floor(g), float2(0.0), dims - 1.0);
        local = (g - cell) * 2.0 - 1.0;
        slot = cell.y * dims.x + cell.x;
        slots = dims.x * dims.y;
        parity = fmod(cell.x + cell.y, 2.0);
        t = (slot + 0.5) / slots;
        isCells = true;
    } else {
        // Smooth noise, its middle stretched so the dissolve spends its time
        // evenly rather than all at once around one half.
        float n = ollin_fbm(p / max(w0.y, 1e-3) + float2(w0.z, w0.z * 0.61));
        t = (n - 0.5) * 2.4 + 0.5;
    }
    t = clamp(t, 0.0, 1.0);
    if (w1.x > 0.5) { t = abs(2.0 * t - 1.0); }
    if (w1.y > 0.5) {
        float x = t * w1.y;
        t = x - min(floor(x), w1.y - 1.0);
    }
    if (w1.z > 0.5) {
        float b = min(floor(t * w1.z), w1.z - 1.0);
        slot = b;
        slots = w1.z;
        parity = fmod(b, 2.0);
        t = (b + 0.5) / w1.z;
        isCells = false;
    }
    if (w1.w > 0.5 && slot >= 0.0) {
        slot = perm.read(uint2(uint(slot), 0u)).x;
        t = (slot + 0.5) / slots;
    }
    if (w2.x > 0.5 && slot >= 0.0) { t = 0.5 * (parity + t); }
    if (w2.y > 0.5 && isCells) { t = 0.5 * t + 0.25 * (abs(local.x) + abs(local.y)); }
    if (w2.z > 0.5) { t = 1.0 - t; }
    return t;
}

// How far a pixel at order `t` has turned over at `progress`: a smoothstep
// across a front `feather` wide, centered on the progress, which is 0 for every
// pixel at progress 0 and 1 for every pixel at progress 1.
static inline float ollin_wipe_amount(float t, float progress, float feather) {
    float f = max(feather, 1e-4);
    return smoothstep(0.0, 1.0, (progress * (1.0 + f) - t) / f);
}

// wipe: reveal the layer in an order. params[0...2] the order's rows,
// params[3] = (progress, feather, -, -); texture(1) the permutation strip. Only
// coverage changes, and the two ends are exact: nothing at 0, the layer at 1.
fragment float4 ollin_fx_wipe(PresentOut in [[stage_in]],
                              texture2d<float> src [[texture(0)]],
                              texture2d<float> perm [[texture(1)]],
                              sampler samp [[sampler(0)]],
                              constant float4 *params [[buffer(0)]]) {
    float4 c = src.sample(samp, in.uv);
    float progress = params[3].x;
    if (progress >= 1.0) { return c; }
    if (progress <= 0.0) { return float4(0.0); }
    float t = ollin_wipe_order(in.uv, params[0], params[1], params[2], perm);
    return c * ollin_wipe_amount(t, progress, params[3].y);
}

// MARK: - Copies of a layer
//
// repeated: copies of the layer, each sampled through the inverse of its own
// place, turn, and size, tinted by its opacity and hue turn, and composited
// back to front in premultiplied light so the first copy is on top. The copies
// come from a strip the CPU writes, two texels each, front first: (center x,
// center y, turn, scale) in layer fractions and radians, and (opacity, hue turn
// in OKLCH radians, -, -). params[0] = (count, aspect, -, -). A copy shrunk
// below about two thirds takes four samples, so fine detail does not alias.
fragment float4 ollin_fx_repeated(PresentOut in [[stage_in]],
                                  texture2d<float> src [[texture(0)]],
                                  texture2d<float> strip [[texture(1)]],
                                  sampler samp [[sampler(0)]],
                                  constant float4 *params [[buffer(0)]]) {
    int count = int(params[0].x + 0.5);
    float aspect = max(params[0].y, 1e-6);
    float2 texel = 1.0 / float2(src.get_width(), src.get_height());
    float4 acc = float4(0.0);
    for (int i = count - 1; i >= 0; i--) {
        float4 place = strip.read(uint2(uint(2 * i), 0u));
        float4 look = strip.read(uint2(uint(2 * i + 1), 0u));
        float s = place.w;
        if (s <= 1e-6 || look.x <= 0.0) { continue; }
        float cs = cos(place.z);
        float sn = sin(place.z);
        int taps = s < 0.66 ? 4 : 1;
        float4 c = float4(0.0);
        for (int k = 0; k < taps; k++) {
            // A rotated grid of four sample points a quarter pixel from the middle.
            float2 jit = taps == 1 ? float2(0.0)
                : float2(k == 0 ? 0.125 : (k == 1 ? -0.375 : (k == 2 ? 0.375 : -0.125)),
                         k == 0 ? 0.375 : (k == 1 ? 0.125 : (k == 2 ? -0.125 : -0.375))) * texel;
            float2 uv0 = in.uv + jit;
            float2 d = float2((uv0.x - place.x) * aspect, uv0.y - place.y);
            float2 r = float2(cs * d.x + sn * d.y, -sn * d.x + cs * d.y) / s;
            float2 uv = float2(r.x / aspect + 0.5, r.y + 0.5);
            if (uv.x >= 0.0 && uv.y >= 0.0 && uv.x <= 1.0 && uv.y <= 1.0) {
                c += src.sample(samp, uv, level(0.0));
            }
        }
        c /= float(taps);
        if (c.a <= 0.0) { continue; }
        if (look.y != 0.0) {
            float3 lab = linearToOklab(max(ollin_unpremul(c), 0.0));
            float ch = cos(look.y);
            float sh = sin(look.y);
            lab.yz = float2(ch * lab.y - sh * lab.z, sh * lab.y + ch * lab.z);
            c = ollin_premul(max(oklabToLinear(lab), 0.0), c.a);
        }
        c *= look.x;
        acc = c + acc * (1.0 - c.a);
    }
    return acc;
}

// MARK: - Edge glow
//
// A band of light on the layer's edge with spots of each color racing around
// it. The band is read from the measured field (signed pixels, positive
// outside): a Gaussian of the distance over the width outside and a third of it
// inside. The spots are placed by the pixel's angle around a center, one ring
// of them per color, alternate colors running opposite ways; each color's light
// is folded in on its own in linear light, what piles past full brightness is
// turned toward white by the bloom, and the sum is screened over the layer as
// emitted light. params[0] = (width, colors, spots, spot size in turns),
// params[1] = (pulse, bloom, phase, aspect), params[2] = (center x, y, -, -),
// params[3...] = the colors (linear rgb, strength in alpha).

// A double beat once a unit of phase, rising from 0 between beats.
static inline float ollin_glow_beat(float phase) {
    float f = fract(phase);
    float a = (f - 0.08) / 0.035;
    float b = (f - 0.26) / 0.045;
    return exp(-a * a) + 0.6 * exp(-b * b);
}

fragment float4 ollin_fx_edge_glow(PresentOut in [[stage_in]],
                                   texture2d<float> src [[texture(0)]],
                                   texture2d<float> field [[texture(1)]],
                                   constant float4 *params [[buffer(0)]]) {
    uint2 px = uint2(in.position.xy);
    float4 c = src.read(px);
    float width = params[0].x;
    int colors = int(params[0].y + 0.5);
    if (width <= 0.0 || colors <= 0) { return c; }
    int spots = int(params[0].z + 0.5);
    float spotSize = max(params[0].w, 1e-3);
    float pulse = params[1].x;
    float bloom = params[1].y;
    float phase = params[1].z;
    float aspect = max(params[1].w, 1e-6);
    float d = field.read(px).r;
    float reach = d >= 0.0 ? width : width * 0.33;
    float x = d / max(reach, 1e-4);
    // Both profiles end inside the measured reach (two and a half widths), so
    // the field's cap beyond it never shows as a haze over the whole layer.
    float window = 1.0 - smoothstep(1.2, 2.4, abs(x));
    float band = exp(-2.0 * x * x) * window;
    float xs = x / 1.6;
    float spill = exp(-2.0 * xs * xs) * window;
    float2 q = float2((in.uv.x - params[2].x) * aspect, in.uv.y - params[2].y);
    float turn = ollin_angle(q) / 6.283185307;
    // Close to the center a spot a fixed share of a turn long is only a few
    // pixels across, so an edge passing near it would show a sharp spike; within
    // a few band widths the spots blend into their average around the ring.
    float widthHeights = width / float(src.get_height());
    float spread = smoothstep(widthHeights, widthHeights * 4.0, length(q));
    float spotMean = float(spots) * spotSize * 2.5066283;
    float beat = 1.0 + pulse * (ollin_glow_beat(phase) - 0.35);
    float3 mean = float3(0.0);
    float3 light = float3(0.0);
    for (int j = 0; j < colors; j++) {
        float4 col = params[3 + j];
        float3 paint = col.rgb * col.a;
        mean += paint;
        float way = (j % 2 == 0) ? 1.0 : -1.0;
        float speed = 0.25 * (1.0 + 0.15 * float(j));
        float offset = float(j) / float(colors * max(spots, 1));
        float lit = 0.0;
        for (int k = 0; k < spots; k++) {
            float a = turn - (float(k) / float(spots) + offset + way * speed * phase);
            a = a - floor(a + 0.5);
            float g = a / spotSize;
            lit += exp(-0.5 * g * g);
        }
        lit = mix(spotMean, lit, spread);
        light += paint * (1.4 * lit * spill);
    }
    light += mean / float(colors) * (0.35 * band);
    light *= beat;
    float peak = max(light.r, max(light.g, light.b));
    light = mix(light, float3(peak), bloom * smoothstep(0.7, 2.0, peak));
    light = clamp(light, 0.0, 1.0);
    float glow = max(light.r, max(light.g, light.b));
    return float4(c.rgb + light * max(1.0 - c.rgb, 0.0), c.a + glow * (1.0 - c.a));
}
