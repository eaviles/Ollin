// Ollin shader library (combine filters: the two-input effects, the screen-space
// depth ops (depth of field, SSAO, SSR), and the deferred ray-traced reflection
// passes), concatenated after ShaderEffects (whose PresentOut fullscreen-triangle
// vertex it reuses; the deferred trace also calls Shader3D's shared hit shade)
// and compiled as one library, not on its own. See MetalRenderer.loadLibrary.

// What this segment builds on. The resolver reads each one in ahead of this file
// and only once, so the segment list itself carries no order (see ShaderIncludes).
#include "ShaderEffects.metal"
#include "Shader3D.metal"

// MARK: - Combine filters (two inputs: a base layer modulated by an aux layer)
//
// Where the single-input filters above read texture(0) and write a new layer,
// these read two — the base at texture(0) and an auxiliary layer at texture(1) —
// the multi-input shape that covers masking, displacement, and cross-dissolve. The
// aux is sampled by the same normalized uv, so it can render at a different scale.
// All stay premultiplied-linear in and out, like the rest of the chain.

// A map texel as the numbers a sketch wrote, 0 to 1: what the two-input ops below
// read where the aux is a gray or a vector and not a picture. Its alpha is left to
// the caller, as the weight of whatever the numbers ask for.
static inline float3 ollin_map_written(float4 m) {
    return saturate(ollin_as_written(ollin_unpremul(m)));
}

// mask: keep the base where the aux reads bright (luminance) or opaque (alpha),
// fading to transparent elsewhere. params[0].x selects the channel (0 = luminance,
// 1 = alpha), .y inverts. The base is premultiplied, so scaling the whole texel by
// the mask value keeps it premultiplied (rgb and a fade together).
fragment float4 ollin_fx_mask(PresentOut in [[stage_in]],
                              texture2d<float> base [[texture(0)]],
                              texture2d<float> msk [[texture(1)]],
                              sampler samp [[sampler(0)]],
                              constant float4 *params [[buffer(0)]]) {
    float4 b = base.sample(samp, in.uv);
    float4 m = msk.sample(samp, in.uv);
    // Luminance is the gray as written under its coverage, so `Color(white: 0.5)`
    // keeps half, a transparent texel masks out, and a soft white mark is its own
    // alpha; alpha reads the matte straight.
    float k = (params[0].x < 0.5)
        ? saturate(ollin_as_written(float3(ollin_luma(ollin_unpremul(m)))).x) * m.a
        : m.a;
    if (params[0].y > 0.5) k = 1.0 - k;
    return b * clamp(k, 0.0, 1.0);
}

// How far a map's red and green sit from mid-gray, -1 to 1, weighted by the map's
// alpha: the vector `displace` shifts by and the line integral convolution walks
// along. The numbers are the ones written, so `Color(white: 0.5)` is no vector, and
// so is a texel nothing was drawn into; a soft-edged mark on a clear layer fades
// out with its alpha. A layer cannot hold 0.5 as written exactly (a half float
// lands a step under it, an 8-bit picture has 127 and 128 on either side), so a
// vector shorter than one 8-bit step counts as none. A longer one is shortened by
// that step, which keeps the push continuous, and stretched so a full push along
// an axis is still 1; its direction is untouched.
static inline float2 ollin_map_vector(float4 m) {
    const float still = 1.0 / 255.0;
    float2 d = ollin_map_written(m).rg - 0.5;
    float len = length(d);
    if (len <= still) return float2(0.0);
    return d * ((len - still) / (len * (0.5 - still))) * m.a;
}

// displace: offset the base's sample by the aux read as a vector field: red and
// green as written, from -amount at 0 to amount at 1 with mid-gray no shift, under
// the map's alpha (see ollin_map_vector). params[0].x is the max shift as a
// fraction of the layer's height along both axes, and .y the layer's width over
// its height. The classic displacement map: draw it over mid-gray, or on a clear
// layer, for ripples, smearing, and refraction.
fragment float4 ollin_fx_displace(PresentOut in [[stage_in]],
                                  texture2d<float> base [[texture(0)]],
                                  texture2d<float> map [[texture(1)]],
                                  sampler samp [[sampler(0)]],
                                  constant float4 *params [[buffer(0)]]) {
    float2 off = ollin_map_vector(map.sample(samp, in.uv)) * params[0].x / float2(params[0].y, 1.0);
    return base.sample(samp, clamp(in.uv + off, 0.0, 1.0));
}

// The unit direction of a line-integral-convolution field at `uv`, or zero where
// the field is still, by the encoding in `mode`: 0 reads red/green as a vector
// around mid-gray (the displace reading, ollin_map_vector), 1 reads the written
// brightness as an angle of `turns` turns, 2 runs along the contour, across the
// brightness gradient by central differences (a contour is the same line whichever
// way the brightness is counted). The angle is not held to the range black to white:
// a field of signed values (a noise about zero) turns the other way below zero and
// stays smooth through it, which the mirrored curve keeps. Directions are in texel
// space, so a step along one is
// scaled by the texel size per axis. The level is named because the walk that
// calls this breaks per pixel.
static inline float2 ollin_lic_direction(texture2d<float> map, sampler samp, float2 uv,
                                         float2 t, float mode, float turns) {
    if (mode < 0.5) {
        float2 v = ollin_map_vector(map.sample(samp, uv, level(0.0)));
        float len = length(v);
        return len > 0.01 ? v / len : float2(0.0);
    }
    if (mode < 1.5) {
        float l = ollin_as_written(float3(ollin_luma(ollin_unpremul(map.sample(samp, uv, level(0.0)))))).x;
        float a = l * turns * 6.283185307;
        return float2(cos(a), sin(a));
    }
    float gx = ollin_luma(ollin_unpremul(map.sample(samp, uv + float2(t.x, 0.0), level(0.0))))
             - ollin_luma(ollin_unpremul(map.sample(samp, uv - float2(t.x, 0.0), level(0.0))));
    float gy = ollin_luma(ollin_unpremul(map.sample(samp, uv + float2(0.0, t.y), level(0.0))))
             - ollin_luma(ollin_unpremul(map.sample(samp, uv - float2(0.0, t.y), level(0.0))));
    float2 g = float2(gx, gy);
    float len = length(g);
    return len > 1e-5 ? float2(-g.y, g.x) / len : float2(0.0);
}

// Line integral convolution: each pixel becomes the box average of the base along
// the streamline through it, walked forward and back from the pixel by Euler
// steps of params[0].w texels, params[0].z steps each way (params[0].xy is the
// texel size; params[1] is the field encoding and its turns, see
// ollin_lic_direction). A walk stops where the field is zero or at the layer's
// edge, and the average is over the samples it reached, so a still field returns
// the base unchanged and the edge is not smeared with the clamp texel. Where the
// field turns back on itself between two steps (the contour reading of a line
// field has no fixed sign) the walk keeps its heading, the usual fix for an
// unoriented field.
fragment float4 ollin_fx_lic(PresentOut in [[stage_in]],
                             texture2d<float> base [[texture(0)]],
                             texture2d<float> map [[texture(1)]],
                             sampler samp [[sampler(0)]],
                             constant float4 *params [[buffer(0)]]) {
    float2 t = params[0].xy;
    int steps = int(params[0].z);
    float2 stepUV = params[0].w * t;
    float mode = params[1].x, turns = params[1].y;
    float4 sum = base.sample(samp, in.uv, level(0.0));
    float count = 1.0;
    for (int way = -1; way <= 1; way += 2) {
        float2 p = in.uv;
        float2 heading = float2(0.0);
        for (int i = 0; i < steps; i += 1) {
            float2 d = ollin_lic_direction(map, samp, p, t, mode, turns);
            if (dot(d, d) == 0.0) { break; }
            if (dot(d, heading) < 0.0) { d = -d; }
            p += d * stepUV * float(way);
            if (any(p < 0.0) || any(p > 1.0)) { break; }
            sum += base.sample(samp, p, level(0.0));
            count += 1.0;
            heading = d;
        }
    }
    return sum / count;
}

// mix: cross-dissolve the base toward the aux by params[0].x. A premultiplied lerp
// is a valid cross-dissolve (both rgb and a interpolate), the transition workhorse.
fragment float4 ollin_fx_mix(PresentOut in [[stage_in]],
                             texture2d<float> base [[texture(0)]],
                             texture2d<float> other [[texture(1)]],
                             sampler samp [[sampler(0)]],
                             constant float4 *params [[buffer(0)]]) {
    return mix(base.sample(samp, in.uv), other.sample(samp, in.uv), params[0].x);
}

// paint mix: blend the base toward the aux the way scattering paints blend
// (params[0].x: amount; the spectral tap block, documented above
// ollin_spectral_matrix, at offset 1). Per pixel both colors become
// reflectance spectra on the tap grid, their Kubelka-Munk absorption ratios
// mix by amount gated by the aux's coverage, and the mixed reflectance
// converts back through the taps' own inverse, so equal inputs and an empty
// aux are identities and yellow over blue meets in green. Colors clamp to the
// reflectance range 0...1 (paint is a surface, not a light), and the output
// coverage is the plain union of the two layers'.
fragment float4 ollin_fx_paint_mix(PresentOut in [[stage_in]],
                                   texture2d<float> base [[texture(0)]],
                                   texture2d<float> other [[texture(1)]],
                                   sampler samp [[sampler(0)]],
                                   constant float4 *params [[buffer(0)]]) {
    float amount = params[0].x;
    int taps = int(params[1].x + 0.5);
    constant float4 *basis = params + 2;
    constant float4 *weight = basis + taps;
    float3x3 rgbFromXYZ = ollin_spectral_matrix(weight + taps);

    float4 sBase = base.sample(samp, in.uv);
    float4 sAux = other.sample(samp, in.uv);
    float t = amount * sAux.a;
    if (t <= 1e-4) return sBase;
    float3 cBase = clamp(ollin_unpremul(sBase), 0.0, 1.0);
    float3 cAux = clamp(ollin_unpremul(sAux), 0.0, 1.0);
    if (sBase.a <= 1e-4) cBase = cAux;   // paint over nothing is just the paint

    float3 xyz = float3(0.0);
    for (int i = 0; i < taps; ++i) {
        float rBase = clamp(dot(cBase, basis[i].xyz), 1e-4, 0.9999);
        float rAux = clamp(dot(cAux, basis[i].xyz), 1e-4, 0.9999);
        float kBase = (1.0 - rBase) * (1.0 - rBase) / (2.0 * rBase);
        float kAux = (1.0 - rAux) * (1.0 - rAux) / (2.0 * rAux);
        float k = mix(kBase, kAux, t);
        float mixed = 1.0 + k - sqrt(k * k + 2.0 * k);
        xyz += weight[i].xyz * mixed;
    }
    float3 rgb = max(rgbFromXYZ * xyz, 0.0);
    float aOut = sBase.a + sAux.a * (1.0 - sBase.a);
    return ollin_premul(rgb, aOut);
}

// MARK: - Convolution pyramid
//
// Spread a handful of known values smoothly across a whole layer, in one pass
// down the sizes and one back up.
//
// The field wanted here is the one a soap film makes: away from the values it is
// held to, every point is the average of its neighbors. Settling that by
// repeated averaging is honest but slow, because one pass moves a value one
// texel and the picture is a thousand texels wide. It is also the wrong shape of
// answer to chase iteratively: the field is a *convolution* of the constraints
// with one very wide kernel, and a pyramid of tiny kernels can stand in for a
// wide one at a fraction of the cost.
//
// So: filter and halve the size until the layer is a texel, then walk back up,
// each level adding its own filtered detail to the level below it upsampled.
// Three small kernels do the work: h1 across the halving steps, g at each
// level, and h2 weighting what comes up from below. Their weights are what
// make the result approximate the field wanted rather than a blur. They arrive
// as parameters, so one set of passes serves any field this scheme can fit.
//
// Constraints arrive premultiplied (value x weight, weight) and both parts pass
// through together, so dividing at the end turns a sparse set of held values
// into a field defined everywhere. That division is the whole reason a rim one
// texel thick can decide a picture a thousand texels wide.
//
// h1 and g are symmetric, so params carry half of each:
// params[0] = (h1 outer, h1 inner, h1 center, h2), params[1].xy = (g outer, g center).

static inline float ollin_cp_h1(int i, constant float4 *params) {
    int k = abs(i);
    return k == 2 ? params[0].x : (k == 1 ? params[0].y : params[0].z);
}
static inline float ollin_cp_g(int i, constant float4 *params) {
    return i == 0 ? params[1].y : params[1].x;
}
static inline bool ollin_cp_inside(int2 p, int2 size) {
    return p.x >= 0 && p.y >= 0 && p.x < size.x && p.y < size.y;
}

// Down one level: filter with h1 and keep every other sample. A tap that falls
// off the level is dropped rather than clamped, so the edge of the layer reads as
// an edge instead of smearing its border inward.
fragment float4 ollin_cp_analyze(PresentOut in [[stage_in]],
                                 texture2d<float> src [[texture(0)]],
                                 sampler samp [[sampler(0)]],
                                 constant float4 *params [[buffer(0)]]) {
    int2 dst = int2(in.position.xy);
    int2 size = int2(src.get_width(), src.get_height());
    float4 acc = float4(0.0);
    for (int dy = -2; dy <= 2; ++dy) {
        for (int dx = -2; dx <= 2; ++dx) {
            int2 p = dst * 2 + int2(dx, dy);
            if (!ollin_cp_inside(p, size)) { continue; }
            acc += ollin_cp_h1(dx, params) * ollin_cp_h1(dy, params) * src.read(uint2(p));
        }
    }
    return acc;
}

// The top of the pyramid, where there is nothing coarser to add: g alone.
fragment float4 ollin_cp_top(PresentOut in [[stage_in]],
                             texture2d<float> src [[texture(0)]],
                             sampler samp [[sampler(0)]],
                             constant float4 *params [[buffer(0)]]) {
    int2 dst = int2(in.position.xy);
    int2 size = int2(src.get_width(), src.get_height());
    float4 acc = float4(0.0);
    for (int dy = -1; dy <= 1; ++dy) {
        for (int dx = -1; dx <= 1; ++dx) {
            int2 p = dst + int2(dx, dy);
            if (!ollin_cp_inside(p, size)) { continue; }
            acc += ollin_cp_g(dx, params) * ollin_cp_g(dy, params) * src.read(uint2(p));
        }
    }
    return acc;
}

// Up one level: this level's own analysis filtered with g, plus what the level
// below carries, upsampled and filtered with h1 at a weight of h2. Upsampling is
// the textbook insert-zeros form, so a tap on an odd coordinate contributes
// nothing and is skipped rather than sampled.
fragment float4 ollin_cp_synthesize(PresentOut in [[stage_in]],
                                    texture2d<float> fine [[texture(0)]],
                                    texture2d<float> coarse [[texture(1)]],
                                    sampler samp [[sampler(0)]],
                                    constant float4 *params [[buffer(0)]]) {
    int2 dst = int2(in.position.xy);
    int2 fineSize = int2(fine.get_width(), fine.get_height());
    int2 coarseSize = int2(coarse.get_width(), coarse.get_height());
    float4 acc = float4(0.0);
    for (int dy = -1; dy <= 1; ++dy) {
        for (int dx = -1; dx <= 1; ++dx) {
            int2 p = dst + int2(dx, dy);
            if (!ollin_cp_inside(p, fineSize)) { continue; }
            acc += ollin_cp_g(dx, params) * ollin_cp_g(dy, params) * fine.read(uint2(p));
        }
    }
    float h2 = params[0].w;
    for (int dy = -2; dy <= 2; ++dy) {
        for (int dx = -2; dx <= 2; ++dx) {
            int2 p = dst + int2(dx, dy);
            if ((p.x & 1) != 0 || (p.y & 1) != 0) { continue; }
            // An arithmetic shift floors, which a divide would not do for the
            // negative coordinates just off the top-left corner.
            int2 q = p >> 1;
            if (!ollin_cp_inside(q, coarseSize)) { continue; }
            acc += h2 * ollin_cp_h1(dx, params) * ollin_cp_h1(dy, params) * coarse.read(uint2(q));
        }
    }
    return acc;
}

// Divide the spread values by the spread weight: the step that turns constraints
// held here and there into a field with a value everywhere. Where no constraint
// reached at all, there is nothing to say, so it stays empty.
//
// The floor has to sit at the bottom of what a float can hold, not at some
// comfortable small number. The kernels are unnormalized, so the weight climbs by
// about seven per level going down and falls by about twenty going up, and deep
// inside a large region it lands somewhere around a millionth while carrying a
// perfectly good answer. A floor of 1e-6 cuts exactly there: the middle of a wide
// patch comes back with no correction at all, which reads as a speckled blob of
// the raw patch color sitting in the one place the result should be smoothest.
// Written as a rejected comparison so a NaN falls out here too, rather than
// downstream.
fragment float4 ollin_cp_normalize(PresentOut in [[stage_in]],
                                   texture2d<float> src [[texture(0)]],
                                   sampler samp [[sampler(0)]],
                                   constant float4 *params [[buffer(0)]]) {
    float4 c = src.sample(samp, in.uv, level(0.0));
    if (!(c.a > 1e-30)) { return float4(0.0); }
    return float4(c.rgb / c.a, 1.0);
}

// MARK: - Seamless clone (gradient-domain compositing)
//
// Paste one layer into another so the join disappears. The patch keeps its own
// detail and takes the surrounding layer's color and brightness, which is what
// makes a cut-out stop reading as a cut-out.
//
// The rule is the same one the diffusion filter obeys, applied to a difference
// rather than to color. Let T be the layer underneath, S the patch, and W the
// region the patch covers. Ask for a field u that is the average of its four
// neighbors everywhere inside W and equals T - S around the rim of W, then hand
// back S + u. On the rim that is S + (T - S) = T, so the result meets the layer
// underneath exactly, and inside it is the patch plus the smoothest correction
// that reaches that rim. Nothing sharpens, nothing shifts: only the low, slow
// part of the patch's color is replaced.
//
// The rim is where the boundary values are read, and the solve between them is
// the shared Laplace ladder the diffusion filter already runs, so these two
// passes are all this effect adds: one to read the rim, one to put the answer
// back.

// The rim of the patch as boundary values for the solve, in the premultiplied
// (value x weight, weight) form the ladder averages. A texel counts as boundary
// when the patch covers it and at least one of its four neighbors is uncovered
// or off the layer, which is a closed one-texel ring around every covered
// region. Everywhere else writes nothing and is left to relax.
//
// Off the layer counts as uncovered on purpose: a patch running off the edge
// then still meets the layer underneath along the cut, instead of being left
// with no condition there and drifting.
//
// params[0].xy = texel size, .z = the alpha a texel needs to count as covered.
fragment float4 ollin_fx_clone_boundary(PresentOut in [[stage_in]],
                                        texture2d<float> base [[texture(0)]],
                                        texture2d<float> patch [[texture(1)]],
                                        sampler samp [[sampler(0)]],
                                        constant float4 *params [[buffer(0)]]) {
    float2 texel = params[0].xy;
    float threshold = params[0].z;

    float4 p = patch.sample(samp, in.uv, level(0.0));
    if (p.a < threshold) { return float4(0.0); }

    // Named level throughout: a fragment may sample past a branch its neighbors
    // in the quad did not take, and a derived level would be undefined there.
    float2 neighbors[4] = { float2(-texel.x, 0.0), float2(texel.x, 0.0),
                           float2(0.0, -texel.y), float2(0.0, texel.y) };
    bool rim = false;
    for (int i = 0; i < 4; ++i) {
        float2 uv = in.uv + neighbors[i];
        bool off = uv.x < 0.0 || uv.x > 1.0 || uv.y < 0.0 || uv.y > 1.0;
        rim = rim || off || patch.sample(samp, uv, level(0.0)).a < threshold;
    }
    if (!rim) { return float4(0.0); }

    float3 target = ollin_unpremul(base.sample(samp, in.uv, level(0.0)));
    float3 source = ollin_unpremul(p);
    // Weight 1: a boundary value is held outright, however faint the patch's own
    // coverage. The value itself is a signed difference, which the linear-float
    // intermediates carry and the ladder's premultiplied averaging preserves.
    return float4(target - source, 1.0);
}

// Put the solved field back: the patch plus the correction, over the layer
// underneath, weighted by the patch's own coverage so an anti-aliased rim reads
// as the soft edge it is. At `amount` 0 the correction is dropped entirely and
// the patch lands as a plain paste, which is the honest before picture.
//
// params[0].x = amount, .y = the covered-alpha threshold.
fragment float4 ollin_fx_seamless_clone(PresentOut in [[stage_in]],
                                        texture2d<float> base [[texture(0)]],
                                        texture2d<float> patch [[texture(1)]],
                                        texture2d<float> membrane [[texture(2)]],
                                        sampler samp [[sampler(0)]],
                                        constant float4 *params [[buffer(0)]]) {
    float amount = params[0].x;
    float4 b = base.sample(samp, in.uv);
    float4 p = patch.sample(samp, in.uv);
    float coverage = clamp(p.a, 0.0, 1.0);
    if (coverage <= 0.0) { return b; }

    float3 target = ollin_unpremul(b);
    float3 source = ollin_unpremul(p);
    float3 correction = membrane.sample(samp, in.uv, level(0.0)).rgb;
    float3 blended = source + correction * amount;

    float3 straight = mix(target, blended, coverage);
    float alpha = max(b.a, coverage);
    return float4(straight * alpha, alpha);
}

// depth of field over a layer (`.defocus`): blur the base by the aux read as a depth
// map (luminance = depth, 0 near … 1 far). The blur is the canvas depth of field's
// own gather, below under "lens", fed by the layer prepass here and the ramp law:
// the same discs of light, the same layers by distance, the same iris; an in-focus
// region stays crisp and keeps its light, a defocused foreground covers what is
// behind it by the share a lens gives, and a highlight opens into an even disc of
// the opening's shape. Premultiplied-linear in and out.
//
// Depth is read perceptually (linearToSrgb of luminance), matching the depth-feed
// read on the depth-composite path — so the gray a sketch draws is the depth it means.
//
// CoC(d): zero inside focus ± range, then growing with the distance from the band's
// edge to reach maxBlur at the map's ends, 0 in front and 1 behind (a scene's near and
// far planes). Growing to maxBlur one further `range` out, the earlier law, gave every
// depth past a narrow band the same blur, a masked blur rather than a lens.
static inline float ollin_dof_coc(float depth, float focus, float range, float maxBlur) {
    float lo = focus - range, hi = focus + range;
    if (depth < lo) return maxBlur * saturate((lo - depth) / max(lo, 1e-4));
    if (depth > hi) return maxBlur * saturate((depth - hi) / max(1.0 - hi, 1e-4));
    return 0.0;
}
static inline float ollin_dof_depth(float4 texel) { return linearToSrgb(float3(ollin_luma(texel.rgb))).x; }

// anaglyph: the layer as a red-and-cyan stereo print. The red channel is read
// from a copy of the layer shifted one way and the green and blue from a copy
// shifted the other, by half a parallax each; a transparent pixel counts as
// white paper under each copy, so a dark mark on nothing prints as a cyan copy
// and a red copy that meet in a fused dark, and a photograph as the classic
// doubled print. params[0]: the separation in layer pixels, the depth flag, the
// focus depth, and the amount; params[1]: the layer's width and height. With
// the flag up the second texture is read as a depth map (luminance, 0 near to 1
// far, the reading `.defocus` makes) and the parallax is the separation times
// the depth off the focus, so a nearer pixel shifts one way and a farther one
// the other; with the flag down the parallax is the separation itself and the
// second texture is never read. A positive parallax moves the red copy left and
// the cyan copy right, the pair that reads as behind the page. A separation or
// an amount of zero returns the layer untouched.
fragment float4 ollin_fx_anaglyph(PresentOut in [[stage_in]],
                                  texture2d<float> src [[texture(0)]],
                                  texture2d<float> depthMap [[texture(1)]],
                                  sampler samp [[sampler(0)]],
                                  constant float4 *params [[buffer(0)]]) {
    float separation = params[0].x, byDepth = params[0].y;
    float focus = params[0].z, amount = params[0].w;
    float2 size = float2(max(params[1].x, 1.0), max(params[1].y, 1.0));
    float4 s = src.sample(samp, in.uv);
    if (separation <= 0.0 || amount <= 0.0) return s;   // zero is an exact identity
    float parallax = separation;
    if (byDepth > 0.5) parallax = separation * (ollin_dof_depth(depthMap.sample(samp, in.uv)) - focus);
    float2 off = float2(parallax * 0.5 / size.x, 0.0);
    float4 left = src.sample(samp, clamp(in.uv + off, 0.0, 1.0), level(0.0));
    float4 right = src.sample(samp, clamp(in.uv - off, 0.0, 1.0), level(0.0));
    float3 lc = mix(float3(1.0), ollin_unpremul(left), left.a);
    float3 rc = mix(float3(1.0), ollin_unpremul(right), right.a);
    float a = max(left.a, right.a);
    float4 print = ollin_premul(float3(lc.r, rc.g, rc.b), a);
    return mix(s, print, amount);
}

// The layer prepass for `.defocus`: the aux depth map (luminance, 0 near to 1 far)
// reduced to what the shared gather below reads, (blur, depth, blur in front of the
// focus, 1), the canvas prepass's own layout. A drawn map's silhouette is an
// anti-aliased band of in-between depth, which the canvas depth, resolved to the
// nearest surface in each pixel, never has. So a pixel whose depth lies between the
// nearest and the farthest within two pixels of it (a rim, never a surface's own
// interior) takes the nearest, which joins the band to the nearer side as the canvas
// resolve does. Left in, the band flung the color under it across its own in-between
// blur (a hard-edged halo around a sharp object), and where it crossed the focus it
// stayed sharp as a one-pixel ring around a defocused mark; dilating every pixel's
// blur to its neighborhood's instead, the earlier answer, consumed a thin line in
// focus along with the ring (a 1.2 px bar kept 4% of its light).
// params[1] = (focus, range, maxBlur, k), params[2].xy = texel.
fragment float4 ollin_fx_lens_dof_layer_prepass(PresentOut in [[stage_in]],
                                                texture2d<float> depthMap [[texture(0)]],
                                                sampler samp [[sampler(0)]],
                                                constant float4 *params [[buffer(0)]]) {
    float focus = params[1].x, range = params[1].y, maxBlur = params[1].z;
    float2 texel = params[2].xy;
    constexpr sampler whole(filter::nearest, address::clamp_to_edge);
    float own = ollin_dof_depth(depthMap.sample(whole, in.uv));
    float nearest = own, farthest = own;
    for (int y = -2; y <= 2; y++) {
        for (int x = -2; x <= 2; x++) {
            float2 uv = clamp(in.uv + float2(float(x), float(y)) * texel, 0.0, 1.0);
            float d = ollin_dof_depth(depthMap.sample(whole, uv));
            nearest = min(nearest, d);
            farthest = max(farthest, d);
        }
    }
    const float level = 1.0 / 255.0;   // one gray step: a band narrower than that is noise
    float depth = (own > nearest + level && own < farthest - level) ? nearest : own;
    float blur = ollin_dof_coc(depth, focus, range, maxBlur);
    return float4(blur, depth, depth < focus ? blur : 0.0, 1.0);
}

// The opening the light came through, as a reach in units of the round opening's own
// radius: a round iris reaches 1 in every direction. Three or more blades give a
// regular polygon of the *same area*, so changing the blade count changes the shape of
// a highlight without changing how big it reads.
//
// Away from the middle of the frame the barrel clips the opening from both sides, and
// what is left is the overlap of the opening with two discs pushed apart along the line
// to the middle. `pinch` is how far apart they are pushed, as a fraction of the radius.
// The overlap reaches `1 - pinch` along that line and `sqrt(1 - pinch^2)` across it, so
// it lies down the long way around the frame, which is the way a real one does.
//
// `angle` is the direction of the tap and `dir` is the same thing as a unit vector.
static inline float ollin_dof_aperture(float angle, float2 dir, float blades,
                                       float rotation, float2 fieldDir, float pinch) {
    float reach = 1.0;
    if (blades >= 3.0) {
        float wedge = M_PI_F / blades;                    // half of what one blade spans
        // Equal area with the round opening: n R^2 sin(2 pi / n) / 2 = pi.
        float circum = sqrt(M_PI_F / (blades * sin(wedge) * cos(wedge)));
        float a = angle - rotation;
        a -= 2.0 * wedge * floor(a / (2.0 * wedge) + 0.5);  // fold onto one blade
        reach = circum * cos(wedge) / cos(a);
    }
    if (pinch > 0.0) {
        float c = abs(dot(dir, fieldDir));
        float overlap = sqrt(max(0.0, pinch * pinch * c * c + 1.0 - pinch * pinch)) - pinch * c;
        reach = min(reach, overlap);
    }
    return reach;
}

// The area of the opening as the barrel leaves it, as a share of the round opening's.
// A bladed opening is cut at the round one's own area, so with no pinch the share is
// one. Pinched, a round opening is the overlap of two discs pushed 2 p apart,
// (2 acos p - 2 p sqrt(1 - p^2)) / pi of the whole; a bladed one is read by walking
// its rim (the area inside a rim r(a) is the integral of r^2 / 2 over the angle).
// Every density the gather and the sprite draw use divides by this area times the
// blur squared, so a point's light is the same whatever shape its disc takes.
// Divided by the round disc's area instead, a pinched disc carried only its clipped
// share of the light: outside a near disc's silhouette the veil covered by that
// share, while inside, normalized by its own weights, the disc kept its whole
// color, which drew a step at every near silhouette away from the middle of the
// frame (measured on a disc blurred by 35 px with a pinch of 0.27: 0.19 of its
// brightness across four pixels at the silhouette, the halo outside a third too
// faint; both gone with the share).
static inline float ollin_dof_opening_share(float blades, float rotation, float2 fieldDir, float pinch) {
    if (pinch <= 0.0) return 1.0;
    if (blades < 3.0) {
        return (2.0 * acos(pinch) - 2.0 * pinch * sqrt(max(0.0, 1.0 - pinch * pinch))) / M_PI_F;
    }
    const int steps = 64;
    float sum = 0.0;
    for (int i = 0; i < steps; i++) {
        float a = (float(i) + 0.5) * (2.0 * M_PI_F / float(steps));
        float r = ollin_dof_aperture(a, float2(cos(a), sin(a)), blades, rotation, fieldDir, pinch);
        sum += r * r;
    }
    return sum / float(steps);   // (1/2) sum r^2 da over pi, with da = 2 pi / steps
}

// MARK: Depth of field on the canvas, through the camera's lens
//
// `depthOfField()` blurs the finished 3D frame by its own depth the way a thin lens
// of radius R focused at s would: a point at distance d spreads over a disc of radius
// R * F * |1/s - 1/d| pixels, F being the focal length in pixels. That grows without
// bound toward the camera and approaches R * F / s far away, which is the shape a
// photograph has and a ramp in normalized depth does not. An optional band s +- range
// is held sharp, the blur then growing from the band's near or far edge by the same
// rule. Five passes: the prepass (blur sizes from the depth buffer), a tile maximum
// and its 3x3 neighbor maximum (the widest blur that can reach each tile, the widest
// in front of the focus, how far the tile's colors spread), the gather, run per pixel
// only as far as anything can reach it, so a mostly sharp frame costs little and a
// small blur keeps its taps close, and a 3x3 median over what came out blurred.
//
// params[0] = (near, far, F px, R world), params[1] = (s, range, maxBlur px, tile k),
// params[2] = (texel.xy, budget, blades).

// Distance along the view axis. The backdrop (OLLIN_DEPTH_FAR: the clear color, the
// environment, and 2D drawing with nothing 3D behind it) reads as the far plane,
// where a lens puts the sky. It has to: the gather keeps light in balance only
// when every pixel around a blurred highlight carries a real blur size, and a
// backdrop held sharp would let a far highlight keep its full brightness while
// it spreads (measured: twice its light).
static inline float ollin_lens_distance(depth2d<float> depthTex, sampler samp, float2 uv,
                                        float near, float far) {
    constexpr sampler nearest(filter::nearest, address::clamp_to_edge);
    float z = depthTex.sample(nearest, uv);   // never a blend of two surfaces' depths
    return ollin_depth_distance(z, near, far);
}

static inline float ollin_lens_coc(float d, float F, float R, float s, float range, float maxBlur) {
    if (abs(d - s) <= range) return 0.0;
    float edge = d < s ? max(s - range, 1e-4) : s + range;
    return min(R * F * abs(1.0 / edge - 1.0 / max(d, 1e-4)), maxBlur);
}

// The canvas prepass: the blur size, the distance, and the blur size again where the
// pixel stands in front of the focus (0 elsewhere), read from the canvas depth buffer
// as distance along the view axis. Unlike the layer prepass it keeps each pixel's own
// size, with no minimum over its neighbors: that filter is for a drawn depth map,
// whose silhouettes carry in-between depths, and the canvas depth is resolved to the
// nearest surface in each pixel, so it has none. Kept, it would hand a thin object
// its background's size (a near line held to the far plane's blur) and weigh the
// background beside every edge more heavily than the edge itself.
fragment float4 ollin_fx_lens_dof_prepass(PresentOut in [[stage_in]],
                                          depth2d<float> depthTex [[texture(0)]],
                                          sampler samp [[sampler(0)]],
                                          constant float4 *params [[buffer(0)]]) {
    float near = params[0].x, far = params[0].y, F = params[0].z, R = params[0].w;
    float s = params[1].x, range = params[1].y, maxBlur = params[1].z;
    float d = ollin_lens_distance(depthTex, samp, in.uv, near, far);
    float own = ollin_lens_coc(d, F, R, s, range, maxBlur);
    return float4(own, d, d < s ? own : 0.0, 1.0);
}

// For each k x k tile: the widest blur, how far its colors spread, the widest blur in
// front of the focus, and whether anything in it stands in front of the focus at all
// (blurred or not, which the third cannot say: a surface in front of the focus and
// inside the band is sharp). Two passes, a tile's rows and then the tile, so no
// fragment walks more than one side of a tile: walked whole in one fragment, a tile
// as wide as the picture (a blur cap at the picture's side) is the whole picture
// read by a single pixel, which a GPU takes for a pass that never ends. (On an M2
// at 600 by 600 one fragment walking a tile of 200 by 200 took 10 ms and the whole
// picture, by the same rate, 80; the two passes take under 1 ms at any tile size,
// measured 2026-12-12.)
//
// The spread is measured against the tile's first texel: the farthest any texel of
// the tile stands from it in any channel, doubled, which is never less than the
// largest difference between two of them and is zero exactly when the tile is one
// color. (The largest difference itself needs each channel's low and high, eight
// numbers where a pass writes four.)
//
// The rows: one texel for each tile column and each row of the picture, holding the
// row's stretch of the tile as (widest blur, farthest color, widest blur in front,
// nearest distance). params[1].w = k.
fragment float4 ollin_fx_lens_dof_tilerows(PresentOut in [[stage_in]],
                                           texture2d<float> cocMap [[texture(0)]],
                                           texture2d<float> base [[texture(1)]],
                                           constant float4 *params [[buffer(0)]]) {
    uint k = max(1u, uint(params[1].w));
    uint2 limit = uint2(cocMap.get_width(), cocMap.get_height());
    // The walk's length is the picture's and never the parameter's alone: a tile
    // past the picture walks the picture's width once. `span` is one number for the
    // whole pass, and a texel past the map's edge is skipped.
    uint span = min(k, limit.x);
    uint2 here = uint2(in.position.xy);
    uint row = min(here.y, limit.y - 1);
    uint originX = here.x * k;
    float4 first = base.read(uint2(min(originX, limit.x - 1), min((row / k) * k, limit.y - 1)));
    float widest = 0.0, widestNear = 0.0, nearest = INFINITY, farthest = 0.0;
    for (uint x = 0; x < span; x++) {
        uint2 at = uint2(originX + x, row);
        if (at.x < limit.x) {
            float4 coc = cocMap.read(at);
            widest = max(widest, coc.x);
            widestNear = max(widestNear, coc.z);
            nearest = min(nearest, coc.y);
            float4 away = abs(base.read(at) - first);
            farthest = max(farthest, max(max(away.r, away.g), max(away.b, away.a)));
        }
    }
    return float4(widest, farthest, widestNear, nearest);
}

// The tiles, from their rows: the widest of each down the tile's k rows.
// params[1].x = the focus, params[1].w = k.
fragment float4 ollin_fx_lens_dof_tilemax(PresentOut in [[stage_in]],
                                          texture2d<float> rows [[texture(0)]],
                                          constant float4 *params [[buffer(0)]]) {
    uint k = max(1u, uint(params[1].w));
    float focus = params[1].x;
    uint2 limit = uint2(rows.get_width(), rows.get_height());
    uint span = min(k, limit.y);
    uint2 here = uint2(in.position.xy);
    uint column = min(here.x, limit.x - 1);
    uint originY = here.y * k;
    float widest = 0.0, widestNear = 0.0, nearest = INFINITY, farthest = 0.0;
    for (uint y = 0; y < span; y++) {
        uint at = originY + y;
        if (at < limit.y) {
            float4 r = rows.read(uint2(column, at));
            widest = max(widest, r.x);
            farthest = max(farthest, r.y);
            widestNear = max(widestNear, r.z);
            nearest = min(nearest, r.w);
        }
    }
    return float4(widest, 2.0 * farthest, widestNear, nearest < focus ? 1.0 : 0.0);
}

// The widest of each over a tile and its eight neighbors: a blur no wider than one
// tile reaches no further than the next one.
//
// The colors' spread is the neighborhood's, not only each tile's own. A tile's spread
// says how far its colors differ inside it, so nine flat tiles of two colors (an edge
// that falls on the tiles' grid) would read as flat, and the gather would skip the
// edge. A tile with no spread is one color, so its first texel is all of it: the
// spread across the neighborhood is the largest inside any tile, or the largest
// between the tiles' first texels, whichever is more. params[0].w = k.
fragment float4 ollin_fx_lens_dof_neighbormax(PresentOut in [[stage_in]],
                                              texture2d<float> tiles [[texture(0)]],
                                              texture2d<float> base [[texture(1)]],
                                              constant float4 *params [[buffer(0)]]) {
    int k = int(params[0].w);
    int2 here = int2(in.position.xy);
    int2 limit = int2(tiles.get_width(), tiles.get_height()) - 1;
    int2 last = int2(base.get_width(), base.get_height()) - 1;
    float4 widest = float4(0.0);
    float4 low = float4(INFINITY), high = float4(-INFINITY);
    for (int y = -1; y <= 1; y++) {
        for (int x = -1; x <= 1; x++) {
            int2 tile = clamp(here + int2(x, y), int2(0), limit);
            widest = max(widest, tiles.read(uint2(tile)));
            float4 first = base.read(uint2(min(tile * k, last)));
            low = min(low, first);
            high = max(high, first);
        }
    }
    float4 across = max(high - low, 0.0);
    widest.y = max(widest.y, max(max(across.r, across.g), max(across.b, across.a)));
    return widest;
}

// The blur's slope across the frame, per axis, which the gather's Jacobian reads:
// the gentler of the two one-sided differences of the capped blur, and zero where the
// two disagree in sign (a line a pixel wide, a step between two surfaces), so a depth
// edge never stands for a surface's own slope. In pixels of blur per pixel.
fragment float4 ollin_fx_lens_dof_slope(PresentOut in [[stage_in]],
                                        texture2d<float> cocMap [[texture(0)]]) {
    int2 here = int2(in.position.xy);
    int2 limit = int2(cocMap.get_width(), cocMap.get_height()) - 1;
    float c = cocMap.read(uint2(here)).x;
    float l = cocMap.read(uint2(clamp(here - int2(1, 0), int2(0), limit))).x;
    float r = cocMap.read(uint2(clamp(here + int2(1, 0), int2(0), limit))).x;
    float u = cocMap.read(uint2(clamp(here - int2(0, 1), int2(0), limit))).x;
    float d = cocMap.read(uint2(clamp(here + int2(0, 1), int2(0), limit))).x;
    float2 forward = float2(r - c, d - c), backward = float2(c - l, c - u);
    float2 gentle = float2(abs(forward.x) < abs(backward.x) ? forward.x : backward.x,
                           abs(forward.y) < abs(backward.y) ? forward.y : backward.y);
    float2 agree = float2(forward.x * backward.x > 0.0 ? 1.0 : 0.0,
                          forward.y * backward.y > 0.0 ? 1.0 : 0.0);
    return float4(gentle * agree, 0.0, 1.0);
}

// The canvas gather, written as a scatter: every tap q is a disc of light of radius
// c_q, and it lands on this pixel with the density 1 / (pi c_q^2) wherever its disc
// covers it, times the area the tap stands for, and times the stretch of its own
// surface's image (the Jacobian below) where the blur varies across that surface. So a small, sharp highlight keeps
// its light as it opens into a disc (its light divided by the disc's area), and a
// thin line in focus keeps its own weight against a blurred background, which an
// average of the taps that reach (the layer gather above) gives away whenever the
// neighbors' blurs differ in size.
//
// Three layers, by distance against this pixel's own (within a hundredth of it is
// the same surface). What stands in front of this pixel and in front of the focus
// spreads over it: its densities add up to how much of this pixel it covers, and it
// composites over the rest by that much, so a defocused foreground turns into a
// veil with the subject showing through. Under it is this pixel's own surface. When
// that surface is itself in front of the focus it is a veil too, covering the pixel
// by its share of the disc nothing in front takes, against the holes the scene
// behind shows through within its blur, so the inside of a blurred bar composites
// the same way as the pixels beside it; otherwise it
// joins what stands behind, normalized by their densities together. Splitting at the
// focal plane alone fails twice: a subject in focus bulges a little in front of the
// plane and counts as foreground behind a blurred bar, leaving the bar nothing to show
// through, and two foregrounds at different distances mix by their densities rather
// than one hiding the other. A surface behind this pixel is hidden by it past this
// pixel's own blur, so a sharp edge keeps the background's blur from reaching across
// it (at twice, as the layer gather allows, a line in focus lost a quarter of its
// light to the dark pixels one step away).
//
// A tap's density is 1 / (pi c^2) only where its surface's blur is the same all
// around it. A lens point p sees the surface point P at this pixel shifted by its own
// blur, c_P p / R, so where c varies across a surface the map from the lens to the
// image is stretched, and the light of a point lands thinner or thicker than its own
// disc says: the exact density carries the map's Jacobian, 1 + (q - u) . grad c / c,
// with q this pixel, u the tap, and grad c the blur's slope at the tap along its own
// surface (`ollin_fx_lens_dof_slope`). On a ball in front of the focus the blur grows
// toward the ball's middle, so the slope points inward and the rim's light is
// counted thinner outside the silhouette and thicker inside, which is what the lens
// does: to a thin lens a ball is a disc at its center's depth, and without the factor
// the gather spread the ball's edge wider than that by about a pixel of cover
// (measured against the accumulation lens on the Guide's lens scene: +0.03 cover
// over 20 px outside the rim and -0.04 inside, the same in every direction; the
// ideal scatter without the factor reproduces it to the hundredth, and with it
// closes three quarters of the gap). The factor is held to 0...2 and is 1 for a tap
// whose spread this pixel clamped, since that spread is not the surface's own.
//
// The taps follow the expanding golden-angle spiral, each standing for an equal
// area, out to `reach`: as far as anything can land on this pixel from. Every tap
// reads one whole pixel, color and blur alike: a filtered read between a sharp line
// and the background behind it invents a blur size neither has and throws the line's
// color that far (measured: a glow 10 px out from a line in focus).
//
// What a blurred foreground hides is read from the hidden layer when the frame drew
// one: the scene drawn a second time keeping only what lies behind the first layer
// (`encodeHiddenLayerPass`), so a lens looking past the top of a ball at a floor
// hidden behind it finds that floor, as the lens does, rather than the backdrop
// beside the ball. The layer is known at a tap when it lies behind the tap's own
// surface; a kind drawn without the peel stands there as itself, and a frame with no
// second pass binds the frame itself, so both read as unknown and the tap stands in
// for what it hides as before. A known hidden tap lands for a pixel in front of the
// focus, under a tap in front of the pixel and under the pixel's own surface's taps,
// where the cover share decides how much of the layer shows. A pixel behind the
// focus keeps the averaged model and reads nothing of the layer: adding a hidden
// surface there dilutes a nearer one's light. The backdrop hides nothing.

// How much the scene behind a foreground counts where its own blur does not reach
// the pixel, with no hidden layer to read. Against a layered thin-lens reference (a
// blurred bar over a checker), a quarter kept the inside of the bar continuous with
// the pixels beside it: RMS error 0.035, against 0.037 at a tenth and 0.042 at full
// weight, which shows the edge.
constant float kDofRevealWeight = 0.25;
// How far the spiral moves from pixel to pixel, in tap spacings (see the gather).
constant float kDofJitter = 1.0;

// How the lens sizes a blur, signed: negative in front of the focus. The canvas pass
// follows the thin lens, lensScale * (1/s - 1/d), which is affine in the inverse of
// the distance; `.defocus` follows its ramp over a normalized depth, zero inside the
// band and growing to `maxBlur` at the map's ends, which is affine in the depth on
// either side. Either way a plane extrapolates it across the screen, which is what
// the continuity test in the gather asks of it.
struct DofLaw {
    bool ramp;            // the layer's ramp (true) or the thin lens (false)
    float focus;          // the focus, a distance or a normalized depth
    float lensScale;      // R * F, the thin lens
    float range, maxBlur; // the ramp
};
static inline float ollin_lens_signed_blur(float d, DofLaw law) {
    if (law.ramp) {
        float size = ollin_dof_coc(d, law.focus, law.range, law.maxBlur);
        return d < law.focus ? -size : size;
    }
    return law.lensScale * (1.0 / law.focus - 1.0 / max(d, 1e-4));
}
// Whether `d` stands nearer, or farther, than `own` by more than the same surface's
// own spread: a hundredth of the distance along the view axis, or a hundredth of the
// whole depth range for a normalized map, where a ratio would mean nothing near zero.
static inline bool ollin_lens_nearer(float d, float own, DofLaw law) {
    return law.ramp ? d < own - 0.01 : d < own * 0.99;
}
static inline bool ollin_lens_farther(float d, float own, DofLaw law) {
    return law.ramp ? d > own + 0.01 : d > own * 1.01;
}

static inline float4 ollin_lens_gather(float2 uv, texture2d<float> base, texture2d<float> cocMap,
                                       texture2d<float> hidden, texture2d<float> hiddenCoc,
                                       texture2d<float> slopes, texture2d<float> hiddenSlopes,
                                       bool hasHidden, float far, DofLaw law,
                                       sampler samp, float reach,
                                       float2 texel, float budget, float bladesParam,
                                       float rotation, float catsEye, bool turns) {
    const float goldenAngle = 2.399963229728653;
    float focus = law.focus;
    float blades = floor(max(0.0, bladesParam) + 0.5);
    float apertureReach = blades >= 3.0
        ? sqrt(M_PI_F / (blades * sin(M_PI_F / blades) * cos(M_PI_F / blades)))
        : 1.0;
    float rim = reach * apertureReach;
    int maxIters = int(budget * 2.0);
    // Where this pixel sits in the frame decides how hard the barrel clips its opening
    // (`catsEye`): nothing in the middle, most in the corners, short of a full pinch,
    // since an opening squeezed to a line passes no light. Zero leaves the opening
    // whole, and the canvas pass asks for none.
    float2 halfLayer = 0.5 / texel;
    float2 fromCenter = (uv - 0.5) / texel;
    float fieldLength = length(fromCenter);
    float2 fieldDir = fieldLength > 1e-4 ? fromCenter / fieldLength : float2(1.0, 0.0);
    float pinch = saturate(catsEye) * saturate(fieldLength / max(length(halfLayer), 1e-4)) * 0.9;
    bool shaped = blades >= 3.0 || pinch > 0.0;
    // An opening with an odd blade count is not its own mirror image, and it shows:
    // the light from behind the focus has crossed before it lands and the light from
    // in front of it has not, so the two highlights point opposite ways. `turns` is a
    // constant where the gather is called, true only in the fragment an odd blade
    // count is drawn through, so every other opening is built without the second
    // reading and pays nothing for it.
    bool oddBlades = turns && blades >= 3.0 && fmod(blades, 2.0) > 0.5;
    // The area of a disc of unit blur through this opening, pi for a whole one:
    // what every density below divides by, so a tap's light is the same light
    // whatever shape the barrel leaves its disc.
    float openingArea = M_PI_F * ollin_dof_opening_share(blades, rotation, fieldDir, pinch);

    constexpr sampler whole(filter::nearest, address::clamp_to_edge);
    float4 center = cocMap.sample(whole, uv);
    float ownDepth = center.y;
    float ownBlur = max(center.x, 0.5);
    // The spiral runs in one zone, or in two when a wider blur nearby sets the reach
    // well past this pixel's own: half the taps out to its own blur, where a small
    // bright source has to be found, and the rest over the ring beyond, where only a
    // wide blur in front lands. One zone spread to the far reach would hit a source
    // of a few pixels about once, and the disc it opens into would come out grainy.
    float inner = min(rim, (ownBlur + 1.0) * apertureReach);
    bool zoned = inner < rim * 0.8;
    float innerTaps = zoned ? budget * 0.5 : budget;
    float radScale = max(0.25, (zoned ? inner * inner : rim * rim) / (innerTaps * 2.0));
    float outerScale = max(0.5, (rim * rim - inner * inner) / ((budget - innerTaps + 1.0) * 2.0));
    float tapArea = 2.0 * M_PI_F * radScale;          // each tap stands for its own annulus
    float limit = zoned ? inner : rim;
    float start = 0.0;                                 // r^2 where the zone begins
    float4 here = base.sample(whole, uv);
    // This pixel's own light, over its own disc (all of it while the disc is
    // smaller than the pixel), in its own surface's layer.
    bool hereInFront = ownDepth < focus;
    // The lens's own blur before `maxBlur` caps it, signed (negative in front of the
    // focus), which is affine in the inverse of the distance: a plane extrapolates it
    // exactly across the screen, so a tap on the same plane as this pixel is told
    // from another surface by how far its blur lands from the plane's own line.
    // The line's slope is the gentler of this pixel's two one-sided differences on
    // each axis, so a pixel beside an edge takes its own surface's slope, not the jump.
    float ownSignedBlur = ollin_lens_signed_blur(ownDepth, law);
    float ownLensBlur = abs(ownSignedBlur);
    float2 blurSlope = float2(0.0);
    {
        float4 l = cocMap.sample(whole, uv - float2(texel.x, 0.0));
        float4 r = cocMap.sample(whole, uv + float2(texel.x, 0.0));
        float4 u = cocMap.sample(whole, uv - float2(0.0, texel.y));
        float4 d = cocMap.sample(whole, uv + float2(0.0, texel.y));
        float bl = ollin_lens_signed_blur(l.y, law) - ownSignedBlur;
        float br = ollin_lens_signed_blur(r.y, law) - ownSignedBlur;
        float bu = ollin_lens_signed_blur(u.y, law) - ownSignedBlur;
        float bd = ollin_lens_signed_blur(d.y, law) - ownSignedBlur;
        blurSlope = float2(abs(bl) < abs(br) ? -bl : br, abs(bu) < abs(bd) ? -bu : bd);
    }
    float hereWeight = min(1.0, 1.0 / (openingArea * ownBlur * ownBlur));
    // What a flat surface at this pixel's own blur returns through these same taps:
    // the density the surface's share is read against, so that a surface nearly in
    // focus, whose taps cover their whole-pixel footprints only in part at a
    // sub-pixel blur, still covers its own pixel whole. One on a flat field by
    // construction, whatever the tap count or the blur.
    float flat = hereWeight;
    float4 front = float4(0.0); float frontWeight = 0.0;
    float4 own = here * hereWeight; float ownWeight = hereWeight;
    float4 back = float4(0.0); float backWeight = 0.0;
    // Behind the focus, a surface nearer than this pixel (at or behind the focus
    // itself) hides what is behind it as a veil of its own: its densities add up to
    // how much of the pixel it covers, and it composites over the rest by that much.
    // Averaged with the rest by density instead, a bar a tenth as blurred as the
    // backdrop behind it kept 93% of its light.
    float4 mid = float4(0.0); float midWeight = 0.0;
    // The hidden layer's light landing behind this pixel, kept apart from the holes'
    // own until the loop is done: it joins what the holes show only when it stands in
    // front of what the holes show themselves (below). With it, the mean inverse
    // distance of each, by the weight it landed with.
    float4 hiddenBack = float4(0.0); float hiddenBackWeight = 0.0, hiddenInverse = 0.0;
    float holeInverse = 0.0, holeWeight = 0.0;
    // The stand-in a known hole would have had with no layer to read (the part of the
    // quarter weight past its own), kept aside: it fills whatever share of the holes'
    // light the layer does not, so a pixel never falls back to its own color where
    // the layer is known but is not what the holes show (a near ball behind a nearer
    // one kept a hard edge inside the nearer one's rim without it).
    float4 revealBack = float4(0.0); float revealWeight = 0.0;
    // What this pixel's own surface hides, when it is a blurred foreground and the
    // frame drew the hidden layer: the layer's own light over its own disc, in what
    // stands behind (its share of the pixel is the cover below).
    if (hasHidden && hereInFront) {
        float4 hCenter = hiddenCoc.sample(whole, uv);
        if (ollin_lens_farther(hCenter.y, ownDepth, law)) {
            float hBlur = max(hCenter.x, 0.5);
            float hw = min(1.0, 1.0 / (openingArea * hBlur * hBlur));
            hiddenBack += hidden.sample(whole, uv) * hw; hiddenBackWeight += hw;
            hiddenInverse += hw / max(hCenter.y, 1e-4);
        }
    }
    // How much of this pixel's own disc its surface takes, and how much shows what
    // stands behind it, as areas. What stands in front takes the rest and is the veil's.
    float ownCover = min(1.0, openingArea * ownBlur * ownBlur), holeCover = 0.0;
    // Distances run between pixel centers: each tap is snapped to the pixel it reads,
    // and a tap that lands on this pixel is passed over (its light is `here`). A
    // sharp neighbor then never reaches across: measured from the spiral's own
    // radius instead, a tap a fraction of a pixel out read the line beside a pixel
    // with the weight of a sharp point and took the pixel over.
    float2 size = 1.0 / texel;
    float2 hereCenter = floor(uv * size) + 0.5;
    // The whole spiral is moved by up to half a tap's spacing, by an amount that is a
    // fixed function of the pixel's position. Unmoved, the taps that find a small
    // source shift slowly from one pixel to the next and leave smooth blotches in the
    // disc it opens into; moved, they leave a grain a pixel across, which the median
    // after the gather takes out. Every export of a frame is still the same.
    float n1 = fract(52.9829189 * fract(dot(hereCenter, float2(0.06711056, 0.00583715))));
    float n2 = fract(52.9829189 * fract(dot(hereCenter + float2(47.0, 17.0), float2(0.06711056, 0.00583715))));
    float2 jitter = (float2(n1, n2) - 0.5) * sqrt(tapArea) * kDofJitter;
    // Tap j of a zone sits at the middle of its own annulus, r^2 = start + 2 s (j + 1/2),
    // so each stands for the same area right down to the center. Stepped instead, by
    // s / r at a time, the first step from a small radius overshoots and the ring of
    // neighbors one pixel out is barely sampled: measured, a thin line kept 95% of its
    // light at a step of a quarter pixel and 100% placed this way.
    int j = 0;
    for (int i = 0; i < maxIters; i++, j++) {
        float radius = sqrt(start + 2.0 * radScale * (float(j) + 0.5));
        if (radius >= limit) {
            if (limit >= rim) break;
            start = inner * inner;
            radScale = outerScale;
            tapArea = 2.0 * M_PI_F * radScale;
            limit = rim;
            j = 0;
            radius = sqrt(start + radScale);
        }
        float a = float(i) * goldenAngle;
        float2 dir = float2(cos(a), sin(a));
        float2 tapCenter = floor(hereCenter + dir * radius + jitter) + 0.5;
        float2 offset = tapCenter - hereCenter;
        if (offset.x == 0.0 && offset.y == 0.0) continue;
        float2 tapUV = clamp(tapCenter * texel, 0.0, 1.0);
        float4 s = base.sample(whole, tapUV);
        float4 tap = cocMap.sample(whole, tapUV);
        float depth = tap.y;
        float ownSpread = max(tap.x, 0.5);
        float blur = ownSpread;
        bool nearer = ollin_lens_nearer(depth, ownDepth, law);
        bool farther = ollin_lens_farther(depth, ownDepth, law);
        bool inFront = nearer && depth < focus;
        // A surface behind this pixel is hidden by it past this pixel's own blur.
        if (farther && !hereInFront) blur = min(blur, ownBlur);
        // The stretch of the tap's surface's image at this pixel (see above): 1 where
        // the blur is flat or this pixel clamped the spread. `offset` runs from this
        // pixel to the tap, so the factor's (q - u) is its negative.
        float jacobian = blur < ownSpread ? 1.0
            : clamp(1.0 - dot(offset, slopes.sample(whole, tapUV).xy) / ownSpread, 0.0, 2.0);
        // Behind a foreground, a tap at another distance is another surface only
        // when its blur lands off the line this pixel's own surface draws across the
        // screen (the slope above): a surface turning away, as a ball does at its
        // edge, changes distance fast and its blur hardly at all, and a floor running
        // toward the eye changes both fast but along its own line; counted as another
        // surface, either would show what stands behind it through its own body.
        // The blurs compared are the lens's own, before `maxBlur` caps them, which
        // would make a near bar and the backdrop behind it the same.
        bool behind = farther;
        bool nearerSurface = nearer;
        if (farther || nearer) {
            float lensBlur = ollin_lens_signed_blur(depth, law);
            float expected = ownSignedBlur + dot(blurSlope, offset);
            bool another = abs(lensBlur - expected) > max(1.0, 0.1 * ownLensBlur);
            behind = farther && another;
            inFront = inFront && another;
            nearerSurface = nearer && another;
        }
        // The step from this pixel to the tap, measured through the opening. `offset`
        // runs from the pixel to the light, which is the way the opening reads behind
        // the focus (`behindDistance`); in front of it an odd-bladed one is turned half
        // around (`frontDistance`). Each disc is measured on its own surface's side:
        // the tap's (`distance`), this pixel's own (`ownDistance`), and further down
        // the hidden layer's. With a round or an even-bladed opening all are one number.
        float distance = length(offset);
        float behindDistance = distance, frontDistance = distance;
        if (shaped) {
            float2 along = offset / distance;
            float angle = atan2(along.y, along.x);
            behindDistance = distance / max(ollin_dof_aperture(angle, along, blades,
                                                               rotation, fieldDir, pinch), 1e-3);
            frontDistance = behindDistance;
            if (oddBlades) {
                // Half a turn on: the barrel's clip is its own mirror image, so the
                // direction it reads stays as it is.
                frontDistance = distance / max(ollin_dof_aperture(angle + M_PI_F, along, blades,
                                                                  rotation, fieldDir, pinch), 1e-3);
            }
            distance = depth < focus ? frontDistance : behindDistance;
        }
        float ownDistance = hereInFront ? frontDistance : behindDistance;
        float cover = smoothstep(distance - 0.5, distance + 0.5, blur);
        float w = cover * tapArea * jacobian / (openingArea * blur * blur);
        flat += smoothstep(ownDistance - 0.5, ownDistance + 0.5, ownBlur) * tapArea / (openingArea * ownBlur * ownBlur);
        // The hidden layer at this tap, when the frame drew one and it lies behind
        // the tap's own surface. The backdrop hides nothing and is known to.
        float4 hTap = hiddenCoc.sample(whole, tapUV);
        bool known = hasHidden && (ollin_lens_farther(hTap.y, tap.y, law) || tap.y >= far * 0.99);
        if (behind && hereInFront) {
            // This pixel is a blurred foreground, and what stands behind it is hidden.
            // Whatever of the scene behind shows within this pixel's own blur is a
            // hole in its surface's cover. The scene behind lands as it would
            // anywhere, by its own blur; past that, and as far as this pixel's own
            // blur reaches, it stands in at a fraction of the weight when nothing is
            // known of what is hidden, so the nearest of it decides what shows
            // through and the middle of a wide foreground still finds something.
            float hole = smoothstep(ownDistance - 0.5, ownDistance + 0.5, ownBlur) * tapArea;
            holeCover += hole;
            holeInverse += hole / max(depth, 1e-4); holeWeight += hole;
            float stand = kDofRevealWeight * hole / (openingArea * ownBlur * ownBlur);
            if (!known) w = max(w, stand);
            else if (stand > w) { revealBack += s * (stand - w); revealWeight += stand - w; }
        }
        if (inFront) { front += s * w; frontWeight += w; }
        else if (!hereInFront && nearerSurface) { mid += s * w; midWeight += w; }
        else if (behind) {
            back += s * w; backWeight += w;
            // Behind the focus, what the surface behind shows within this pixel's
            // own blur is a hole in its surface's cover, the near side's own share.
            if (!hereInFront) holeCover += smoothstep(ownDistance - 0.5, ownDistance + 0.5, ownBlur) * tapArea;
        } else {
            own += s * w; ownWeight += w;
            ownCover += smoothstep(ownDistance - 0.5, ownDistance + 0.5, ownBlur) * tapArea;
        }
        // The hidden tap lands for a pixel in front of the focus under a tap in
        // front of the pixel or under its own surface, where the cover share decides
        // how much of it shows, and for a pixel behind the focus only under a tap
        // in front of the focus (a veil): what a near ball hides scatters past its
        // rim onto the scene beside it, as the lens shows the floor behind a ball's
        // top on the backdrop above. Under a tap behind the focus it stays out of a
        // pixel behind the focus: that side averages its layers by density, and a
        // hidden surface added there dilutes a nearer one's light (a far bar kept
        // 93% of its light with the backdrop behind it joining, over 95% without).
        // It is sorted by distance like any other tap, with no turning-away rule,
        // since the peel already kept the first layer's own surface out of it.
        bool hiddenLands = known && (hereInFront ? !behind : inFront);
        if (hiddenLands) {
            float4 hs = hidden.sample(whole, tapUV);
            float hDepth = hTap.y;
            float hSpread = max(hTap.x, 0.5);
            float hBlur = hSpread;
            bool hNearer = ollin_lens_nearer(hDepth, ownDepth, law);
            bool hFarther = ollin_lens_farther(hDepth, ownDepth, law);
            // Behind the focus, a surface behind this pixel is hidden by it past
            // this pixel's own blur, the rule every tap keeps there.
            if (hFarther && !hereInFront) hBlur = min(hBlur, ownBlur);
            float hJacobian = hBlur < hSpread ? 1.0
                : clamp(1.0 - dot(offset, hiddenSlopes.sample(whole, tapUV).xy) / hSpread, 0.0, 2.0);
            float hiddenDistance = hDepth < focus ? frontDistance : behindDistance;
            float hCover = smoothstep(hiddenDistance - 0.5, hiddenDistance + 0.5, hBlur);
            float hw = hCover * tapArea * hJacobian / (openingArea * hBlur * hBlur);
            if (inFront && !hFarther) {
                // Under a veil tap, the layer can be this pixel's own surface
                // continuing behind the veil, or something nearer still.
                if (hNearer && hDepth < focus) { front += hs * hw; frontWeight += hw; }
                else {
                    own += hs * hw; ownWeight += hw;
                    ownCover += smoothstep(ownDistance - 0.5, ownDistance + 0.5, ownBlur) * tapArea;
                }
            } else {
                // Under this pixel's own surface, the layer is behind that surface
                // whatever its distance says (a board's lit side just under the
                // next board's top reads within a percent of it), so it is never
                // the surface itself.
                hiddenBack += hs * hw; hiddenBackWeight += hw;
                hiddenInverse += hw / max(hDepth, 1e-4);
            }
        }
    }
    // What a hole in this pixel's surface shows is what a lens ray through it meets
    // first: the hidden layer behind the surface when that lies in front of the
    // holes' own content (a ball's top against the backdrop, with the floor hidden
    // behind it), or the holes' own content when that comes first (a gap between
    // floor boards shows the next board's side; the backdrop under the boards is
    // behind it and never reached). Decided by the mean inverse distance of each,
    // with a soft edge, so the layer joins the holes' light only where it is what
    // they show.
    if (hiddenBackWeight > 1e-6) {
        float meanHole = holeWeight > 1e-6 ? holeInverse / holeWeight : 0.0;
        float meanHidden = hiddenInverse / hiddenBackWeight;
        float shows = meanHole < 1e-6 ? 1.0 : smoothstep(meanHole * 0.9, meanHole * 1.1, meanHidden);
        back += hiddenBack * shows + revealBack * (1.0 - shows);
        backWeight += hiddenBackWeight * shows + revealWeight * (1.0 - shows);
    } else {
        back += revealBack; backWeight += revealWeight;
    }
    float4 surface;
    if (hereInFront) {
        // The surface covers this pixel by its share of the disc that nothing in front
        // takes. Counted as one minus the holes, the part of the surface nearer than
        // this pixel covers it twice, once in the veil and once here, and the inside
        // of a blurred ball's edge came out a step more opaque than the outside: an
        // outline. As a share, the veil's cover X and the surface's Y / (1 - X) add up
        // to X + Y. Y is the surface's own light density at this pixel, its taps'
        // weights with the Jacobian in them, which on a flat surface is its area
        // within this pixel's disc against the holes in it, and on a curved one is
        // what the lens sees: measured as areas within the pixel's own disc instead,
        // a ball's rim (blurred wider than the ball's middle, which is what the lens
        // follows) read a twentieth too transparent over its last 30 px. And a surface
        // nearly in focus still covers its own pixel whole.
        float4 hidden = backWeight > 1e-6 ? back / backWeight : own / ownWeight;
        float share = saturate((ownWeight / max(flat, 1e-4)) / max(1.0 - saturate(frontWeight), 1e-4));
        surface = mix(hidden, own / ownWeight, share);
    } else {
        // The same share: this pixel's own surface against the holes that show what
        // stands behind it, then a nearer surface at or behind the focus over that
        // by its cover, then the near field's veil over everything.
        float4 shown = backWeight > 1e-6 ? back / backWeight : own / ownWeight;
        surface = mix(shown, own / ownWeight, ownCover / (ownCover + holeCover));
        if (midWeight > 1e-6) surface = mix(surface, mid / midWeight, saturate(midWeight));
    }
    float4 veil = frontWeight > 1e-6 ? front / frontWeight : surface;
    return mix(surface, veil, saturate(frontWeight));
}

// A 3x3 median over what the gather blurred, per channel (the exchange network that
// finds the fifth of nine with nineteen comparisons). What grain the gather leaves is
// a pixel or two across, and a median takes it out without growing a highlight, as a
// maximum would. It applies by how blurred the pixel itself is, so a line in focus is
// never touched.
static inline void ollin_lens_sort2(thread float4 &a, thread float4 &b) {
    float4 t = min(a, b); b = max(a, b); a = t;
}

fragment float4 ollin_fx_lens_dof_median(PresentOut in [[stage_in]],
                                         texture2d<float> gathered [[texture(0)]],
                                         texture2d<float> cocMap [[texture(1)]]) {
    uint2 pixel = uint2(in.position.xy);
    float4 here = gathered.read(pixel);
    float coc = cocMap.read(pixel).x;
    if (coc < 1.0) return here;
    int2 limit = int2(gathered.get_width(), gathered.get_height()) - 1;
    float4 v[9];
    for (int y = -1; y <= 1; y++) {
        for (int x = -1; x <= 1; x++) {
            v[(y + 1) * 3 + (x + 1)] = gathered.read(uint2(clamp(int2(pixel) + int2(x, y), int2(0), limit)));
        }
    }
    ollin_lens_sort2(v[1], v[2]); ollin_lens_sort2(v[4], v[5]); ollin_lens_sort2(v[7], v[8]);
    ollin_lens_sort2(v[0], v[1]); ollin_lens_sort2(v[3], v[4]); ollin_lens_sort2(v[6], v[7]);
    ollin_lens_sort2(v[1], v[2]); ollin_lens_sort2(v[4], v[5]); ollin_lens_sort2(v[7], v[8]);
    ollin_lens_sort2(v[0], v[3]); ollin_lens_sort2(v[5], v[8]); ollin_lens_sort2(v[4], v[7]);
    ollin_lens_sort2(v[3], v[6]); ollin_lens_sort2(v[1], v[4]); ollin_lens_sort2(v[2], v[5]);
    ollin_lens_sort2(v[4], v[7]); ollin_lens_sort2(v[4], v[2]); ollin_lens_sort2(v[6], v[4]);
    ollin_lens_sort2(v[4], v[2]);
    return mix(here, v[4], saturate(coc - 1.0));
}

// The canvas pass: the scatter gather above, run as far as anything can land on this
// pixel from. That is its own blur, or the widest blur in front of the focus nearby
// when that is wider: a tap behind this pixel is held to this pixel's blur, and one
// nearer but behind the focus is less blurred than this pixel is. A pixel nothing
// reaches keeps itself, and so does one whose neighborhood holds a single color (a
// plain backdrop, most often): every tap would read that color, and any weighting of
// it is itself. With a hidden layer the taps read that as well, wherever something
// stands in front of the focus, so such a neighborhood is gathered whatever it shows.
// Textures 3 and 4 are the hidden layer and its blur map (the prepass run over its
// depth), or the frame and its own map again when no second pass ran, which
// params[3].x says; the gather then reads every hidden tap as unknown. Textures 5
// and 6 are the blur's slopes over each map (`ollin_fx_lens_dof_slope`). params[3].y
// names the law (0 the thin lens of the canvas pass, 1 the ramp of `.defocus`), and
// params[3].zw carry the iris's turn and its cat's eye, both 0 for the canvas.
//
// The pass is built twice. An opening with an odd blade count is turned half around
// in front of the focus, a second reading of the opening at every tap, and on this
// GPU a fragment costs what it carries whether a pixel takes it or not: carried by
// the one fragment, the turn cost a round opening 0.7 ms and an even-bladed one
// 1.9 ms of a 20 to 28 ms pass at 1080 by 1080, for a turn neither makes. So `turns`
// is a constant here, and the encoder draws an odd blade count through the second
// fragment (`MetalRenderer.lensGatherFragment`), where the turn costs 2.5 ms; the
// first carries no turn and costs what a pass without one does.
static inline float4 ollin_lens_depth_of_field(PresentOut in,
                                               texture2d<float> base,
                                               texture2d<float> cocMap,
                                               texture2d<float> reachMap,
                                               texture2d<float> hidden,
                                               texture2d<float> hiddenCoc,
                                               texture2d<float> slopes,
                                               texture2d<float> hiddenSlopes,
                                               sampler samp,
                                               constant float4 *params, bool turns) {
    uint k = uint(params[1].w);
    float2 texel = params[2].xy;
    float budget = params[2].z;
    uint2 tile = min(uint2(in.position.xy) / k,
                     uint2(reachMap.get_width() - 1, reachMap.get_height() - 1));
    float4 tiles = reachMap.read(tile);
    constexpr sampler whole(filter::nearest, address::clamp_to_edge);
    float reach = min(tiles.x, max(cocMap.sample(whole, in.uv).x, tiles.z));
    // One color all around is that color however it is blurred, unless the frame drew
    // a hidden layer and something here stands in front of the focus: what that hides
    // lands on this pixel too, and it is not in the colors the tiles saw.
    bool oneColor = tiles.y < 1e-4 && !(params[3].x > 0.5 && tiles.w > 0.5);
    if (reach < 0.5 || oneColor) return base.sample(samp, in.uv);
    DofLaw law;
    law.ramp = params[3].y > 0.5;
    law.focus = params[1].x;
    law.lensScale = params[0].w * params[0].z;
    law.range = params[1].y;
    law.maxBlur = params[1].z;
    return ollin_lens_gather(in.uv, base, cocMap, hidden, hiddenCoc, slopes, hiddenSlopes,
                             params[3].x > 0.5, params[0].y,
                             law, samp, reach + 1.0, texel, budget, params[2].w,
                             params[3].z, params[3].w, turns);
}

fragment float4 ollin_fx_lens_depth_of_field(PresentOut in [[stage_in]],
                                             texture2d<float> base [[texture(0)]],
                                             texture2d<float> cocMap [[texture(1)]],
                                             texture2d<float> reachMap [[texture(2)]],
                                             texture2d<float> hidden [[texture(3)]],
                                             texture2d<float> hiddenCoc [[texture(4)]],
                                             texture2d<float> slopes [[texture(5)]],
                                             texture2d<float> hiddenSlopes [[texture(6)]],
                                             sampler samp [[sampler(0)]],
                                             constant float4 *params [[buffer(0)]]) {
    return ollin_lens_depth_of_field(in, base, cocMap, reachMap, hidden, hiddenCoc, slopes, hiddenSlopes,
                                     samp, params, false);
}

fragment float4 ollin_fx_lens_depth_of_field_turning(PresentOut in [[stage_in]],
                                                     texture2d<float> base [[texture(0)]],
                                                     texture2d<float> cocMap [[texture(1)]],
                                                     texture2d<float> reachMap [[texture(2)]],
                                                     texture2d<float> hidden [[texture(3)]],
                                                     texture2d<float> hiddenCoc [[texture(4)]],
                                                     texture2d<float> slopes [[texture(5)]],
                                                     texture2d<float> hiddenSlopes [[texture(6)]],
                                                     sampler samp [[sampler(0)]],
                                                     constant float4 *params [[buffer(0)]]) {
    return ollin_lens_depth_of_field(in, base, cocMap, reachMap, hidden, hiddenCoc, slopes, hiddenSlopes,
                                     samp, params, true);
}

// MARK: Small bright sources as discs of their own
//
// A source only a few pixels across is found by some of a pixel's taps and missed by
// others, and the disc it opens into comes out grainy where the taps are few. Such a
// source is taken out of the gather's input and drawn afterwards as a disc of its own,
// scattered rather than gathered. One thread per block of the frame reads the block's
// pixels: a pixel blurred by `leastBlur` or more, brighter than `ratio` times the mean
// of a ring four pixels out around it with at most two of the ring's eight samples
// bright and never two opposite ones (a line through the pixel lights the opposite
// pair, a dot of five pixels lights at most two side by side from its rim, a dot of
// seven lights more), hands the light above the ring's mean to the block's sprite
// and keeps the mean. Its coverage above the ring's goes with the light: a lamp over
// a see-through picture is the only thing covering its pixel, and a disc of light
// with no coverage is dropped by whatever keeps the alpha. In an opaque picture the
// ring is as covered as the pixel, and no coverage moves. The sprite sits at the
// light-weighted center of what it took, with its light-weighted blur and distance; a
// block that took nothing leaves an empty slot the draw culls. One slot per block in
// block order, never an append cursor: an additive draw rounds by its order, and the
// same frame has to come out the same from run to run. The light is in balance: the
// gather spreads the mean, the sprite spreads the rest.
// params[0..2] as the gather's; params[3] = (least blur, ratio, floor, block);
// params[4] = (ramp law, the iris's turn, its cat's eye, 0), read by the draw.
constant int2 kLensRing[8] = { int2(4, 0), int2(-4, 0), int2(0, 4), int2(0, -4),
                               int2(3, 3), int2(-3, 3), int2(3, -3), int2(-3, -3) };
constant float2 kLensRingDir[8] = { float2(1.0, 0.0), float2(-1.0, 0.0), float2(0.0, 1.0), float2(0.0, -1.0),
                                    float2(0.7071, 0.7071), float2(-0.7071, 0.7071),
                                    float2(0.7071, -0.7071), float2(-0.7071, -0.7071) };

kernel void ollin_lens_sprites_collect(texture2d<float, access::read> base [[texture(0)]],
                                       texture2d<float, access::read> cocMap [[texture(1)]],
                                       texture2d<float, access::write> flattened [[texture(2)]],
                                       device OllinLensSprite *sprites [[buffer(0)]],
                                       constant float4 *params [[buffer(1)]],
                                       uint2 block [[thread_position_in_grid]]) {
    uint2 size = uint2(base.get_width(), base.get_height());
    uint n = max(1u, uint(params[3].w));
    uint2 blocks = (size + n - 1) / n;
    if (block.x >= blocks.x || block.y >= blocks.y) return;
    float leastBlur = params[3].x, ratio = params[3].y, floorLuma = params[3].z;
    float focus = params[1].x;
    int2 limit = int2(size) - 1;
    float4 energy = float4(0.0);
    float2 moment = float2(0.0);
    float blurSum = 0.0, depthSum = 0.0, weight = 0.0, spreadSum = 0.0;
    for (uint by = 0; by < n; by++) {
        for (uint bx = 0; bx < n; bx++) {
            uint2 p = block * n + uint2(bx, by);
            if (p.x >= size.x || p.y >= size.y) continue;
            float4 c = base.read(p);
            float4 lens = cocMap.read(p);
            float L = ollin_luma(c.rgb);
            float4 out = c;
            if (lens.x >= leastBlur && L > floorLuma) {
                // The ring's mean is of its dim samples: a bright one is the source
                // itself (its own far side, from a rim pixel), and counting it would
                // leave a share of the source's light to the gather, which spreads a
                // few pixels' worth as grainily as it spreads the whole.
                float4 ring = float4(0.0);
                int bright = 0;
                uint brightMask = 0;
                for (int i = 0; i < 8; i++) {
                    float4 s = base.read(uint2(clamp(int2(p) + kLensRing[i], int2(0), limit)));
                    if (ollin_luma(s.rgb) > L / ratio) { bright++; brightMask |= 1u << i; } else { ring += s; }
                }
                float4 mean = ring / float(8 - bright);
                // Two bright samples are a source's own far side from one of its rim
                // pixels when they lie side by side, and a line through the pixel
                // when they lie opposite (the pairs 0-1, 2-3, 4-7, 5-6 of the ring).
                bool opposite = (brightMask & 3u) == 3u || (brightMask & 12u) == 12u
                    || (brightMask & 144u) == 144u || (brightMask & 96u) == 96u;
                if (bright <= 2 && !opposite && L > ratio * ollin_luma(mean.rgb) + floorLuma) {
                    float4 excess = max(c - mean, 0.0);
                    out = c - excess;
                    float e = ollin_luma(excess.rgb);
                    float2 at = float2(p) + 0.5;
                    energy += excess;
                    moment += e * at;
                    spreadSum += e * dot(at, at);
                    blurSum += e * lens.x;
                    depthSum += e * lens.y;
                    weight += e;
                }
            }
            flattened.write(out, p);
        }
    }
    OllinLensSprite s;
    if (weight > 0.0) {
        float depth = depthSum / weight;
        float2 center = moment / weight;
        // How far the light it took stands from its center (its radius of
        // gyration): the disc's edge is softened by it, since a source of some
        // width blurs into a disc with an edge that wide.
        float spread = sqrt(max(0.0, spreadSum / weight - dot(center, center)));
        s.place = float4(center, blurSum / weight, depth);
        s.energy = energy;
        s.edge = float4(spread, 0.0, 0.0, 0.0);
    } else {
        s.place = float4(0.0);
        s.energy = float4(0.0);
        s.edge = float4(0.0);
    }
    sprites[block.y * blocks.x + block.x] = s;
}

struct LensSpriteOut {
    float4 position [[position]];
    float2 local;                 // offset from the sprite's center, in pixels
    float4 energy [[flat]];       // rgb = the light, a = the coverage that goes with it
    float blur [[flat]];
    float depth [[flat]];
    float spread [[flat]];        // the half-width of the disc's edge, in pixels
    float2 fieldDir [[flat]];
    float pinch [[flat]];         // the cat's eye at the sprite's center
    float openingArea [[flat]];   // the area of a unit disc through that opening
};

// One quad per slot, as wide as the disc (stretched to the corners of a bladed iris)
// and a pixel and a half of edge; an empty slot is clipped away. params[4] =
// (ramp law, the iris's turn, its cat's eye, 0), the row the layer filter fills and
// the canvas pass leaves at zero.
vertex LensSpriteOut ollin_lens_sprites_vertex(uint vid [[vertex_id]], uint iid [[instance_id]],
                                               const device OllinLensSprite *sprites [[buffer(0)]],
                                               constant float4 *params [[buffer(1)]]) {
    OllinLensSprite s = sprites[iid];
    LensSpriteOut out;
    if (!any(s.energy.xyz > 0.0) || s.place.z < 0.5) {
        out.position = float4(0.0, 0.0, 2.0, 1.0);   // clipped: no fragments
        out.local = float2(0.0);
        out.energy = float4(0.0); out.blur = 0.0; out.depth = 0.0; out.spread = 0.5;
        out.fieldDir = float2(1.0, 0.0); out.pinch = 0.0; out.openingArea = M_PI_F;
        return out;
    }
    float2 texel = params[2].xy;
    float blades = floor(max(0.0, params[2].w) + 0.5);
    float reach = blades >= 3.0
        ? sqrt(M_PI_F / (blades * sin(M_PI_F / blades) * cos(M_PI_F / blades)))
        : 1.0;
    // The disc's edge: half a pixel of its own, plus the width of the source it
    // came from (a uniform source of radius a has a radius of gyration a / sqrt 2).
    float spread = 0.5 + 1.4142 * s.edge.x;
    float extent = s.place.z * reach + spread + 1.0;
    float2 corner = float2((vid & 1u) ? 1.0 : -1.0, (vid & 2u) ? 1.0 : -1.0);
    float2 px = s.place.xy + corner * extent;
    out.position = float4(px.x * texel.x * 2.0 - 1.0, 1.0 - px.y * texel.y * 2.0, 0.0, 1.0);
    out.local = corner * extent;
    out.energy = s.energy;
    out.blur = s.place.z;
    out.depth = s.place.w;
    out.spread = spread;
    float2 halfLayer = 0.5 / texel;
    float2 fromCenter = s.place.xy - halfLayer;
    float fieldLength = length(fromCenter);
    out.fieldDir = fieldLength > 1e-4 ? fromCenter / fieldLength : float2(1.0, 0.0);
    out.pinch = saturate(params[4].z) * saturate(fieldLength / max(length(halfLayer), 1e-4)) * 0.9;
    out.openingArea = M_PI_F * ollin_dof_opening_share(blades, params[4].y, out.fieldDir, out.pinch);
    return out;
}

// The disc: the gather's own coverage (the edge either side of the blur radius,
// through the same iris) at the gather's own density, the source's light over the
// disc's area (pi r^2 through a whole opening, the barrel's share of it through a
// pinched one). What stands nearer than the source covers the disc by the share
// of its own blur disc at this pixel: when this pixel's surface is the nearer one,
// the share of a ring at that surface's blur around it that is nearer too (all of it
// deep inside the surface, half at its edge, and all of it for a sharp surface, whose
// blur is under a pixel and which cuts the disc at its silhouette); when it is not,
// the share of a ring at the widest blur in front nearby whose samples are nearer and
// blurred enough to reach this pixel, which is a near veil spilling past its edge.
// The light is added to the picture, and the coverage that came with it is joined to
// the picture's own (the pipeline's alpha blend): nothing over an opaque picture,
// and the disc's own coverage over a see-through one.
fragment float4 ollin_lens_sprites_fragment(LensSpriteOut in [[stage_in]],
                                            texture2d<float> cocMap [[texture(0)]],
                                            texture2d<float> reachMap [[texture(1)]],
                                            constant float4 *params [[buffer(1)]]) {
    float distance = length(in.local);
    float blades = floor(max(0.0, params[2].w) + 0.5);
    bool ramp = params[4].x > 0.5;
    float rotation = params[4].y;
    if ((blades >= 3.0 || in.pinch > 0.0) && distance > 1e-3) {
        float2 along = in.local / distance;
        // `local` runs from the highlight to this pixel and the gather's step runs
        // from the pixel to the light, so an opening with an odd blade count, which
        // is not its own mirror image, is turned to the gather's reading: around
        // behind the focus, and as it stands in front of it.
        bool oddBlades = blades >= 3.0 && fmod(blades, 2.0) > 0.5;
        if (oddBlades && !(in.depth < params[1].x)) along = -along;
        distance /= max(ollin_dof_aperture(atan2(along.y, along.x), along, blades, rotation,
                                           in.fieldDir, in.pinch), 1e-3);
    }
    float cover = smoothstep(distance - in.spread, distance + in.spread, in.blur);
    if (cover <= 0.0) discard_fragment();
    uint2 pixel = uint2(in.position.xy);
    int2 limit = int2(cocMap.get_width(), cocMap.get_height()) - 1;
    uint k = max(1u, uint(params[1].w));
    uint2 tile = min(pixel / k, uint2(reachMap.get_width() - 1, reachMap.get_height() - 1));
    float nearReach = reachMap.read(tile).z;
    float nearerDepth = ramp ? in.depth - 0.01 : in.depth * 0.99;
    float4 here = cocMap.read(pixel);
    bool ownNearer = here.y < nearerDepth;
    float radius = ownNearer ? here.x : nearReach;
    float veil = ownNearer ? 1.0 : 0.0;
    if (radius >= 1.0) {
        int nearer = ownNearer ? 1 : 0;
        for (int i = 0; i < 8; i++) {
            int2 at = clamp(int2(pixel) + int2(round(radius * kLensRingDir[i])), int2(0), limit);
            float4 lens = cocMap.read(uint2(at));
            if (lens.y < nearerDepth && (ownNearer || lens.x >= radius * 0.99)) nearer++;
        }
        veil = float(nearer) / 9.0;
    }
    float density = cover * (1.0 - veil) / (in.openingArea * in.blur * in.blur);
    // Light piles up without a limit and coverage is whole at one: a source wider
    // than its own disc (a few pixels at the least blur, through a clipped
    // opening) lands on fewer pixels than it came from.
    float4 landed = in.energy * density;
    landed.a = min(landed.a, 1.0);
    return landed;
}

// depth normalize: turn a 3D render target's resolved clip-space depth into the gray
// depth layer the depth-of-field combine reads (0 near … 1 far). params[0] =
// (near, far, perspective?). A perspective (and the intrinsic pinhole) projection
// stores depth non-linearly (almost all of a scene sits at one end of [0,1]), so most
// of a scene would land outside any usable focus band; inverting the depth curve to a
// linear distance makes `focus`/`range` step evenly through the scene. Orthographic
// depth is already linear, and a no-camera depth scene wrote normalized depth, so both
// only turn around (the depth buffer runs 1 near to 0 far). The result is sRGB-encoded into the linear layer so the DoF's
// perceptual decode (linearToSrgb of luminance) reads back exactly the depth, which
// is why the gather itself needs no change.
fragment float4 ollin_fx_depth_normalize(PresentOut in [[stage_in]],
                                         depth2d<float> depthTex [[texture(0)]],
                                         sampler samp [[sampler(0)]],
                                         constant float4 *params [[buffer(0)]]) {
    float near = params[0].x, far = params[0].y;
    bool perspective = params[0].z > 0.5;
    float d = depthTex.sample(samp, in.uv);                 // the depth buffer, near→1 far→0
    float t;
    if (perspective && far > near) {
        float L = ollin_depth_distance(d, near, far);                // depth along the view axis
        // 0 near … 1 far, the far plane's own distance unless the camera has none.
        t = saturate((L - near) / (params[0].w - near));
    } else {
        t = saturate(1.0 - d);
    }
    return float4(srgbToLinear(float3(t)), 1.0);
}

// The lens walk's skip table (`sceneThroughGlass()`, a solid body), one texel for each
// block of `OLLIN_SCENE_BLOCK` pixels a side of the scene-behind layer and, in the
// rows under those, one for each region of `OLLIN_SCENE_REGION`. A texel holds a
// plane no pixel of its cell stands nearer than, and the cell's farthest pixel, all
// in one over the view depth (`ollin_layer_inverse_depth`), where a flat surface is
// a plane across the screen:
//
//   xyz = (a, b, c): every pixel's 1/depth is at most a x + b y + c, with x and y
//         counted in pixels from the cell's first one;
//   w   = the smallest 1/depth in the cell.
//
// Over a floor or a wall the plane is the surface itself, and a ray passing in
// front of it is cleared across the whole cell in one read. `ollin_scene_march`
// reads the table to pass over what its ray cannot meet anything in. Two passes
// write it, because a loop over a region's 4,096 pixels in each of a few hundred
// fragments is work the GPU cannot spread out (it measured 3 ms of a frame):
// `ollin_scene_depth_blocks` reads the pixels into the blocks, and
// `ollin_scene_depth_bounds` copies the blocks and builds each region from its own.

// The plane to keep for a cell, between a tilted one (`slope`, raised by `lift` to
// clear everything) and the level one through the nearest thing in it: whichever
// stands lower over the middle of the cell, which is where it stands on average.
// The walk raises a tilted plane by half a pixel of its slope, which counts against
// it. `mid` is the cell's middle, counted from its first pixel.
static inline float3 ollin_scene_bound_plane(float2 slope, float lift, float nearest, float2 mid) {
    float tilted = dot(slope, mid) + lift + 0.5 * (abs(slope.x) + abs(slope.y));
    return tilted < nearest ? float3(slope, lift) : float3(0.0, 0.0, nearest);
}

// The blocks, from the layer's resolved depth. A block's plane takes its tilt from
// three of the block's corners, which is the surface's own tilt wherever the block
// holds one flat surface, and is then raised until it clears every pixel.
// params[0] = the last row of the layer's inverse view projection. A block on the
// frame's right or bottom edge covers the pixels the frame has.
fragment float4 ollin_scene_depth_blocks(PresentOut in [[stage_in]],
                                         depth2d<float> depthTex [[texture(0)]],
                                         constant float4 *params [[buffer(0)]]) {
    uint2 dims = uint2(depthTex.get_width(), depthTex.get_height());
    float4 unprojectRow = ollin_layer_unproject_row(params[0], 1.0 / float2(dims));
    uint2 from = uint2(in.position.xy) * OLLIN_SCENE_BLOCK;
    if (from.x >= dims.x || from.y >= dims.y) return float4(0.0);
    uint2 count = min(from + OLLIN_SCENE_BLOCK, dims) - from;
    float2 reach = float2(count) - 1.0;
    float corner = ollin_layer_inverse_depth(from, unprojectRow, depthTex);
    float2 slope = float2(
        count.x > 1 ? (ollin_layer_inverse_depth(from + uint2(count.x - 1, 0), unprojectRow, depthTex)
                       - corner) / reach.x : 0.0,
        count.y > 1 ? (ollin_layer_inverse_depth(from + uint2(0, count.y - 1), unprojectRow, depthTex)
                       - corner) / reach.y : 0.0);
    float lift = -1e30, nearest = 0.0, farthest = 1e30;
    for (uint y = 0; y < count.y; ++y) {
        for (uint x = 0; x < count.x; ++x) {
            float w = ollin_layer_inverse_depth(from + uint2(x, y), unprojectRow, depthTex);
            lift = max(lift, w - dot(slope, float2(x, y)));
            nearest = max(nearest, w);
            farthest = min(farthest, w);
        }
    }
    return float4(ollin_scene_bound_plane(slope, lift, nearest, reach * 0.5), farthest);
}

// The table: the blocks as they are, and under them each region built from the
// blocks it holds. A region's plane takes the mean tilt of its blocks and is raised
// until it clears every block's own plane, which clears every pixel under those.
// params[0].xy = the layer's size in pixels. A texel past the regions is never read.
fragment float4 ollin_scene_depth_bounds(PresentOut in [[stage_in]],
                                         texture2d<float> blocksTex [[texture(0)]],
                                         constant float4 *params [[buffer(0)]]) {
    uint2 at = uint2(in.position.xy);
    uint2 blocks = uint2(blocksTex.get_width(), blocksTex.get_height());
    if (at.y < blocks.y) return blocksTex.read(at);
    at.y -= blocks.y;
    uint2 dims = uint2(params[0].xy);
    uint per = OLLIN_SCENE_REGION / OLLIN_SCENE_BLOCK;        // blocks a side of a region
    uint2 from = at * per;
    if (from.x >= blocks.x || from.y >= blocks.y) return float4(0.0);
    uint2 count = min(from + per, blocks) - from;
    float2 slope = float2(0.0);
    for (uint y = 0; y < count.y; ++y) {
        for (uint x = 0; x < count.x; ++x) slope += blocksTex.read(from + uint2(x, y)).xy;
    }
    slope /= float(count.x * count.y);
    float lift = -1e30, nearest = 0.0, farthest = 1e30;
    for (uint y = 0; y < count.y; ++y) {
        for (uint x = 0; x < count.x; ++x) {
            float4 block = blocksTex.read(from + uint2(x, y));
            // The block's first pixel, counted from the region's, and how far its
            // pixels reach from there (the frame's edge may cut a block short).
            uint2 first = (from + uint2(x, y)) * OLLIN_SCENE_BLOCK;
            float2 origin = float2(uint2(x, y) * OLLIN_SCENE_BLOCK);
            float2 reach = float2(min(first + OLLIN_SCENE_BLOCK, dims) - first) - 1.0;
            // The block's plane over the region's is largest at one of its corners.
            float2 over = block.xy - slope;
            lift = max(lift, block.z - dot(slope, origin)
                             + max(over.x, 0.0) * reach.x + max(over.y, 0.0) * reach.y);
            nearest = max(nearest, block.z + max(block.x, 0.0) * reach.x + max(block.y, 0.0) * reach.y);
            farthest = min(farthest, block.w);
        }
    }
    uint2 first = from * OLLIN_SCENE_BLOCK;
    float2 reach = float2(min(first + OLLIN_SCENE_REGION, dims) - first) - 1.0;
    return float4(ollin_scene_bound_plane(slope, lift, nearest, reach * 0.5), farthest);
}

// What the lens walk needs to know about each pixel of the scene-behind layer that
// its resolved depth cannot say, from the layer's own multisample depth.
//
// x: how far the surface nearest the camera runs on in depth inside the pixel. The
// resolved depth keeps one number a pixel, the nearest sample, and that is the
// whole surface only where the surface faces the camera. A face seen along its
// length (the side of a box beside the view axis, a floor toward the horizon)
// falls away across the pixel, and a ray that goes under its nearest point may
// still meet it lower down. The samples say how far down it goes: sorted from the
// nearest, each one within 2% of the one before is the same surface carried on,
// and the first gap wider than that is something else behind it. The span ends
// one sample's step past the last sample on the surface, since the samples stand
// inside the pixel and the surface runs on a little way to its wall or its own
// edge. Stored as the share of the nearest 1/depth the span takes.
//
// y: for a pixel that surface only partly covers, which of the eight pixels
// around it lies further onto the surface, 1 to 8 counted from +x toward +y, and
// 0 for a pixel it covers whole or runs through the middle of. The layer's color
// in a partly covered pixel is a blend with whatever stands behind, so a ray that
// met the surface there reads its neighbor instead. The way is from the middle of
// the samples off the surface to the middle of the samples on it.
//
// params[0] = the last row of the layer's inverse view projection;
// params[1...4] = where the samples stand in a pixel, two to a row.
fragment float4 ollin_scene_depth_spans(PresentOut in [[stage_in]],
                                        depth2d_ms<float> depthTex [[texture(0)]],
                                        constant float4 *params [[buffer(0)]]) {
    uint2 px = uint2(in.position.xy);
    uint2 dims = uint2(depthTex.get_width(), depthTex.get_height());
    float4 unprojectRow = ollin_layer_unproject_row(params[0], 1.0 / float2(dims));
    uint count = min(depthTex.get_num_samples(), 8u);
    // One over each sample's view depth, as read and then the nearest first.
    float raw[8], w[8];
    for (uint i = 0; i < count; ++i) {
        float v = max(dot(unprojectRow, float4(float2(px), depthTex.read(px, i), 1.0)), 0.0);
        raw[i] = v;
        uint at = i;
        while (at > 0 && w[at - 1] < v) { w[at] = w[at - 1]; at -= 1; }
        w[at] = v;
    }
    float nearest = w[0];
    if (!(nearest > 0.0)) return float4(0.0);
    uint held = 1;
    while (held < count && w[held - 1] - w[held] <= 0.02 * w[held - 1]) held += 1;
    float span = nearest - w[held - 1];
    float share = (span + span / float(max(held, 2u) - 1u)) / nearest;
    if (held == count) return float4(share, 0.0, 0.0, 0.0);
    // The way onto the surface, when its edge crosses the pixel to one side.
    float2 on = float2(0.0), off = float2(0.0);
    for (uint i = 0; i < count; ++i) {
        float4 pair = params[1 + i / 2];
        float2 at = (i & 1u) == 0u ? pair.xy : pair.zw;
        if (raw[i] >= w[held - 1]) on += at; else off += at;
    }
    float2 way = on / float(held) - off / float(count - held);
    float code = 0.0;
    if (dot(way, way) > 0.0625 * 0.0625) {
        float turn = atan2(way.y, way.x) * (4.0 / M_PI_F);       // eighths of a half turn
        code = fmod(round(turn) + 8.0, 8.0) + 1.0;
    }
    return float4(share, code, 0.0, 0.0);
}

// Rebuild a view-space position from the gray depth layer (decoded to a 0…1 distance
// fraction `t`) and the camera geometry packed in params[2..3]. View-space distance is
// near + t·(far−near); the lateral offset is the frustum half-extent at that distance
// (scaled by distance for a perspective/intrinsic frustum, constant for orthographic).
// y is flipped because the layer's uv runs top-down; the chosen frame is internally
// consistent, which is all the occlusion estimate needs.
static inline float3 ollin_ssao_viewpos(float2 uv, float t, constant float4 *params) {
    float near = params[2].x, far = params[2].y;
    float thx = params[2].z, thy = params[2].w;
    float px = params[3].x, py = params[3].y;
    bool persp = params[3].z > 0.5;
    float viewZ = near + t * (far - near);
    float ndcX = (uv.x - px) * 2.0;
    float ndcY = (uv.y - py) * 2.0;
    float zMul = persp ? viewZ : 1.0;
    return float3(ndcX * thx * zMul, -ndcY * thy * zMul, -viewZ);
}

// Project a view-space position back to the depth layer's uv (the inverse of
// ollin_ssao_viewpos): the forward projection an SSAO hemisphere sample needs to look up
// the scene depth where it lands.
static inline float2 ollin_ssao_project(float3 vp, constant float4 *params) {
    float thx = params[2].z, thy = params[2].w;
    float px = params[3].x, py = params[3].y;
    bool persp = params[3].z > 0.5;
    float div = persp ? max(1e-4, -vp.z) : 1.0;
    float ndcX =  vp.x / (thx * div);
    float ndcY = -vp.y / (thy * div);
    return float2(ndcX * 0.5 + px, ndcY * 0.5 + py);
}

// Ambient occlusion (pass 1 of 2): the occlusion factor in [0,1] (1 = lit). The view-space
// hemisphere estimator (written from the published technique; README Techniques),
// reconstructing position + normal from the aux depth (no normal
// buffer). The hemisphere is a **dense low-discrepancy Fibonacci kernel oriented to the
// normal but NOT rotated per pixel**, the design choice that makes the AO stable. The
// usual SSAO rotates the kernel per pixel to break the coherent-silhouette banding a fixed
// *sparse/random* kernel paints onto faces (the "projected squares"), then blurs away the
// resulting noise, but that screen-space noise crawls frame to frame and flickers in
// crevices. A dense Fibonacci kernel is near-isotropic, so it avoids the banding *without*
// any per-pixel term, leaving the estimate geometry-locked (it moves with the surface, it
// doesn't crawl). Each sample is projected back to the depth layer and counts as occluding
// when the visible surface there sits in front of it, within `radius` (the range check
// kills haloes). params[0] = (radius, intensity, bias); params[1].xy = texel, .z = sample
// count; params[2..3] = the depth-reconstruction camera geometry.
fragment float4 ollin_fx_ssao(PresentOut in [[stage_in]],
                              texture2d<float> depthMap [[texture(0)]],
                              texture2d<float> normalMap [[texture(1)]],
                              sampler samp [[sampler(0)]],
                              constant float4 *params [[buffer(0)]]) {
    float radius = params[0].x, bias = params[0].z;
    bool hasNormals = params[0].w > 0.5;
    float2 texel = params[1].xy;
    int n = int(max(4.0, params[1].z));
    float near = params[2].x, far = params[2].y;

    float t = ollin_dof_depth(depthMap.sample(samp, in.uv));
    if (t >= 0.999) return float4(1.0);                            // background: fully lit

    float3 P = ollin_ssao_viewpos(in.uv, t, params);
    float distP = near + t * (far - near);

    // Surface normal: a true view-space normal sampled from the mesh G-buffer when one
    // was captured (the `.ambientOcclusion` over a 3D scene; alpha marks coverage, > 0 = a
    // real normal is here): stable at a concave seam where the depth reconstruction is
    // ambiguous and flickers as the camera turns. The G-buffer is MSAA-resolved, so a
    // silhouette pixel holds a coverage-weighted mesh normal (alpha = coverage); any
    // coverage uses it (renormalize drops the coverage scale, recovering the surface
    // direction), so the edge stays put instead of toggling to the depth reconstruction.
    // Where no mesh covered the pixel (alpha 0), reconstruct it from depth: the
    // better-facing of paired neighbors a few texels out (a 1-texel stencil is near the
    // 16-bit depth quantisation, which bands flat faces). The G-buffer is stored in the
    // same view space `ollin_ssao_viewpos` works in, so no transform is needed here.
    float3 N;
    float4 nSample = hasNormals ? normalMap.sample(samp, in.uv) : float4(0);
    if (hasNormals && nSample.a > 0.001) {
        N = normalize(nSample.xyz);
    } else {
        float2 noff = texel * 3.0;
        float tL = ollin_dof_depth(depthMap.sample(samp, in.uv - float2(noff.x, 0)));
        float tR = ollin_dof_depth(depthMap.sample(samp, in.uv + float2(noff.x, 0)));
        float tU = ollin_dof_depth(depthMap.sample(samp, in.uv - float2(0, noff.y)));
        float tD = ollin_dof_depth(depthMap.sample(samp, in.uv + float2(0, noff.y)));
        float3 dx = (abs(tR - t) < abs(tL - t))
            ? ollin_ssao_viewpos(in.uv + float2(noff.x, 0), tR, params) - P
            : P - ollin_ssao_viewpos(in.uv - float2(noff.x, 0), tL, params);
        float3 dy = (abs(tD - t) < abs(tU - t))
            ? ollin_ssao_viewpos(in.uv + float2(0, noff.y), tD, params) - P
            : P - ollin_ssao_viewpos(in.uv - float2(0, noff.y), tU, params);
        N = normalize(cross(dx, dy));
    }
    if (dot(N, -P) < 0.0) N = -N;                                  // ensure N faces the eye

    // TBN that orients the hemisphere to the surface, a **continuous** orthonormal basis
    // (a branchless construction; README Techniques), *not* a per-pixel random one.
    // Geometry-locked (depends only on N), so it carries no screen-space noise that would
    // crawl frame to frame, and the dense Fibonacci kernel below is near-isotropic, so it
    // needs no per-pixel rotation to avoid the coherent-silhouette banding. The basis must be
    // **continuous in N**: a thresholded axis pick like `abs(N.x) < 0.9 ? x : y` would flip a
    // whole face's tangent at once as the camera rotates a normal through the threshold, a
    // face-wide AO pop, so it's built branchless instead (singular only at N.z = −1, a
    // back-face never visible since N faces the eye).
    float sgn = N.z >= 0.0 ? 1.0 : -1.0;
    float a = -1.0 / (sgn + N.z);
    float b = N.x * N.y * a;
    float3 tangent   = float3(1.0 + sgn * N.x * N.x * a, sgn * b, -sgn * N.x);
    float3 bitangent = float3(b, sgn + N.y * N.y * a, -N.y);
    float3x3 tbn = float3x3(tangent, bitangent, N);

    float occlusion = 0.0;
    for (int i = 0; i < n; i++) {
        // A low-discrepancy hemisphere kernel (golden-angle / Fibonacci, depends only on
        // i) rather than random points: far lower variance for the same count, so the
        // per-pixel estimate barely shifts frame to frame and a dense spiral is nearly
        // rotation-invariant, together that's most of what kills the crevice flicker a
        // random kernel shows. Magnitudes cluster toward the center (contact-weighted).
        float u = (float(i) + 0.5) / float(n);
        float phi = float(i) * 2.399963229728653;                  // golden angle
        float cosT = 1.0 - u;                                      // hemisphere elevation
        float sinT = sqrt(max(0.0, 1.0 - cosT * cosT));
        float3 k = float3(cos(phi) * sinT, sin(phi) * sinT, cosT) * mix(0.1, 1.0, u * u);
        float3 sp = P + (tbn * k) * radius;                        // view-space sample point
        float distS = -sp.z;                                       // its distance from the eye
        float2 suv = ollin_ssao_project(sp, params);
        if (any(suv < 0.0) || any(suv > 1.0)) continue;            // off-screen: no occluder
        float ts = ollin_dof_depth(depthMap.sample(samp, suv));
        if (ts >= 0.999) continue;                                 // sky behind: no occluder
        float distScene = near + ts * (far - near);                // actual surface distance
        // Occluded when the visible surface sits in front of the sample, but only when it's
        // within `radius` of this pixel (else a far background or near foreground haloes in).
        float rangeCheck = smoothstep(0.0, 1.0, radius / (abs(distP - distScene) + 1e-4));
        occlusion += (distScene < distS - bias ? 1.0 : 0.0) * rangeCheck;
    }
    float ao = saturate(1.0 - occlusion / float(n));
    return float4(ao, ao, ao, 1.0);
}

// Ambient occlusion (pass 2 of 2): a depth-aware blur that softens the kernel's residual
// discretisation (the geometry-locked pass 1 carries no per-pixel noise to remove, so this
// is a gentle smooth, not a denoise), weighting taps by depth proximity so it doesn't bleed
// AO across silhouettes (which would re-open the haloes), then multiplies the base by the
// result. `intensity` scales the darkening. params[0].x = intensity; params[1].xy = texel.
fragment float4 ollin_fx_ssao_blur(PresentOut in [[stage_in]],
                                   texture2d<float> base [[texture(0)]],
                                   texture2d<float> aoTex [[texture(1)]],
                                   texture2d<float> depthMap [[texture(2)]],
                                   sampler samp [[sampler(0)]],
                                   constant float4 *params [[buffer(0)]]) {
    float intensity = params[0].x;
    float2 texel = params[1].xy;
    float4 centerColor = base.sample(samp, in.uv);
    float tc = ollin_dof_depth(depthMap.sample(samp, in.uv));
    if (tc >= 0.999 || intensity <= 0.0) return centerColor;       // background / off: passthrough

    // A 7×7 Gaussian-weighted kernel, each tap weighted by depth proximity so it doesn't
    // average across a silhouette (which re-opens haloes). The Gaussian spatial falloff keeps
    // it a *gentle* smooth (not a hard box), and the wider reach softens the thin, sharp
    // contact lines that the depth-aware normal resolve leaves at internal silhouettes
    // (a clean front-surface normal there gives a continuous crevice line; spreading it over
    // a couple more pixels lowers its peak so it reads as a soft contact, not a drawn line),
    // while the depth weight still confines the blur to the same surface.
    float sum = 0.0, wsum = 0.0;
    for (int y = -3; y <= 3; y++) {
        for (int x = -3; x <= 3; x++) {
            float2 uv = in.uv + float2(float(x), float(y)) * texel;
            float ts = ollin_dof_depth(depthMap.sample(samp, uv));
            float wDepth = max(0.0, 1.0 - abs(ts - tc) * 40.0);
            float wSpace = exp(-float(x * x + y * y) * 0.18);          // gentle Gaussian falloff
            float w = wDepth * wSpace;
            sum  += aoTex.sample(samp, uv).r * w;
            wsum += w;
        }
    }
    float ao = wsum > 0.0 ? sum / wsum : aoTex.sample(samp, in.uv).r;
    ao = saturate(1.0 - intensity * (1.0 - ao));                   // scale strength
    return float4(centerColor.rgb * ao, centerColor.a);
}

// Screen-space reflections (pass 1 of 2): march each surface's reflection ray through the
// depth buffer and return the reflected scene color, premultiplied by its strength (so the
// resolve pass blurs and composites it correctly). Reconstruct the view-space position +
// normal from the aux depth exactly as SSAO does (a true mesh normal when the G-buffer was
// captured, else a depth-reconstructed one), reflect the eye ray about the normal, then trace
// the ray as a screen-space DDA (the canonical screen-space ray trace, written from the
// published technique; README Techniques). The hit test is detailed at the loop below; the short
// version: the whole ray is covered in a fixed step budget (the stride scales with its pixel
// span, so the REACH is resolution-independent rather than truncating at high resolution), the
// hit is a depth-interval *crossing* (the ray's per-step depth span brackets the surface, which
// rejects a ray grazing a silhouette beside an object since that never crosses its depth) pinned
// by a binary search, plus a front-face check.
// params[0] = (intensity, maxDistance, thickness, hasNormals); params[1] = (texel.xy, stepCount,
// fresnel); params[2..3] = the depth-reconstruction camera geometry; params[4] = (edgeFade,
// roughness, refineSteps, 0).
fragment float4 ollin_fx_ssr(PresentOut in [[stage_in]],
                             texture2d<float> base [[texture(0)]],
                             texture2d<float> depthMap [[texture(1)]],
                             texture2d<float> normalMap [[texture(2)]],
                             sampler samp [[sampler(0)]],
                             constant float4 *params [[buffer(0)]]) {
    float intensity = params[0].x, maxDistance = params[0].y, thickness = params[0].z;
    bool hasNormals = params[0].w > 0.5;
    float2 texel = params[1].xy;
    int steps = int(max(1.0, params[1].z));
    float fresnelAmt = params[1].w;
    float near = params[2].x, far = params[2].y;
    float edgeFade = params[4].x;
    if (intensity <= 0.0) return float4(0.0);

    float t = ollin_dof_depth(depthMap.sample(samp, in.uv));
    if (t >= 0.999) return float4(0.0);                            // background doesn't reflect

    float3 P = ollin_ssao_viewpos(in.uv, t, params);

    // Surface normal: the same true-mesh-normal-with-depth-fallback read SSAO uses (see
    // `ollin_fx_ssao`). A reflection wants the geometric surface normal, so the G-buffer's
    // stability at concave seams matters here as much as it does for occlusion.
    float3 N;
    float4 nSample = hasNormals ? normalMap.sample(samp, in.uv) : float4(0);
    if (hasNormals && nSample.a > 0.001) {
        N = normalize(nSample.xyz);
    } else {
        float2 noff = texel * 3.0;
        float tL = ollin_dof_depth(depthMap.sample(samp, in.uv - float2(noff.x, 0)));
        float tR = ollin_dof_depth(depthMap.sample(samp, in.uv + float2(noff.x, 0)));
        float tU = ollin_dof_depth(depthMap.sample(samp, in.uv - float2(0, noff.y)));
        float tD = ollin_dof_depth(depthMap.sample(samp, in.uv + float2(0, noff.y)));
        float3 dx = (abs(tR - t) < abs(tL - t))
            ? ollin_ssao_viewpos(in.uv + float2(noff.x, 0), tR, params) - P
            : P - ollin_ssao_viewpos(in.uv - float2(noff.x, 0), tL, params);
        float3 dy = (abs(tD - t) < abs(tU - t))
            ? ollin_ssao_viewpos(in.uv + float2(0, noff.y), tD, params) - P
            : P - ollin_ssao_viewpos(in.uv - float2(0, noff.y), tU, params);
        N = normalize(cross(dx, dy));
    }
    if (dot(N, -P) < 0.0) N = -N;                                  // ensure N faces the eye

    // The eye ray: from the origin through P under perspective; the constant view
    // axis under orthographic (every ortho eye ray is parallel, so normalize(P)
    // would bend the reflection differently across the image).
    bool persp = params[3].z > 0.5;
    float3 V = persp ? normalize(P) : float3(0.0, 0.0, -1.0);
    float3 R = reflect(V, N);                                      // mirror direction off the surface

    // Trace in SCREEN space along the ray's projection. The ray runs from P to P + R·maxDistance,
    // clipped to the near plane; project both ends to pixel coordinates and walk between them.
    // The stride and the hit test are detailed where they're used below; the hit is a
    // depth-interval *crossing* with a front-face check.
    float3 Pend = P + R * maxDistance;
    if (Pend.z > -near) Pend = P + R * ((-near - P.z) / R.z);       // clip to the near plane
    float2 res = 1.0 / texel;                                       // layer resolution in pixels
    float2 d0 = in.uv * res;
    float2 d1 = ollin_ssao_project(Pend, params) * res;
    float2 dd = d1 - d0;
    // Cover the WHOLE ray in ~`steps` coarse steps (the stride scales with the ray's pixel
    // span), so the reflection's REACH is resolution-independent. A fixed *pixel* budget would
    // truncate a long reflection at high resolution, cutting its far end into a flat-bottomed
    // capsule. The depth-interval test below tolerates the coarse stride; a binary search then
    // pins the crossing within the last stride. (Coarse-stride + refinement screen-space DDA,
    // written from the published technique; README Techniques.)
    float majorStep = max(abs(dd.x), abs(dd.y));                  // the ray's pixel span (DDA major axis)
    // Coarse step count: <= the budget, covers the ray. Floored at 4 so a SHORT ray (one
    // whose whole screen span is a pixel or two, e.g. a reflection heading nearly along
    // the view axis) is tested by several sub-pixel intervals instead of a single coarse
    // one: a single full-span interval effectively can't register a crossing, a dead zone
    // that punches pixel holes in view-aligned reflections.
    float nF = clamp(majorStep, min(4.0, float(steps)), float(steps));
    // Depth at the ray's ends (positive). Under perspective, depth along the screen
    // segment is hyperbolic in the fraction (the classic 1/z lerp); under
    // orthographic, screen position is linear in the world parameter and so is
    // depth, so the same 1/z lerp would misplace every crossing.
    float d0z = -P.z, d1z = -Pend.z;
    float invD0 = 1.0 / d0z, invD1 = 1.0 / d1z;

    float2 hitUV = float2(-1.0);
    float hitDist = 0.0;                                          // world distance the ray traveled to the hit
    bool hit = false;
    // The march starts HALF a stride out, not on the surface: an interval starting exactly
    // ON the receiver's own depth flips between hit and miss with any depth gradient across
    // a pixel (self-hit speckle). Half a stride is the exact bias that gives the first
    // interval the same start-to-width ratio (= 1) as every later one, so its self-hit
    // geometry matches the rest of the march, and a hit landing within the first stride
    // (a reflection right at the contact between an object and its mirror image) still
    // registers; skipping that stride entirely would detach every reflection about a
    // pixel from its object.
    float halfFrac = 0.5 / nF;
    float prevRayDepth = persp ? 1.0 / (invD0 + halfFrac * (invD1 - invD0))
                               : mix(d0z, d1z, halfFrac);        // ray depth + screen fraction, previous step
    float prevFrac = halfFrac;
    for (int i = 1; i <= int(nF); i++) {
        float frac = float(i) / nF;                              // fraction along the full screen segment
        float2 uv = (d0 + dd * frac) * texel;
        if (any(uv < 0.0) || any(uv > 1.0)) break;                // left the screen
        float rayDepth = persp ? 1.0 / (invD0 + frac * (invD1 - invD0))
                               : mix(d0z, d1z, frac);            // projection-correct ray depth (positive)
        float tS = ollin_dof_depth(depthMap.sample(samp, uv));
        if (tS >= 0.999) { prevRayDepth = rayDepth; prevFrac = frac; continue; }  // sky: advance
        float sceneDepth = near + tS * (far - near);              // = -vP.z
        // **Depth-INTERVAL crossing** (not a "near the ray line" distance): the ray's depth
        // spans [prevRayDepth, rayDepth] across this step; a hit is when the surface lies inside
        // that span (the ray genuinely *crosses* the surface depth), widened behind by
        // `thickness` (the assumed solid thickness, depth-relative). A crossing test rejects a
        // ray that merely grazes a silhouette beside an object, since it never crosses that depth.
        // Every stride is testable, including the first: the half-stride start above is the
        // self-hit guard (an interval anchored on the receiver's own depth would speckle).
        float dmin = min(prevRayDepth, rayDepth), dmax = max(prevRayDepth, rayDepth);
        if (dmax >= sceneDepth && dmin <= sceneDepth + thickness * sceneDepth) {
            // Binary-refine the crossing fraction within (prevFrac, frac] so the hit is precise
            // even when the coarse stride spans several pixels (at high resolution).
            float lo = prevFrac, hi = frac;
            for (int j = 0; j < 8; j++) {
                float mid = 0.5 * (lo + hi);
                float mt = ollin_dof_depth(depthMap.sample(samp, (d0 + dd * mid) * texel));
                float mRay = persp ? 1.0 / (invD0 + mid * (invD1 - invD0))
                                   : mix(d0z, d1z, mid);
                if (mt < 0.999 && mRay >= near + mt * (far - near)) hi = mid; else lo = mid;
            }
            float2 huv = (d0 + dd * hi) * texel;
            float ht = ollin_dof_depth(depthMap.sample(samp, huv));
            float4 nS = hasNormals ? normalMap.sample(samp, huv) : float4(0);
            if (nS.a > 0.001 && dot(R, nS.xyz) >= 0.0) { prevRayDepth = rayDepth; prevFrac = frac; continue; }  // back face
            float3 vP = ollin_ssao_viewpos(huv, ht, params);
            hitUV = huv; hitDist = length(vP - P); hit = true; break;
        }
        prevRayDepth = rayDepth; prevFrac = frac;
    }
    if (!hit) return float4(0.0);

    // Strength: a Schlick grazing term blended toward flat reflectivity by `fresnel`
    // (0 = an even mirror at every angle, 1 = reflective only at grazing angles), an edge fade
    // as the hit nears the screen border (hiding the screen-space cutoff), and a **distance
    // fade by how far the ray traveled to the hit**, physically motivated (a longer
    // reflection path scatters more, so the reflection weakens). It's also the lever that turns
    // the genuine grazing-angle stretch of a reflection into a natural taper instead of a hard,
    // full-strength elongated "cylinder". Fades over a fraction of `maxDistance`, so a near
    // reflection (an object's own mirror image) stays strong and the far stretch dissolves.
    float cosV = saturate(dot(N, -V));
    float schlick = pow(1.0 - cosV, 5.0);
    float fres = mix(1.0, schlick, saturate(fresnelAmt));
    float2 edge = min(hitUV, 1.0 - hitUV);
    float edgeW = smoothstep(0.0, max(1e-4, edgeFade), min(edge.x, edge.y));
    float distW = 1.0 - smoothstep(maxDistance * 0.35, maxDistance * 0.9, hitDist);
    float strength = saturate(intensity * fres * edgeW * distW);
    float3 refl = base.sample(samp, hitUV).rgb;
    // Firefly clamp: the contact seam foreshortens a surface's whole curve into a thin floor
    // band, so a small camera move shifts which source pixel each reflection samples by a lot,
    // and a reflected bright spot (a chrome surface catching a light) jitters into a flashing
    // streak. Cap the reflected highlight luminance: keep bright reflections, kill the blinding
    // fireflies. (Full temporal stability of this band wants TAA accumulation, a later lever.)
    float lum = ollin_luma(refl);
    refl *= lum > 4.0 ? 4.0 / lum : 1.0;
    return float4(refl * strength, strength);                      // premultiplied
}

// Screen-space reflections (pass 2 of 2): denoise the reflection layer and composite it over the
// base. A deterministic ray march leaves salt-and-pepper hit/miss speckle on curved and grazing
// surfaces (adjacent rays land on or miss the scene inconsistently). One depth-aware neighborhood
// pass cleans it two ways: a 3x3 conservative smoothing clamps each pixel into its same-surface
// neighbors' premultiplied range (removing an isolated outlier *without* blurring consistent
// reflection detail, edge-preserving unlike a plain blur), then the result blends toward a wider
// depth-weighted average by roughness for a glossy finish. Depth weighting keeps a reflection
// from bleeding across a silhouette onto another surface. The layer is premultiplied, so the
// averages composite cleanly. (The spatial companion to the temporal resolve; written from the
// published technique, README Techniques.) params[0].x = roughness; params[0].y = composite over
// base (1) or output the reflection alone (0, for the temporal path that composites later);
// params[1].xy = texel.
fragment float4 ollin_fx_ssr_resolve(PresentOut in [[stage_in]],
                                     texture2d<float> base [[texture(0)]],
                                     texture2d<float> reflTex [[texture(1)]],
                                     texture2d<float> depthMap [[texture(2)]],
                                     sampler samp [[sampler(0)]],
                                     constant float4 *params [[buffer(0)]]) {
    float roughness = params[0].x;
    bool composite = params[0].y > 0.5;
    float2 texel = params[1].xy;
    float4 baseColor = base.sample(samp, in.uv);

    float tc = ollin_dof_depth(depthMap.sample(samp, in.uv));
    float dGrad = fwidth(tc);                                  // depth change per pixel (the local surface slope)
    float4 c = reflTex.sample(samp, in.uv);
    // A *dense* (contiguous-texel) Gaussian whose radius grows with roughness. Density is
    // load-bearing: a strided kernel skips over the fine grazing-contact streaks and never
    // smooths them, so the blur reads every pixel out to the radius. Capped so the widest gloss
    // stays affordable as a single fullscreen pass.
    float radiusTexels = max(1.0, roughness * 8.0);
    int R = clamp(int(round(radiusTexels)), 1, 6);            // up to a 13x13 dense kernel
    float invTwoSigma2 = 1.0 / (2.0 * max(1.0, float(R) * 0.6) * max(1.0, float(R) * 0.6));
    float4 lo = c, hi = c, sum = c;                           // lo/hi for the conservative clamp, sum the average
    float wsum = 1.0;
    float lSum = ollin_luma(c.rgb), lSum2 = lSum * lSum, lN = 1.0;  // luma moments for the variance estimate
    for (int y = -R; y <= R; y++) {
        for (int x = -R; x <= R; x++) {
            if (x == 0 && y == 0) continue;
            float2 uv = clamp(in.uv + float2(float(x), float(y)) * texel, 0.0, 1.0);
            // Accept a neighbor on the *same* surface, rejecting a silhouette jump. The tolerance
            // follows the local depth slope (a grazing/curved surface changes depth fast across a
            // pixel, so a fixed threshold would wrongly reject its neighbors exactly where the
            // streaks are worst), so only a depth break much larger than the smooth gradient is cut.
            float expected = dGrad * length(float2(float(x), float(y))) + 0.01;
            if (abs(ollin_dof_depth(depthMap.sample(samp, uv)) - tc) > expected * 6.0) continue;
            float4 s = reflTex.sample(samp, uv);
            float w = exp(-float(x * x + y * y) * invTwoSigma2);
            sum += s * w; wsum += w;
            if (abs(x) <= 1 && abs(y) <= 1) { lo = min(lo, s); hi = max(hi, s); }  // 3x3 despeckle range
            float l = ollin_luma(s.rgb); lSum += l; lSum2 += l * l; lN += 1.0;
        }
    }
    float4 despeckled = clamp(c, lo, hi);                      // pull an outlier into its neighbors' range
    float4 avg = sum / wsum;
    // Blur toward the average where the local reflection is noisy (high luminance variance =
    // hit/miss speckle or grazing streaks) and stay sharp where it is consistent (real reflection
    // detail), plus a baseline gloss softening that grows with roughness. The adaptive term is
    // what cleans the noisy regions without smearing the crisp reflections.
    float mean = lSum / lN;
    float variance = max(0.0, lSum2 / lN - mean * mean);
    float noisiness = saturate(variance * 90.0);
    float4 refl = mix(despeckled, avg, max(saturate(roughness * 2.0), noisiness));
    if (!composite) return refl;                              // reflection alone (the temporal path composites later)
    float a = refl.a;                                          // premultiplied over the base
    return float4(refl.rgb + baseColor.rgb * (1.0 - a), a + baseColor.a * (1.0 - a));
}

// Screen-space reflections (temporal resolve): accumulate the reflection across frames to kill
// the contact-seam flicker. Where a curved surface foreshortens its reflection into a thin band,
// a small camera move shifts which source pixel each reflection samples by a lot, so a reflected
// highlight jitters into a flashing streak — temporal undersampling that no spatial filter
// removes. Reproject last frame's reflection by the camera's motion (reconstruct the receiver's
// world point, project it through the previous frame's view·projection to its previous uv),
// reject ghosting by clamping the history to the current reflection's local neighborhood, then
// blend as an exponential moving average. Reflection-only, so the base stays crisp. (Reprojection
// temporal accumulation with neighborhood clamping, written from the published technique; README
// Techniques.)
// params[0] = (texel.xy, alpha, hasHistory); params[2..3] = the depth-reconstruction camera
// geometry (so ollin_ssao_viewpos reads it unchanged); params[4..7] = the current inverse-view
// columns; params[8..11] = the previous view·projection columns.
fragment float4 ollin_fx_ssr_temporal(PresentOut in [[stage_in]],
                                      texture2d<float> reflTex [[texture(0)]],
                                      texture2d<float> depthMap [[texture(1)]],
                                      texture2d<float> history [[texture(2)]],
                                      sampler samp [[sampler(0)]],
                                      constant float4 *params [[buffer(0)]]) {
    float2 texel = params[0].xy;
    float alpha = params[0].z;                                    // history weight (0 = no accumulation)
    bool hasHistory = params[0].w > 0.5;
    float4 current = reflTex.sample(samp, in.uv);                 // this frame's premultiplied reflection
    if (!hasHistory || alpha <= 0.0) return current;

    // Reconstruct the receiver's view-space position, lift it to world with the current
    // inverse-view, then project it through the previous frame's view·projection to find where
    // this surface point sat last frame. A static camera makes the previous transform equal the
    // current one, so the reprojection is the identity (the history aligns exactly).
    float t = ollin_dof_depth(depthMap.sample(samp, in.uv));
    if (t >= 0.999) return current;                              // background carries no reflection
    float3 P = ollin_ssao_viewpos(in.uv, t, params);
    float4x4 invView = float4x4(params[4], params[5], params[6], params[7]);
    float4x4 prevVP  = float4x4(params[8], params[9], params[10], params[11]);
    float4 clip = prevVP * (invView * float4(P, 1.0));
    if (clip.w <= 0.0) return current;                           // behind the previous camera
    float2 ndc = clip.xy / clip.w;
    float2 prevUV = float2(ndc.x * 0.5 + 0.5, -ndc.y * 0.5 + 0.5); // Metal top-down framebuffer uv
    if (any(prevUV < 0.0) || any(prevUV > 1.0)) return current;  // disoccluded / off last frame

    // Neighborhood clamp (reject ghosting): bound the reprojected history to the min/max of the
    // current reflection's 3x3 neighborhood (premultiplied RGBA). A fast move that lands a stale
    // reflection here is pulled back toward what the surface now reflects, so it can't trail.
    float4 lo = current, hi = current;
    for (int y = -1; y <= 1; y++) {
        for (int x = -1; x <= 1; x++) {
            float4 s = reflTex.sample(samp, in.uv + float2(float(x), float(y)) * texel);
            lo = min(lo, s); hi = max(hi, s);
        }
    }
    float4 hist = clamp(history.sample(samp, prevUV), lo, hi);
    return mix(current, hist, alpha);                            // exponential moving average
}

// Screen-space reflections (composite): lay the temporally-accumulated reflection over the base.
// The history holds the (possibly half-resolution) accumulated reflection; sampling it bilinearly
// upsamples it into the full-resolution base. Premultiplied over. params[1].xy = texel.
fragment float4 ollin_fx_ssr_composite(PresentOut in [[stage_in]],
                                       texture2d<float> base [[texture(0)]],
                                       texture2d<float> history [[texture(1)]],
                                       sampler samp [[sampler(0)]],
                                       constant float4 *params [[buffer(0)]]) {
    float4 baseColor = base.sample(samp, in.uv);
    float4 refl = history.sample(samp, in.uv);                   // bilinear: upsamples a half-res layer
    float a = refl.a;
    return float4(refl.rgb + baseColor.rgb * (1.0 - a), a + baseColor.a * (1.0 - a));
}

// Depth-aware resolve of the MSAA mesh-normal G-buffer, in place of a hardware box-average.
// A plain average is right at a mesh-vs-*background* silhouette (the background
// samples contribute the cleared zero, so the average is just the front normal scaled by
// coverage, renormalising back to it: the smooth coverage that fixed the edge flicker). But
// at an *internal* silhouette (a near box's edge against a farther box) both surfaces cover
// some of the N samples, and a box-average blends the front and back normals into a tilted
// one that varies along the edge as the coverage pattern shifts, tilting the AO hemisphere
// into a dashed occlusion line. So average **only the front surface's** samples: take the
// nearest covered sample's depth, then mean the normals of samples within half the covered
// depth span of it (scale-free: a single slanted face has a tiny span so all its samples
// count; two surfaces split at the midpoint, so the far one drops out). The output matches
// the scene depth the SSAO reconstructs position from (resolved to the nearest sample,
// the front surface), so normal and position stay consistent at the edge. Coverage is stored in alpha
// (front-sample count / N); a pixel no mesh covered stays at the cleared zero, and the AO
// falls back to depth reconstruction there.
fragment float4 ollin_mesh_normal_resolve(float4 pos [[position]],
                                          texture2d_ms<float> normalMS [[texture(0)]],
                                          depth2d_ms<float> depthMS [[texture(1)]]) {
    uint2 c = uint2(pos.xy);
    uint n = normalMS.get_num_samples();
    float minD = 1.0, maxD = 0.0;
    bool any = false;
    for (uint s = 0; s < n; s++) {
        if (normalMS.read(c, s).a > 0.5) {                         // a covered (mesh) sample
            float d = depthMS.read(c, s);
            minD = min(minD, d); maxD = max(maxD, d); any = true;
        }
    }
    if (!any) return float4(0.0);                                  // no mesh here → cleared
    // Front surface only. The slack takes one face's own rounding, and is a share of
    // the depth where the depth is small, or far away it would take both surfaces.
    float thresh = maxD - (maxD - minD) * 0.5 - min(1e-6, 1e-4 * maxD);
    float3 nsum = float3(0.0);
    float cov = 0.0;
    for (uint s = 0; s < n; s++) {
        float4 v = normalMS.read(c, s);
        if (v.a > 0.5 && depthMS.read(c, s) >= thresh) { nsum += v.xyz; cov += 1.0; }
    }
    // Store coverage-scaled (sum / N), the convention the hardware box average uses, so the
    // magnitude ramps smoothly with coverage (the SSAO renormalises the direction on read, so
    // this is equivalent there); the only difference from the box average is that a farther
    // surface's samples are excluded, which is the whole point.
    return float4(nsum / float(n), cov / float(n));
}

// The mover-velocity pass is multisampled like the color it serves, and this
// resolves it by the nearest sample: a pixel a mover covers at all, however
// little, carries the mover's motion, which is the pixel the nearest-sample depth
// resolve already places on the mover, so the blur's depth and its velocity
// agree at every edge and the mover's partial color there streaks with it. A
// single-sample pass took the background's motion wherever the pixel's center
// fell outside the mover, and the mover's share of that pixel stayed sharp
// (about 1% of a 24-pixel box's light on its leading side, measured
// 2026-10-08). The nearest sample of a pixel nothing covered holds the cleared
// sentinel, as does one an occluder's depth-only draw won, so both keep the
// camera's own motion in the fills that read this.
fragment float4 ollin_mesh_velocity_resolve(float4 pos [[position]],
                                            texture2d_ms<float> velocityMS [[texture(0)]],
                                            depth2d_ms<float> depthMS [[texture(1)]]) {
    uint2 c = uint2(pos.xy);
    uint n = velocityMS.get_num_samples();
    uint nearest = 0;
    float nearestDepth = depthMS.read(c, 0);
    for (uint s = 1; s < n; s++) {
        float d = depthMS.read(c, s);
        if (d > nearestDepth) { nearestDepth = d; nearest = s; }
    }
    return velocityMS.read(c, nearest);
}

// MARK: - Deferred ray-traced reflections (trace + temporal accumulation)
//
// The anti-aliased form of the ray-traced reflection: one ray per pixel is a sharp
// point sample of the reflected scene, so a reflected silhouette (a pillar's base
// meeting its mirror image on a polished floor, the "reflection horizon") lands as a
// 1px-hard edge no spatial filter can soften. The fix is stochastic supersampling:
// jitter each pixel's reflection ray within the pixel footprint (plus a small cone by
// the surface roughness) and integrate: across frames on the live path (this trace +
// the temporal resolve below, the same reprojection + neighborhood-clamp + EMA scheme
// as the screen-space-reflection temporal), or within one frame on the historyless
// export path (an N-ray average, deterministic, snapshot-stable). Inputs are the
// dedicated reflection G-buffer (world normal + metal/rough + its own depth); the hit
// shading is the shared `ollin_rt_reflection_trace`, so inline and deferred reflections
// can't drift. Output is premultiplied by hit coverage (miss = 0), so the accumulated
// alpha carries the scene-vs-environment blend the mesh fragment composites with.

#if OLLIN_RT_SHADOWS
// Per-pixel, per-index 2D jitter in [-0.5, 0.5]²: an R2 low-discrepancy step by the
// frame/sample index, phase-rotated per pixel (hash12) so neighboring pixels sample
// different phases, so the temporal clamp's 3×3 box brackets an edge immediately.
// Pure function of (pixel, index): deterministic, so export reproduces bit-exactly.
static inline float2 ollin_rt_reflect_jitter(float2 px, float n) {
    const float2 R2 = float2(0.7548776662, 0.5698402910);
    float2 seq = fract(n * R2);
    float2 rot = float2(hash12(px), hash12(px + 17.31));
    return fract(seq + rot) - 0.5;
}

// The lobe's own random pair, in [0, 1)^2 and decorrelated from the footprint jitter
// above (a different per-pixel phase), so the two sub-samplings never march together.
static inline float2 ollin_rt_lobe_random(float2 px, float n) {
    const float2 R2 = float2(0.7548776662, 0.5698402910);
    float2 seq = fract((n + 0.5) * R2);
    float2 rot = float2(hash12(px + 41.17), hash12(px + 93.73));
    return fract(seq + rot);
}

// How many rays one pixel gathers: its own, and the rest from the ring around it. Eight
// against four takes that measured error from 2.4% to 2.2% and the grain down with it;
// twelve buys a third as much again for half as much more work, so eight.
#define OLLIN_RT_RESOLVE_TAPS 8

// One microfacet normal drawn from the GGX distribution of *visible* normals, in the
// surface's tangent frame (z = the normal). Written from the published routine: stretch
// the view into the hemisphere configuration, sample the projected disc uniformly with
// the far half sheared to the visible crescent, lift back onto the hemisphere, and
// unstretch. `alpha` is the linear roughness (perceptual squared).
//
// The distribution is drawn from whole. Narrowing it toward its center is the published
// answer to the noise in its tail, and it was tried here (`r = sqrt(u1 * (1 - bias))`,
// whose changed normalization the estimator below absorbs on its own): measured against a
// 256-ray reference it makes the picture quieter and *less* right, 2.4% error unbiased
// against 4.5% at 0.4 and 6.2% at 0.7, where not having the feature at all is 7.0%. That
// trade was made for a budget of one ray at half resolution; this path spends four times
// as many and clamps the path's roughness instead, so it keeps the honest lobe.
static inline float3 ollin_rt_sample_vndf(float3 Ve, float alpha, float u1, float u2) {
    float3 Vh = normalize(float3(alpha * Ve.x, alpha * Ve.y, Ve.z));
    float lensq = Vh.x * Vh.x + Vh.y * Vh.y;
    float3 T1 = lensq > 0.0 ? float3(-Vh.y, Vh.x, 0.0) * rsqrt(lensq) : float3(1.0, 0.0, 0.0);
    float3 T2 = cross(Vh, T1);
    float r = sqrt(u1);
    float phi = 2.0 * 3.14159265 * u2;
    float t1 = r * cos(phi);
    float t2 = r * sin(phi);
    float s2 = 0.5 * (1.0 + Vh.z);
    t2 = (1.0 - s2) * sqrt(max(0.0, 1.0 - t1 * t1)) + s2 * t2;
    float3 Nh = t1 * T1 + t2 * T2 + sqrt(max(0.0, 1.0 - t1 * t1 - t2 * t2)) * Vh;
    return normalize(float3(alpha * Nh.x, alpha * Nh.y, max(0.0, Nh.z)));
}

// The density that routine draws a *reflected direction* with, for a surface facing `n`
// seen from `V`: the visible-normal density divided by the reflection operator's
// Jacobian, which leaves G1(V)·D(H) / (4·N·V). The resolve needs it for a neighbor's ray,
// and the same expression serves the neighbor's own weight, so the two cannot drift.
static inline float ollin_rt_lobe_pdf(float3 n, float3 V, float3 L, float rough) {
    float3 H = normalize(V + L);
    float NoH = max(dot(n, H), 0.0);
    float NoV = max(dot(n, V), 1e-4);
    return ollin_pbr_G1_SmithGGX(NoV, rough) * ollin_pbr_D_GGX(NoH, rough) / (4.0 * NoV);
}

// The trace's two attachments: the radiance it found, and the ray it sent. The second is
// read only by the glossy resolve, which reuses a neighbor's ray as one more sample of
// this pixel's own lobe, and needs to know both where that ray pointed and how far it
// reached (a hit close by is seen from a different angle one pixel over; a miss carries
// no distance, so its direction is the whole story).
struct RTReflectTraceOut {
    float4 color [[color(0)]];
    float4 ray   [[color(1)]];   // xyz = world direction, w = hit distance (0 = miss)
};

// params[0] = (texel.xy, sample count, jitter seed). Textures/buffers mirror the lit
// mesh fragment's reflection bindings (IBL cubes at 4/5, accel at 3, mesh at 6/7, the
// LTC amp table at 9, feeding the hit shade's exact area-light diffuse).
fragment RTReflectTraceOut ollin_rt_reflect_trace(PresentOut in [[stage_in]],
                                       texture2d<float> normalTex [[texture(0)]],
                                       // Whether a texel is worth a ray at all is stored in the
                                       // normal's alpha flag, so this is read only by the
                                       // glossy lobe, which needs the roughness to know how
                                       // wide to spread.
                                       texture2d<float> materialTex [[texture(1)]],
                                       depth2d<float> depthTex [[texture(2)]],
                                       texturecube<float> irradianceTex [[texture(4)]],
                                       texturecube<float> prefilterTex [[texture(5)]],
                                       texture2d<float> ltcAmp [[texture(9)]],
                                       texture2d_array<float> iesProfiles [[texture(10)]],
                                       texture2d_array<float> cookies [[texture(11)]],
                                       // The sheen table, at the same slot every mesh
                                       // carrier binds it: a hit whose surface has sheen
                                       // reads its directional albedo here.
                                       texture2d<float> sheenLUT [[texture(12)]],
                                       // The GI probe atlases (the lit carriers' 13/14/15
                                       // binding), so a surface seen in a deferred-traced
                                       // mirror carries the same bounce light as its
                                       // direct view; never-sampled stand-ins while the
                                       // field is inactive (`light.giOrigin.w` gates).
                                       texture2d<float> giIrradianceTex [[texture(13)]],
                                       texture2d<float> giDepthTex [[texture(14)]],
                                       texture2d<float> giOffsetsTex [[texture(15)]],
                                       sampler samp [[sampler(0)]],
                                       constant float4 *params [[buffer(0)]],
                                       constant OllinLighting &light [[buffer(1)]],
                                       constant Uniforms3D &u [[buffer(2)]],
                                       instance_acceleration_structure accel [[buffer(3)]],
                                       const device OllinMeshVertex *verts [[buffer(6)]],
                                       const device uint *geoOffsets [[buffer(7)]]) {
    // This fragment's one ray query, handed to every ray it traces.
    OllinRayQuery rtQuery;
    // The G-buffer holds per-pixel surface data, so every read is nearest-filtered,
    // like the depth: a bilinear read at a geometry edge blends two surfaces' normals
    // (and materials) against a depth that picks one of them, and the reconstructed
    // reflection ray then leaves one surface's point in the other's direction.
    constexpr sampler dsamp(filter::nearest);
    float4 nrm = normalTex.sample(dsamp, in.uv);
    // The G-buffer's alpha carries both halves of the question: a surface is here, and
    // it is smooth enough to be worth a ray (past ~0.55 roughness the mesh fragment's
    // glossy blend lands wholly on the prefiltered environment, so the traced value
    // would go unused). The same flag guides the half-size layer's upsample.
    RTReflectTraceOut out;
    out.color = float4(0.0);
    out.ray = float4(0.0);
    if (nrm.a < 0.5) return out;
    float d = depthTex.sample(dsamp, in.uv);
    if (ollin_depth_is_backdrop(d)) return out;
    float3 n = normalize(nrm.xyz);
    constexpr sampler cubeSamp(filter::linear, mip_filter::linear, address::clamp_to_edge);
    float cs = cos(light.iblRotation), sn = sin(light.iblRotation);
    float3x3 rot = float3x3(float3(cs, 0.0, -sn), float3(0.0, 1.0, 0.0), float3(sn, 0.0, cs));
    float2 texel = params[0].xy;
    int samples = max(1, int(params[0].z));
    float seed = params[0].w;
    float3 eye = light.cameraPosition.xyz;
    // This pixel's own point on the surface, and with the normal the tangent plane
    // every jittered sample below has to land on.
    float2 ndc0 = float2(in.uv.x * 2.0 - 1.0, 1.0 - in.uv.y * 2.0);
    float4 wp0 = u.inverseViewProjection * float4(ndc0, d, 1.0);
    float3 P0 = wp0.xyz / wp0.w;
    float4 acc = float4(0.0);
    for (int s = 0; s < samples; s++) {
        // Pixel-footprint jitter: take the ray through a sub-pixel offset of this
        // pixel, meet the surface with it, and reflect it there, so what gets
        // supersampled is the *reflected* image.
        //
        // Meeting the tangent plane is the load-bearing half. Unprojecting the
        // jittered position at this pixel's own depth (the obvious form) lands on the
        // plane of constant depth instead, which cuts through the surface at every
        // oblique angle: about half of those points fall *under* a mirror floor, and a
        // ray that starts under the floor finds its underside a hair away rather than
        // the scene above it. That form loses energy wherever the view grazes, and it
        // loses more of it the wider the footprint is: at half size it costs about 15%
        // of the mirror image.
        float2 j = ollin_rt_reflect_jitter(in.position.xy, seed + float(s));
        float2 uvj = in.uv + j * texel;
        float2 ndc = float2(uvj.x * 2.0 - 1.0, 1.0 - uvj.y * 2.0);
        float4 wp = u.inverseViewProjection * float4(ndc, d, 1.0);
        float3 dir = normalize(wp.xyz / wp.w - eye);   // the ray through the jittered position
        float slope = dot(dir, n);                     // edge-on: keep the pixel's own point
        float3 P = abs(slope) > 1e-4 ? eye + dir * (dot(P0 - eye, n) / slope) : P0;
        float3 R = reflect(dir, n);
        // The roughness spread, when the sketch asked for it (`glossyReflections()`). A
        // mirror sends every ray one way, so one ray describes it; a rougher surface
        // sends each ray a slightly different way, and what it shows is the average. So
        // the ray leaves along a microfacet drawn from the surface's own distribution
        // instead of along the mirror direction, and the resolve beside this pass gathers
        // the neighbors' rays back into that average. At roughness near zero the drawn
        // microfacet *is* the normal, so a polished surface keeps its mirror ray.
        //
        // Off (the default), glossiness stays with the mesh fragment's blend toward the
        // prefiltered environment: one ray cannot blur, and a spread one with nothing to
        // gather it reads as sparkle.
        float lobeRough = 0.0;
        if (light.rtReflectionGloss > 0.0) {
            float rough = clamp(materialTex.sample(dsamp, in.uv).g, 0.02, 1.0);
            // The cone this one ray stands for. Every surface it meets is widened to at
            // least this rough, which is what keeps the speckle out (see
            // `ollin_rt_reflection_trace`); a *fraction* of the width was measured and
            // leaves it in.
            lobeRough = rough;
            float3 V = -dir;
            float3 t0 = abs(n.z) < 0.999 ? normalize(cross(float3(0.0, 0.0, 1.0), n))
                                         : float3(1.0, 0.0, 0.0);
            float3 t1 = cross(n, t0);
            float3 Vt = float3(dot(V, t0), dot(V, t1), dot(V, n));
            float2 uv2 = ollin_rt_lobe_random(in.position.xy, seed + float(s));
            float3 Ht = ollin_rt_sample_vndf(Vt, rough * rough, uv2.x, uv2.y);
            float3 H = Ht.x * t0 + Ht.y * t1 + Ht.z * n;
            float3 Lw = reflect(dir, H);
            // A microfacet can turn the ray under its own surface. That direction carries
            // no reflection, so keep the mirror ray rather than tracing into the floor.
            if (dot(Lw, n) > 1e-3) { R = Lw; }
        }
        float hitT = 0.0;
        acc += ollin_rt_reflection_trace(P, n, R, accel, rtQuery, verts, geoOffsets, light,
                                         irradianceTex, prefilterTex, cubeSamp, rot, ltcAmp,
                                         iesProfiles, cookies, sheenLUT,
                                         giIrradianceTex, giDepthTex, giOffsetsTex, &hitT,
                                         lobeRough);
        out.ray = float4(R, hitT);
    }
    out.color = acc / float(samples);
    return out;
}

// MARK: - The glossy reflection's neighborhood resolve
//
// One ray per pixel samples a wide lobe badly: the picture is right on average and wrong
// everywhere, which reads as glitter. The fix is not more rays but the neighbors' rays.
// Every pixel around this one sent a ray of its own into a lobe that overlaps this
// pixel's, so each of those is a sample of this pixel's integral too, once it is
// re-weighted for the surface *here*: how likely this surface was to send a ray that way,
// over how likely the neighbor's surface was to send the one it did. Summing the weighted
// radiance and dividing by the summed weights (rather than by the count) is what keeps
// the result unbiased when the neighbors differ in roughness or face a different way, and
// it is what lets the weights carry any constant at all, since a constant cancels.
//
// Two properties fall out of the weight rather than out of a rule: a polished pixel gives
// a neighbor's off-lobe ray a weight near zero, so a mirror resolves to its own ray and
// stays sharp; and a rough pixel spreads its weights over the whole neighborhood, which
// is exactly where the averaging is wanted. Written from the published technique (the
// stochastic screen-space reflection resolve); see ATTRIBUTION.md Techniques.
//
// params[0] = (texel.xy, tap radius in texels, the share of the running average this pass
// carries; 0 = write the resolve as it stands, the live path's single pass). params[1] =
// (the eye, 1 while a running average stands in texture 5). params[4..7] = the inverse
// view-projection's columns.
fragment float4 ollin_rt_reflect_resolve(PresentOut in [[stage_in]],
                                         texture2d<float> traced [[texture(0)]],
                                         texture2d<float> rays [[texture(1)]],
                                         texture2d<float> normalTex [[texture(2)]],
                                         texture2d<float> materialTex [[texture(3)]],
                                         depth2d<float> depthTex [[texture(4)]],
                                         texture2d<float> accum [[texture(5)]],
                                         sampler samp [[sampler(0)]],
                                         constant float4 *params [[buffer(0)]]) {
    constexpr sampler dsamp(filter::nearest, address::clamp_to_edge);
    float2 texel = params[0].xy;
    float radius = params[0].z;
    float share = params[0].w;
    float3 eye = params[1].xyz;
    float4x4 invVP = float4x4(params[4], params[5], params[6], params[7]);
    float4 prior = params[1].w > 0.5 ? accum.sample(dsamp, in.uv) : float4(0.0);

    float4 nrm = normalTex.sample(dsamp, in.uv);
    float d = depthTex.sample(dsamp, in.uv);
    // No traced reflection stands behind this texel (no surface, or one too rough to be
    // worth a ray): the layer is zero here and the lit fragment falls back to the
    // environment, exactly as it does for the mirror path.
    if (nrm.a < 0.5 || ollin_depth_is_backdrop(d)) { return prior; }

    float3 n = normalize(nrm.xyz);
    float rough = clamp(materialTex.sample(dsamp, in.uv).g, 0.02, 1.0);
    float2 ndc = float2(in.uv.x * 2.0 - 1.0, 1.0 - in.uv.y * 2.0);
    float4 wp = invVP * float4(ndc, d, 1.0);
    float3 P = wp.xyz / wp.w;
    float3 V = normalize(eye - P);

    // The taps: this pixel's own ray, which can never be rejected, and the rest on a circle
    // turned by a per-pixel angle so the pattern never lines up into a grain.
    float ang = hash12(in.position.xy) * 6.2831853;
    float step = 6.2831853 / float(OLLIN_RT_RESOLVE_TAPS - 1);
    float4 sum = float4(0.0);
    float wsum = 0.0;
    for (int k = 0; k < OLLIN_RT_RESOLVE_TAPS; k++) {
        float2 off = float2(0.0);
        if (k > 0) {
            float a = ang + float(k) * step;
            off = float2(cos(a), sin(a)) * radius;
        }
        float2 uvk = in.uv + off * texel;
        float4 gk = normalTex.sample(dsamp, uvk);
        float dk = depthTex.sample(dsamp, uvk);
        if (gk.a < 0.5 || ollin_depth_is_backdrop(dk)) { continue; }   // that neighbor sent no ray
        float4 rk = rays.sample(dsamp, uvk);
        float3 Lk = rk.xyz;
        if (dot(Lk, Lk) < 1e-6) { continue; }
        Lk = normalize(Lk);
        // Where the neighbor's ray went, seen from *here*. A ray that hit something near
        // by leaves at a different angle from one pixel over, so reuse the point it found
        // rather than the direction it took; a ray that met nothing has only a direction.
        float3 L = Lk;
        float3 nk = normalize(gk.xyz);
        float roughK = clamp(materialTex.sample(dsamp, uvk).g, 0.02, 1.0);
        float2 ndck = float2(uvk.x * 2.0 - 1.0, 1.0 - uvk.y * 2.0);
        float4 wpk = invVP * float4(ndck, dk, 1.0);
        float3 Pk = wpk.xyz / wpk.w;
        if (rk.w > 0.0) {
            float3 toHit = Pk + Lk * rk.w - P;
            if (dot(toHit, toHit) > 1e-8) { L = normalize(toHit); }
        }
        float NoL = dot(n, L);
        if (NoL <= 1e-4) { continue; }               // below this surface's horizon
        float3 H = normalize(V + L);
        float pdf = ollin_rt_lobe_pdf(nk, normalize(eye - Pk), Lk, roughK);
        // The weight the split-sum's prefiltered radiance is an average under (the
        // distribution times the cosine), over the density the neighbor drew its ray with.
        float w = ollin_pbr_D_GGX(max(dot(n, H), 0.0), rough) * NoL / max(pdf, 1e-8);
        sum += traced.sample(dsamp, uvk) * w;
        wsum += w;
    }
    // The own tap can only fail its own tests where nothing was traced at all, which the
    // early-out above already answered; the guard is for the arithmetic, not for a case.
    float4 resolved = wsum > 1e-12 ? sum / wsum : traced.sample(dsamp, in.uv);
    return share > 0.0 ? prior + resolved * share : resolved;
}
#endif

// Temporal resolve for the deferred reflection: reproject last frame's accumulation by
// the camera's motion, rein the history in with a variance-clipping box (mean plus or
// minus gamma sigma of the current 5x5 neighborhood, the moment-based form), blend as
// an exponential moving average, reconstructing the world point from the reflection
// G-buffer's own full-precision depth through the current inverse view-projection (no
// normalized-depth camera geometry needed). Both the box width and the blend follow
// the pixel's own reprojected motion: a still pixel earns a wide box and a longer
// memory, so the jittered single-ray trace converges to the supersampled reflection;
// a moving one falls back to a tight box and the base blend, degrading toward the
// single-ray look.
// params[0] = (texel.xy, alpha, hasHistory); params[4..7] = the current inverse
// view-projection columns; params[8..11] = the previous view·projection columns.
fragment float4 ollin_rt_reflect_temporal(PresentOut in [[stage_in]],
                                          texture2d<float> traced [[texture(0)]],
                                          depth2d<float> depthTex [[texture(1)]],
                                          texture2d<float> history [[texture(2)]],
                                          sampler samp [[sampler(0)]],
                                          constant float4 *params [[buffer(0)]]) {
    float2 texel = params[0].xy;
    float alpha = params[0].z;
    bool hasHistory = params[0].w > 0.5;
    float4 current = traced.sample(samp, in.uv);
    if (!hasHistory || alpha <= 0.0) return current;
    constexpr sampler dsamp(filter::nearest);
    float d = depthTex.sample(dsamp, in.uv);
    if (ollin_depth_is_backdrop(d)) return current;   // background carries no reflection
    float2 ndc = float2(in.uv.x * 2.0 - 1.0, 1.0 - in.uv.y * 2.0);
    float4x4 invVP = float4x4(params[4], params[5], params[6], params[7]);
    float4x4 prevVP = float4x4(params[8], params[9], params[10], params[11]);
    float4 wp = invVP * float4(ndc, d, 1.0);
    float4 clip = prevVP * float4(wp.xyz / wp.w, 1.0);
    if (clip.w <= 0.0) return current;            // behind the previous camera
    float2 pndc = clip.xy / clip.w;
    float2 prevUV = float2(pndc.x * 0.5 + 0.5, 0.5 - pndc.y * 0.5); // Metal top-down uv
    if (any(prevUV < 0.0) || any(prevUV > 1.0)) return current;    // disoccluded / off-frame
    // Variance clipping (the moment-based box, not a min/max clamp): a min/max box
    // re-injects the current frame's own noise into the history every frame, which on a
    // one-ray glossy layer holds the accumulation at the single-frame speckle forever
    // (measured: the standing grain doubles and the pattern decorrelates every frame).
    // The mean-and-sigma box scales itself: wide where the trace is noisy, so the
    // average can build, and tight on a smooth mirror, where a ghost would show.
    // 5x5 moments, not 3x3: the glossy layer's energy is sparse (a firefly every few
    // pixels), and a window that catches none reads sigma 0, collapsing the box to a
    // point that crushes the history there every frame.
    float4 m1 = float4(0.0), m2 = float4(0.0);
    for (int y = -2; y <= 2; y++) {
        for (int x = -2; x <= 2; x++) {
            float4 s = traced.sample(samp, in.uv + float2(float(x), float(y)) * texel);
            m1 += s; m2 += s * s;
        }
    }
    float4 mu = m1 / 25.0;
    float4 sigma = sqrt(max(m2 / 25.0 - mu * mu, 0.0));
    // How far this pixel reprojected, in texels. Still pixels earn a wide box and a
    // longer memory; a moving one falls back to the tight box and the base blend. The
    // 0.75-texel dead band keeps temporal AA's sub-pixel jitter from reading as motion.
    float motion = length((in.uv - prevUV) / texel);
    float still = 1.0 - saturate((motion - 0.75) / 1.5);
    float gamma = mix(1.0, 6.0, still);
    float4 lo = mu - gamma * sigma;
    float4 hi = mu + gamma * sigma;
    // Clip toward the box center rather than clamp per component (a clamp collects
    // rejected history in the box corners and tints it).
    // Color channels only: alpha is near constant, so its sigma-sized extent would
    // crush every channel toward the current mean through the shared scale.
    float4 hist = history.sample(samp, prevUV);
    float3 center = 0.5 * (hi.rgb + lo.rgb);
    float3 extent = 0.5 * (hi.rgb - lo.rgb) + 1e-5;
    float3 v = hist.rgb - center;
    float3 unit = abs(v / extent);
    float ma = max(max(unit.x, unit.y), unit.z);
    if (ma > 1.0) { hist.rgb = center + v / ma; }
    // A still pixel keeps four times more of its history (0.88 becomes 0.97), which is
    // what carries a one-ray trace to the export's finish; motion returns to the base.
    float alphaEff = 1.0 - (1.0 - alpha) * mix(1.0, 0.25, still);
    return mix(current, hist, alphaEff);          // exponential moving average
}

// MARK: - Temporal anti-aliasing (the 3D path's whole-frame accumulation)
//
// The frame-wide form of the accumulation the reflection passes already do:
// the 3D projection carries a sub-pixel jitter that changes every frame, and
// this resolve folds the jittered renders into a running average, so edges
// refine past what the fixed MSAA sample positions can express. History is
// reprojected by the camera's motion (per-pixel depth through the previous
// frame's *unjittered* view·projection, which is also what removes the jitter
// from the history's frame of reference), rectified against the current 3x3
// neighborhood, and blended as an adaptive exponential moving average.
// Written from the published treatments (jittered temporal supersampling with
// neighborhood rectification, moment-based history clipping, the
// luminance-compressed blend); see ATTRIBUTION.md Techniques.

// RGB <-> YCoCg, the rectification box's color basis: local contrast lives
// almost entirely in luma, so an axis-aligned box in YCoCg hugs an edge's
// color distribution where the same box in RGB leaves diagonal slack for a
// stale history to hide in.
static inline float3 ollin_taa_ycocg(float3 c) {
    return float3( 0.25 * c.r + 0.5 * c.g + 0.25 * c.b,
                   0.5  * c.r             - 0.5  * c.b,
                  -0.25 * c.r + 0.5 * c.g - 0.25 * c.b);
}
static inline float3 ollin_taa_rgb(float3 c) {
    return float3(c.x + c.y - c.z, c.x + c.z, c.x - c.y - c.z);
}

// Luminance-compressed YCoCg (alpha is blended linearly): the blend runs on
// x/(1+luma) so one HDR spark cannot dominate the average and flash. The
// average of compressed values weights samples by 1/(1+luma), and the inverse
// (1/(1-luma')) restores the range afterward.
static inline float4 ollin_taa_compress(float4 c) {
    float3 y = ollin_taa_ycocg(max(c.rgb, 0.0));
    return float4(y / (1.0 + y.x), c.a);
}
static inline float4 ollin_taa_decompress(float4 c) {
    float3 y = c.xyz / max(1.0 - c.x, 1e-4);
    return float4(ollin_taa_rgb(y), c.a);
}

// Clip toward the box center (not a per-component clamp, which collects
// rejected history in the box corners): scale the center-to-history vector
// back until it sits on the box face.
static inline float4 ollin_taa_clip(float4 lo, float4 hi, float4 p) {
    float4 center = 0.5 * (hi + lo);
    float4 extent = 0.5 * (hi - lo) + 1e-5;
    float4 v = p - center;
    float4 unit = abs(v / extent);
    float ma = max(max(unit.x, unit.y), max(unit.z, unit.w));
    return ma > 1.0 ? center + v / ma : p;
}

// Catmull-Rom history resampling via 9 bilinear fetches (the separable weights
// collapse the 4x4 footprint onto a 3x3 of taps). Bilinear alone convolves a
// tent filter into the history every frame and the accumulation goes soft in a
// few dozen frames; the negative lobes keep it sharp under repeated resampling.
// Resampled in linear light and held to its 2x2 footprint (below). The
// compressed-space resample the published treatments suggest was measured
// here (2026-10-18, the sky's sun under a turning camera, off the live loop)
// and left out: in that space every pixel the jittered disc touches at all
// blends to white, and a disc about six pixels across came back a whole ring
// wider (58 pixels lit against 32) where the linear form keeps its size (42,
// the jitter's soft edge). Measured again 2026-11-05 over sixteen turn rates,
// with every tap compressed before it is weighted: that form follows the
// disc's true place more closely and wraps the whole disc in a soft skirt
// (1.41 to 1.83 times the plain area held to the footprint, 1.78 to 2.07
// unheld), so the linear form stays. What it costs: a pixel the disc covers by
// any fraction is still many times its sky in linear light, so the resolved
// disc is every pixel the true disc touches, one pixel longer along the turn,
// and its centroid is off the true place by half a pixel minus the turn's
// fraction of one (+0.33 to -0.47 px, zero on average, the size of the plain
// frame's own snap to the grid). The numbers are with the test.
static inline float4 ollin_taa_history(texture2d<float> tex, sampler samp,
                                       float2 uv, float2 texel) {
    float2 pos = uv / texel;
    float2 center = floor(pos - 0.5) + 0.5;
    float2 f = pos - center;
    float2 f2 = f * f, f3 = f2 * f;
    float2 w0 = f2 - 0.5 * (f3 + f);
    float2 w1 = 1.5 * f3 - 2.5 * f2 + 1.0;
    float2 w3 = 0.5 * (f3 - f2);
    float2 w2 = 1.0 - w0 - w1 - w3;
    float2 w12 = w1 + w2;
    float2 tc0 = (center - 1.0) * texel;
    float2 tc12 = (center + w2 / w12) * texel;
    float2 tc3 = (center + 2.0) * texel;
    // Every tap names level 0. The resolve calls this only after it has sent the
    // disoccluded pixels home, so the quad is already broken here, and the history
    // front is full size: there is no other level to reach for.
    float4 h = tex.sample(samp, float2(tc0.x,  tc0.y),  level(0.0)) * (w0.x  * w0.y)
             + tex.sample(samp, float2(tc12.x, tc0.y),  level(0.0)) * (w12.x * w0.y)
             + tex.sample(samp, float2(tc3.x,  tc0.y),  level(0.0)) * (w3.x  * w0.y)
             + tex.sample(samp, float2(tc0.x,  tc12.y), level(0.0)) * (w0.x  * w12.y)
             + tex.sample(samp, float2(tc12.x, tc12.y), level(0.0)) * (w12.x * w12.y)
             + tex.sample(samp, float2(tc3.x,  tc12.y), level(0.0)) * (w3.x  * w12.y)
             + tex.sample(samp, float2(tc0.x,  tc3.y),  level(0.0)) * (w0.x  * w3.y)
             + tex.sample(samp, float2(tc12.x, tc3.y),  level(0.0)) * (w12.x * w3.y)
             + tex.sample(samp, float2(tc3.x,  tc3.y),  level(0.0)) * (w3.x  * w3.y);
    // Held to the range of the 2x2 texels the bilinear fetch would read. The
    // negative lobes ring on a step, and a step in linear light can be the sun
    // (a thousand times its sky): once the sky reprojected by a fraction of a
    // pixel, the ring was a halo of 118 and 199 beside a disc and a pit of 115
    // inside it (measured 2026-10-18 off the live loop). Inside that range the
    // lobes keep their sharpening; a still pixel's fetch lands on one texel,
    // where the clamp is inert, so the converged still frame is untouched.
    constexpr sampler point(filter::nearest);
    float2 c0 = center * texel, c1 = (center + 1.0) * texel;
    float4 a = tex.sample(point, c0, level(0.0));
    float4 b = tex.sample(point, float2(c1.x, c0.y), level(0.0));
    float4 c = tex.sample(point, float2(c0.x, c1.y), level(0.0));
    float4 d = tex.sample(point, c1, level(0.0));
    return clamp(h, min(min(a, b), min(c, d)), max(max(a, b), max(c, d)));
}

// The far backdrop's own motion under the camera. A pixel no 3D drew to shows the
// environment, which sits at infinity: it is a direction, not a point, so it
// turns with the camera and never travels with it. The far-plane point the
// unjittered inverse view-projection gives is carried from this frame's eye to
// last frame's along the same world direction and projected through last
// frame's view-projection, so a translating camera moves the sky by nothing and
// a turning one by exactly its turn, which is also the motion of a floor at the
// horizon. Previous minus current, in uv (y-down); false when the direction lay
// behind the previous camera and has no previous position to name. Shared by
// the temporal resolve, the motion blur's fill, and the platform effects' fill,
// so the three consumers of the motion field agree on the sky.
static inline bool ollin_backdrop_motion(float2 uv, float4x4 invVP, float4x4 prevVP,
                                         float3 eye, float3 prevEye,
                                         thread float2 &deltaUV) {
    float2 ndc = float2(uv.x * 2.0 - 1.0, 1.0 - uv.y * 2.0);
    float4 far = invVP * float4(ndc, OLLIN_DEPTH_FAR, 1.0);
    float3 direction = far.xyz / far.w - eye;
    float4 clip = prevVP * float4(prevEye + direction, 1.0);
    if (clip.w <= 0.0) return false;
    float2 pndc = clip.xy / clip.w;
    deltaUV = float2(pndc.x * 0.5 + 0.5, 0.5 - pndc.y * 0.5) - uv;
    return true;
}

// The resolve. Inputs: the frame's resolved color (rendered under this frame's
// jitter), the scene depth resolved to the nearest sample, and the history front.
// params[0] = (texel.xy, hasHistory, 0); params[1] = (jitter in pixels, hasVelocity,
// backdropTurns); params[12].xyz = this frame's eye and params[13].xyz = last frame's;
// params[4..7] = the current inverse view-projection columns and
// params[8..11] = the previous view·projection columns, both UNJITTERED: the
// jitter is removed from the reprojection entirely (the published rule), so a
// still pixel reprojects to exactly itself and only the *color samples* carry
// the sub-pixel offsets the average integrates. Reconstructing through the
// jittered inverse instead resamples the history at a different sub-pixel
// offset every frame and its content random-walks (a measured live defect:
// px-scale oscillation on every hairline edge).
fragment float4 ollin_fx_taa_resolve(PresentOut in [[stage_in]],
                                     texture2d<float> current [[texture(0)]],
                                     depth2d<float> depthTex [[texture(1)]],
                                     texture2d<float> history [[texture(2)]],
                                     texture2d<float> velocity [[texture(3)]],
                                     sampler samp [[sampler(0)]],
                                     constant float4 *params [[buffer(0)]]) {
    float2 texel = params[0].xy;
    bool hasHistory = params[0].z > 0.5;
    float2 jitterPx = params[1].xy;
    // params[1].z: whether this frame rendered a mover-velocity texture (a frame
    // with no declared movers binds a stand-in and never samples it).
    bool hasVelocity = params[1].z > 0.5;
    // params[1].w: whether the far backdrop is the environment's picture, which
    // turns with the camera. A plain clear color, and the 2D drawn over it, hold
    // still, so they keep the identity.
    bool backdropTurns = params[1].w > 0.5;

    // Closest-depth dilation, read first because it also says what the pixel is:
    // the front-most surface in the 3x3 is what a silhouette pixel belongs to,
    // so the reprojection below follows it (a moving edge otherwise samples the
    // background's motion on half its pixels and loses its accumulated AA
    // exactly where it matters), and a 3x3 of pure far-plane depth is backdrop.
    constexpr sampler dsamp(filter::nearest);
    float bestD = OLLIN_DEPTH_FAR;
    float2 bestUV = in.uv;
    for (int y = -1; y <= 1; y++) {
        for (int x = -1; x <= 1; x++) {
            float2 uvn = in.uv + float2(float(x), float(y)) * texel;
            float d = depthTex.sample(dsamp, uvn);
            if (d > bestD) { bestD = d; bestUV = uvn; }
        }
    }

    // Reconstruct this frame's estimate at the *unjittered* pixel center where
    // the 3x3 holds geometry the jitter moved: weight the 3x3 by a Gaussian (the
    // published Blackman-Harris fit, e^-2.29r²) of each tap's distance from that
    // center. A tap at offset d holds content whose unjittered position is d
    // minus the jitter, so the weights re-center the shifted render (the jitter
    // sequence's mean is not exactly zero, so an uncentered current would bias
    // the whole image a fraction of a pixel) and trim the jitter-to-jitter
    // variance the blend has to absorb. A 3x3 of pure far-plane depth holds only
    // what the jitter never touched: 2D drawing and the clear color sit exactly
    // where they were drawn, and the environment behind them is a smooth picture
    // whose shifted samples the blend averages on its own. The Gaussian there
    // only softened a still hairline (85, 219, 111 across three columns where
    // the plain frame reads 0, 255, 0, measured 2026-10-09), so the pixel's own
    // sample stands. Level 0 by name: the branch breaks the quad.
    float4 cur = 0.0;
    if (!ollin_depth_is_backdrop(bestD)) {
        float wsum = 0.0;
        for (int y = -1; y <= 1; y++) {
            for (int x = -1; x <= 1; x++) {
                float2 d = float2(float(x), float(y)) - jitterPx;
                float w = exp(-2.29 * dot(d, d));
                cur += current.sample(samp, in.uv + float2(float(x), float(y)) * texel,
                                      level(0.0)) * w;
                wsum += w;
            }
        }
        cur /= wsum;
    } else {
        cur = current.sample(samp, in.uv, level(0.0));
    }
    if (!hasHistory) return cur;

    float4x4 invVP = float4x4(params[4], params[5], params[6], params[7]);
    float4x4 prevVP = float4x4(params[8], params[9], params[10], params[11]);
    float2 prevUV = in.uv;
    // Exact mover motion (the velocity pass, `withMotion`): sample the buffer at
    // the dilated closest-depth neighbor (the closest-fetch rule, so a mover's
    // AA halo follows the mover), pixels y-down, previous minus current. A
    // written texel replaces the camera reprojection below with the mover's own
    // motion; the sentinel clear (and a NaN from a degenerate mover transform,
    // whose comparison reads false) keeps the fallback path untouched.
    bool exactMotion = false;
    if (hasVelocity) {
        float2 v = velocity.sample(dsamp, bestUV).xy;
        if (v.x > 0.5 * OLLIN_VELOCITY_NONE) {
            prevUV = in.uv + v * texel;
            exactMotion = true;
            if (any(prevUV < 0.0) || any(prevUV > 1.0)) return cur;   // disoccluded / off-frame
        }
    }
    if (!exactMotion && !ollin_depth_is_backdrop(bestD)) {
        float2 ndc = float2(bestUV.x * 2.0 - 1.0, 1.0 - bestUV.y * 2.0);
        float4 wp = invVP * float4(ndc, bestD, 1.0);
        float4 clip = prevVP * float4(wp.xyz / wp.w, 1.0);
        if (clip.w <= 0.0) return cur;                 // behind the previous camera
        float2 pndc = clip.xy / clip.w;
        float2 pUV = float2(pndc.x * 0.5 + 0.5, 0.5 - pndc.y * 0.5);
        prevUV = in.uv + (pUV - bestUV);               // the dilated neighbor's motion, applied here
        if (any(prevUV < 0.0) || any(prevUV > 1.0)) return cur;   // disoccluded / off-frame
    } else if (!exactMotion && backdropTurns) {
        // A 3x3 of pure far-plane depth under an environment: the sky turns with
        // the camera (a still camera reprojects it to exactly itself, so nothing
        // changes until the camera turns). Without an environment the backdrop is
        // 2D drawing and the clear color, for which the identity is exact.
        float2 delta;
        if (!ollin_backdrop_motion(in.uv, invVP, prevVP, params[12].xyz, params[13].xyz, delta)) {
            return cur;                                // behind the previous camera
        }
        prevUV = in.uv + delta;
        if (any(prevUV < 0.0) || any(prevUV > 1.0)) return cur;   // off-frame
    }
    // Screen-space motion in pixels: what the velocity-adaptive rectification
    // below keys on (a camera-still pixel reprojects exactly, so its history
    // deserves a wide box; a fast-moving one gets a tight one).
    float motionPx = length((prevUV - in.uv) / texel);

    float4 hist = max(ollin_taa_history(history, samp, prevUV, texel), 0.0);

    // Moment-based rectification in compressed YCoCg: the mean +/- one standard
    // deviation of the current 3x3 bounds what the history may claim, so a
    // stale value (a mover with no motion vector, a shading change) is pulled
    // into this frame's local distribution instead of trailing. Moments ignore
    // the single outlier tap that would inflate a min/max box.
    // Level 0 by name here, where the first 3x3 above could leave it implicit: the
    // disocclusion tests in between have already sent whole lanes home.
    float4 m1 = 0.0, m2 = 0.0;
    for (int y = -1; y <= 1; y++) {
        for (int x = -1; x <= 1; x++) {
            float4 s = ollin_taa_compress(
                current.sample(samp, in.uv + float2(float(x), float(y)) * texel,
                               level(0.0)));
            m1 += s;
            m2 += s * s;
        }
    }
    float4 mu = m1 / 9.0;
    float4 sigma = sqrt(max(m2 / 9.0 - mu * mu, 0.0));
    // Velocity-adaptive box width (the production form of the moment clip): a
    // still pixel's reprojection is exact, so the box opens to 2.5 sigma and a
    // converged history stays untouched; under motion it tightens toward 0.75
    // sigma, where stale history is the risk. At a fixed 1 sigma the box
    // *itself* oscillates with the jitter phase and drags a converged hairline
    // edge back and forth every frame (the clamp-sawtooth failure, measured
    // live at 14-33/255 frame-to-frame on the static trellis).
    float gamma = mix(2.5, 0.75, saturate((motionPx - 2.0) / 13.0));
    float4 cc = ollin_taa_compress(cur);
    float4 hcRaw = ollin_taa_compress(hist);
    float4 hc = ollin_taa_clip(mu - gamma * sigma, mu + gamma * sigma, hcRaw);

    // Adaptive feedback keyed to how far the clip just moved the history: a
    // converged history sits inside the neighborhood's distribution (the clip
    // untouched), keeps near-full trust, and the accumulated sub-pixel detail
    // holds still; a history the clip had to drag (a real change, a
    // disocclusion the reprojection missed) refreshes fast. Keying on the
    // instantaneous jittered sample instead is a measured mistake: a hairline
    // edge's sample disagrees with its own converged mean every frame by
    // construction, so that form permanently distrusts exactly the pixels that
    // need the longest memory, and the static trellis oscillated at 15-17/255.
    float moved = abs(hcRaw.x - hc.x) / max(sigma.x, 1e-3);
    float feedback = mix(0.97, 0.88, saturate(moved));
    return ollin_taa_decompress(mix(cc, hc, feedback));
}

// Weighted running sum for the historyless export supersample: out = A + B*w.
// The deterministic in-frame average over the jitter sequence (N renders at
// w = 1/N): the within-one-frame equivalent of the live accumulation, so a
// video export cannot flicker and a snapshot is byte-stable.
fragment float4 ollin_fx_weighted_sum(PresentOut in [[stage_in]],
                                      texture2d<float> accum [[texture(0)]],
                                      texture2d<float> add [[texture(1)]],
                                      sampler samp [[sampler(0)]],
                                      constant float4 *params [[buffer(0)]]) {
    return accum.sample(samp, in.uv) + add.sample(samp, in.uv) * params[0].x;
}

// Box resolve for the spatial export supersample: average the n x n block of
// source texels that sits under one output pixel (params[0]: source texel size,
// n). The taps land on texel centers, so each fetch reads one texel exactly
// instead of blending two. It runs on the linear-light frame, ahead of the tone
// map, which is what keeps the one 8-bit quantization point in the present pass.
fragment float4 ollin_fx_supersample_resolve(PresentOut in [[stage_in]],
                                             texture2d<float> src [[texture(0)]],
                                             sampler samp [[sampler(0)]],
                                             constant float4 *params [[buffer(0)]]) {
    float2 texel = params[0].xy;
    int n = max(1, int(params[0].z));
    float4 sum = float4(0.0);
    for (int j = 0; j < n; ++j) {
        for (int i = 0; i < n; ++i) {
            float2 offset = (float2(float(i), float(j)) + 0.5 - float(n) * 0.5) * texel;
            sum += src.sample(samp, in.uv + offset);
        }
    }
    return sum / float(n * n);
}

// MARK: - Motion blur (the velocity-buffer reconstruction filter)
//
// Four fullscreen passes over the resolved linear pre-tonemap frame, written
// from the published plausible-motion-blur reconstruction technique (see
// ATTRIBUTION.md): a full-screen velocity fill (per-object motion where the
// mover pass wrote it, depth-reprojected camera motion everywhere else, the
// magnitude clamped to [0.5px, k]), a tile pyramid reducing that to each
// k-pixel tile's dominant velocity (the per-tile max, then the 3x3 neighbor
// max, so a mover's blur can reach every pixel its streak covers), and the
// reconstruction, a scatter-as-you-gather pass (the published improved
// sample contribution over the same tile pyramid): taps along the
// neighborhood's dominant velocity, each weighed by whether its streak reaches
// this pixel (a tap in front) or this pixel's streak reaches it (a tap behind),
// so a moving surface streaks past its own silhouette, a sharp background stays
// sharp behind it, and a blurry foreground lets the background it uncovers show
// through. Velocities are pixels; camera-space depth goes in the fill's z as
// small negative values (the published convention: nearer is larger). The
// per-pixel gather jitter is a pure function of pixel position (the dither's
// rule), so exports reproduce.

// Is the tap behind this pixel (x) or in front of it (y)? Continuous over a soft
// extent in world units, and the two halves always sum to one, which is what
// keeps a tap's weight at most one and the gradients across a silhouette even.
// Camera-space z is negative ahead, so zc - zs > 0 puts the tap farther away.
static inline float2 ollin_mb_depth_cmp(float zc, float zs, float extent) {
    float d = (zc - zs) / extent;
    return saturate(0.5 + float2(d, -d));
}

// Does each spread reach a tap `offset` steps away? x for this pixel's spread,
// y for the tap's, both converted from pixels to steps. The first step is free
// (max(offset - 1, 0)), since the mirrored taps sit as close as half a step to
// the center and a spread of a step must still reach them.
static inline float2 ollin_mb_spread_cmp(float offset, float2 spread, float pxToSteps) {
    return saturate(pxToSteps * spread - max(offset - 1.0, 0.0));
}

// Pass 1, the velocity fill: one full-screen velocity per pixel, in pixels,
// pointing along this frame's travel (current minus previous, times the
// half-shutter), plus camera-space depth in z. Where the mover pass wrote a
// texel that motion wins; everywhere else the pixel's world position (through
// the unjittered inverse view-projection) reprojects through last frame's
// view-projection, the temporal resolve's own fallback math. A pixel nothing was
// drawn at is the backdrop: under an environment it is the sky, which turns with the camera
// (`ollin_backdrop_motion`, the resolve's own rule); otherwise it is 2D
// drawing and the clear color, held still. The magnitude clamp to [0.5px, k]
// is the published form: a whisper of motion still rounds up to a half-pixel
// spread (so the reconstruction's center weight stays bounded) and nothing
// streaks past the tile radius the pyramid assumes.
//
// params[0] = (texel.x, texel.y, halfShutter, k); params[1] = (mover texture
// bound, mover scale.xy, backdrop turns); params[2..5] = inverse view-projection
// columns; params[6..9] = previous view-projection columns; params[10].xyz =
// eye; params[11].xyz = the view forward axis; params[12].xyz = last frame's eye.
fragment float4 ollin_mb_fill(PresentOut in [[stage_in]],
                              depth2d<float> depthTex [[texture(0)]],
                              texture2d<float> mover [[texture(1)]],
                              sampler samp [[sampler(0)]],
                              constant float4 *params [[buffer(0)]]) {
    constexpr sampler dsamp(filter::nearest);
    float2 texel = params[0].xy;
    float d = depthTex.sample(dsamp, in.uv);
    float2 ndc = float2(in.uv.x * 2.0 - 1.0, 1.0 - in.uv.y * 2.0);
    float4x4 invVP = float4x4(params[2], params[3], params[4], params[5]);
    float4x4 prevVP = float4x4(params[6], params[7], params[8], params[9]);
    float4 wp4 = invVP * float4(ndc, d, 1.0);
    float3 wp = wp4.xyz / wp4.w;
    // Held to the largest number a half float holds, which an M2 stores for anything
    // larger on its own (measured). A GPU that stores infinity instead would make two
    // far pixels differ by infinity less infinity.
    float viewZ = clamp(dot(wp - params[10].xyz, params[11].xyz), -65504.0, 65504.0);
    float2 q = 0.0;
    if (ollin_depth_is_backdrop(d)) {
        float2 delta;
        if (params[1].w > 0.5
            && ollin_backdrop_motion(in.uv, invVP, prevVP, params[10].xyz, params[12].xyz, delta)) {
            q = delta / texel;           // the sky's turn: previous minus current, pixels
        } else {
            return float4(0.0, 0.0, -viewZ, 0.0);
        }
    } else {
        bool wrote = false;
        if (params[1].x > 0.5) {
            // params[1].yz rescale a mover texture rendered at a different pixel
            // size than this fill (the temporal upscaler's render-resolution
            // texture feeding a full-resolution blur); (1, 1) otherwise, which
            // multiplies exactly and keeps the plain path byte-identical. The
            // sentinel test reads the raw value, before any rescale.
            float2 v = mover.sample(dsamp, in.uv).xy;
            if (v.x > 0.5 * OLLIN_VELOCITY_NONE) { q = v * params[1].yz; wrote = true; }
        }
        if (!wrote) {
            float4 clip = prevVP * float4(wp, 1.0);
            if (clip.w > 0.0) {
                float2 pndc = clip.xy / clip.w;
                float2 pUV = float2(pndc.x * 0.5 + 0.5, 0.5 - pndc.y * 0.5);
                q = (pUV - in.uv) / texel;   // previous minus current, pixels, y-down
            }
        }
    }
    // The stored motion points backward (previous minus current); the shutter is
    // centered on the instant, so the spread is half the frame's travel times
    // the shutter fraction, pointing forward like the published half-velocity.
    q *= -params[0].z;
    float len = length(q);
    float2 v = q * max(0.5, min(len, params[0].w)) / (len + 1e-4);
    return float4(v, -viewZ, 0.0);
}

// The temporal upscaler's velocity fill: the same full-screen field as
// ollin_mb_fill, kept raw. Previous minus current, in pixels, y-down, no
// shutter scale and no magnitude clamp, which is what the scaler consumes at
// motion-vector scale 1. Where the mover pass wrote a texel that motion wins;
// everywhere else the pixel's world position reprojects through last frame's
// view-projection, and the backdrop is the sky's turn under an
// environment or zero over a plain clear color, the temporal resolve's own
// background treatment. params[0] = (texel.x, texel.y, 0, 0); params[1] =
// (mover texture bound, 0, 0, backdrop turns); params[2..5] = inverse
// view-projection columns; params[6..9] = previous view-projection columns;
// params[10].xyz = eye; params[11].xyz = last frame's eye. Both view-projections
// arrive unjittered (the remove-the-jitter rule).
fragment float4 ollin_fx_velocity_fill(PresentOut in [[stage_in]],
                                       depth2d<float> depthTex [[texture(0)]],
                                       texture2d<float> mover [[texture(1)]],
                                       sampler samp [[sampler(0)]],
                                       constant float4 *params [[buffer(0)]]) {
    constexpr sampler dsamp(filter::nearest);
    float d = depthTex.sample(dsamp, in.uv);
    float4x4 invVP = float4x4(params[2], params[3], params[4], params[5]);
    float4x4 prevVP = float4x4(params[6], params[7], params[8], params[9]);
    if (ollin_depth_is_backdrop(d)) {
        float2 delta;
        if (params[1].w > 0.5
            && ollin_backdrop_motion(in.uv, invVP, prevVP, params[10].xyz, params[11].xyz, delta)) {
            return float4(delta / params[0].xy, 0.0, 0.0);
        }
        return float4(0.0);
    }
    if (params[1].x > 0.5) {
        float2 v = mover.sample(dsamp, in.uv).xy;
        if (v.x > 0.5 * OLLIN_VELOCITY_NONE) { return float4(v, 0.0, 0.0); }
    }
    float2 ndc = float2(in.uv.x * 2.0 - 1.0, 1.0 - in.uv.y * 2.0);
    float4 wp4 = invVP * float4(ndc, d, 1.0);
    float3 wp = wp4.xyz / wp4.w;
    float4 clip = prevVP * float4(wp, 1.0);
    if (clip.w <= 0.0) { return float4(0.0); }
    float2 pndc = clip.xy / clip.w;
    float2 pUV = float2(pndc.x * 0.5 + 0.5, 0.5 - pndc.y * 0.5);
    return float4((pUV - in.uv) / params[0].xy, 0.0, 0.0);
}

// Pass 2, the tile max: reduce the fill to one dominant (largest-magnitude)
// velocity per k-by-k tile. Each output fragment is one tile; the clamp
// sampler lets a right/bottom edge tile re-read border pixels, which a max
// ignores. params[0] = (fill texel.x, fill texel.y, k, 0).
fragment float4 ollin_mb_tilemax(PresentOut in [[stage_in]],
                                 texture2d<float> fill [[texture(0)]],
                                 sampler samp [[sampler(0)]],
                                 constant float4 *params [[buffer(0)]]) {
    constexpr sampler csamp(filter::nearest, address::clamp_to_edge);
    float2 texel = params[0].xy;
    int k = int(params[0].z);
    float2 base = floor(in.position.xy) * float(k);
    float2 best = 0.0;
    float bestLen = -1.0;
    for (int y = 0; y < k; y++) {
        for (int x = 0; x < k; x++) {
            float2 uv = (base + float2(float(x), float(y)) + 0.5) * texel;
            float2 v = fill.sample(csamp, uv).xy;
            float l = dot(v, v);
            if (l > bestLen) { bestLen = l; best = v; }
        }
    }
    return float4(best, 0.0, 0.0);
}

// Pass 3, the neighbor max: each tile takes the dominant velocity of its 3x3
// tile neighborhood, so a pixel knows about any mover whose streak can reach
// it (a velocity is clamped to k, one tile's width, so 3x3 suffices).
// params[0] = (tile texel.x, tile texel.y, 0, 0).
fragment float4 ollin_mb_neighbormax(PresentOut in [[stage_in]],
                                     texture2d<float> tiles [[texture(0)]],
                                     sampler samp [[sampler(0)]],
                                     constant float4 *params [[buffer(0)]]) {
    constexpr sampler csamp(filter::nearest, address::clamp_to_edge);
    float2 texel = params[0].xy;
    float2 best = 0.0;
    float bestLen = -1.0;
    for (int y = -1; y <= 1; y++) {
        for (int x = -1; x <= 1; x++) {
            float2 v = tiles.sample(csamp, in.uv + float2(float(x), float(y)) * texel).xy;
            float l = dot(v, v);
            if (l > bestLen) { bestLen = l; best = v; }
        }
    }
    return float4(best, 0.0, 0.0);
}

// Pass 4, the reconstruction: scatter as you gather, along the neighborhood's
// dominant velocity. A tap counts by the published improved sample contribution:
// the depth compare splits it into behind and in front (summing to one), a tap
// behind counts where this pixel's own spread reaches it (the background its
// streak uncovers, estimated from the visible background nearby), and a tap in
// front counts where the tap's spread reaches this pixel (a foreground streaking
// over it). The weights are not renormalized: their mean over the taps is the
// share of the shutter the streaks spent here, and the pixel's own color fills
// the rest. That makes every result a convex combination of what was there (a
// streak never outshines its source) and keeps a lone mover's light where a
// renormalized gather keeps a pixel inside it at full value while adding the
// ramps outside. Taps come in pairs, k + 1/2 + jitter steps either side, so
// none lands on the center and the comb stays symmetric about it. The published
// form goes on to give both taps of a pair the nearer, faster one's weight (a
// mirrored background reconstruction, blurring the visible background beside a
// streak as much as the one it uncovers); measured against the subframe
// export, that smeared a still column beside a fast sphere and moved the streak
// further from the reference, so it is left out. alpha is gathered with the
// color (the frame is premultiplied linear). A whole-neighborhood dominant
// velocity under half a pixel returns the frame untouched.
//
// params[0] = (texel.x, texel.y, k, S); params[1] = (soft depth extent,
// tile texel.x, tile texel.y, 0). S is odd: (S - 1) / 2 pairs.
fragment float4 ollin_mb_reconstruct(PresentOut in [[stage_in]],
                                     texture2d<float> color [[texture(0)]],
                                     texture2d<float> fill [[texture(1)]],
                                     texture2d<float> nmax [[texture(2)]],
                                     sampler samp [[sampler(0)]],
                                     constant float4 *params [[buffer(0)]]) {
    constexpr sampler csamp(filter::nearest, address::clamp_to_edge);
    float2 texel = params[0].xy;
    float k = params[0].z;
    int pairs = max(1, (int(params[0].w) - 1) / 2);
    float extent = params[1].x;
    float2 X = in.position.xy;
    float4 cx = color.sample(csamp, in.uv);
    float2 tileUV = (floor(X / k) + 0.5) * params[1].yz;
    float2 vN = nmax.sample(csamp, tileUV).xy;
    float lenN = length(vN);
    if (lenN <= 0.5 + 1e-3) { return cx; }

    float4 fx = fill.sample(csamp, in.uv);
    float zx = fx.z;
    float lenX = length(fx.xy);
    // A step is the spacing between neighboring taps; the farthest pair sits
    // the neighborhood's whole spread away.
    float2 dir = vN / lenN;
    float stepPx = lenN / float(pairs);
    float pxToSteps = 1.0 / stepPx;
    float j = hash12(X) - 0.5;
    float4 sumColor = 0.0;
    float sumWeight = 0.0;
    for (int i = 0; i < pairs; i++) {
        float offset = float(i) + 0.5 + j;
        float2 Y1 = floor(X - dir * offset * stepPx) + 0.5;   // snap to the tap's pixel center
        float2 Y2 = floor(X + dir * offset * stepPx) + 0.5;
        float4 f1 = fill.sample(csamp, Y1 * texel);
        float4 f2 = fill.sample(csamp, Y2 * texel);
        float w1 = dot(ollin_mb_depth_cmp(zx, f1.z, extent),
                       ollin_mb_spread_cmp(offset, float2(lenX, length(f1.xy)), pxToSteps));
        float w2 = dot(ollin_mb_depth_cmp(zx, f2.z, extent),
                       ollin_mb_spread_cmp(offset, float2(lenX, length(f2.xy)), pxToSteps));
        sumColor += w1 * color.sample(csamp, Y1 * texel) + w2 * color.sample(csamp, Y2 * texel);
        sumWeight += w1 + w2;
    }
    float taps = float(2 * pairs);
    return sumColor / taps + (1.0 - sumWeight / taps) * cx;
}

// MARK: - Separable subsurface scattering (the diffusion blur)
//
// Two fullscreen passes (horizontal, then vertical over the first's output) that
// convolve the linear pre-tonemap frame with a separable diffusion kernel wherever
// the scatter mask marks a surface, softening shading the way light spreading under
// skin, wax, or marble does. Written from the published separable-subsurface-
// scattering technique (see ATTRIBUTION.md); the kernel rows are built on the CPU
// (a pure function of the material's falloff and strength, so exports reproduce).
//
// Inputs: texture 0 = the frame (linear, premultiplied; pass 2 reads pass 1's
// output), texture 1 = the scatter mask (step in uv units of the height axis, mark,
// view depth, profile index). Params: row 0 = (dir.x, dir.y, ortho flag, aspect),
// row 1 = (projection[1][1], 0, 0, 0); kernel rows follow, 25 per profile (kept in
// step with MetalRenderer.scatterTapCount), each (r, g, b weight, offset in ±3
// profile units).
//
// An unmarked pixel passes through untouched, so within a scattering frame the
// non-scattering pixels are bit-exact. A tap across a depth gap is pulled back to
// the center color before it accumulates: a silhouette neither bleeds the
// background into the surface nor rings dark (background depth reads 0, a hard
// gap by construction). Alpha keeps the center's value; the kernel weights sum to
// one per channel, so the blur conserves the surface's energy.

fragment float4 ollin_sss_blur(PresentOut in [[stage_in]],
                               texture2d<float> color [[texture(0)]],
                               texture2d<float> mask [[texture(1)]],
                               sampler samp [[sampler(0)]],
                               constant float4 *params [[buffer(0)]]) {
    float4 colorM = color.sample(samp, in.uv);
    float4 m = mask.sample(samp, in.uv);
    if (m.y < 0.5 || m.x <= 0.0) return colorM;   // not a scattering surface

    float2 dir = params[0].xy;
    bool ortho = params[0].z == 1.0;
    float aspect = params[0].w;

    // One unit of kernel offset is a third of the projected radius (the offsets
    // span ±3); the mask's step is measured on the height axis, so the horizontal
    // pass divides by the aspect to take equal ground in both directions.
    float2 finalStep = dir * (m.x / 3.0);
    finalStep.x /= aspect;

    constant float4 *taps = params + 2 + int(rint(m.w)) * 25;
    float depthM = m.z;
    // The depth-gap guard, measured against the scattering radius itself (undo the
    // projection the mask baked into the step) so it is scale-invariant: a tap
    // fully cut once the surfaces sit four radii apart in depth, untouched blur
    // within the surface's own gentle curvature. A fixed screen-space constant
    // here saturates on any scene whose radius is a visible fraction of the
    // object and silently turns the blur off, a real first-render bug.
    float p11 = params[1].x;
    float radiusWorld = 2.0 * m.x * (ortho ? 1.0 : depthM) / p11;
    float followScale = 0.25 / max(radiusWorld, 1e-6);

    // Every tap names level 0. The mark test above returns for every pixel that is
    // not a scattering surface, so by here the quad the sampler would derive a level
    // from is missing lanes; the frame and the mask are both full size, so level 0 is
    // the reading either way.
    float4 blurred = colorM;
    blurred.rgb *= taps[0].rgb;
    for (int i = 1; i < 25; ++i) {
        float2 offset = in.uv + taps[i].w * finalStep;
        float3 tap = color.sample(samp, offset, level(0.0)).rgb;
        float depthTap = mask.sample(samp, offset, level(0.0)).z;
        float gap = saturate(followScale * abs(depthM - depthTap));   // 1 at four radii of depth gap
        tap = mix(tap, colorM.rgb, gap);
        blurred.rgb += taps[i].rgb * tap;
    }
    return blurred;
}

// MARK: - Contact shadows

// The contact-shadow march (`contactShadows()`): one short screen-space ray per
// pixel and per caster, from the surface the depth pre-pass saw toward that caster's
// light, looking for scene depth crossing in front of it. Each caster's visibility
// factor (1 = lit, 0 = occluded) lands in the mask channel its slot names, and the
// mesh fragments fold each one into that caster's own shadow attenuation.
// The mechanics, each load-bearing:
// - The ray start is pulled a small fraction of its view distance toward the
//   camera (params[0].w, 0.002 of the eye distance). Without the lift, a convex
//   body's own limb holds the marching ray just barely behind its visible surface
//   and a static speckled crescent forms along every lit silhouette (a real
//   first-render defect); the lift clears the surface with no normal needed.
// - The march interpolates the projected (uv, device z) segment directly (a
//   world-space line projects to a straight NDC segment, so the set of sampled
//   points is exact; only the spacing is non-uniform), and the occlusion test is
//   a *band* around a threshold derived from the device-z span a view-axis ray of
//   the same length would cover, scaled by the step: the acceptance window then
//   tracks both the ray's slope and the sampling density, so a thin foreground
//   edge cannot smear an infinitely deep streak across what passes behind it.
// - The start offset dithers by interleaved gradient noise, a pure function of
//   pixel position (the dither rule: reproducible exports, no temporal crawl),
//   trading the step count's banding for fine static noise.
// - A verdict fades through a clip-space vignette as the evidence approaches the
//   screen edge, and the march stops where the segment leaves the screen: past
//   that line the depth buffer holds no answer, and guessing paints false shadow.
// One caster's march, from a pixel's world position toward its light. Returns the
// visibility factor (1 = lit, 0 = occluded); the fragment below runs it once per
// caster in the frame's list and writes each answer into its own channel.
static inline float ollin_contact_march(OllinLight cl, float3 world, float3 eye,
                                        constant Uniforms3D &u, depth2d<float> sceneDepth,
                                        float rayLen, int steps, float biasFraction,
                                        float2 pixel) {
    constexpr sampler dsamp(filter::nearest, address::clamp_to_edge);
    float3 toLight;
    if (cl.kind == 0) {
        toLight = normalize(cl.direction.xyz);
    } else {
        float3 d = cl.position.xyz - world;
        float dist = length(d);
        if (dist < 1e-4) return 1.0;
        toLight = d / dist;
        rayLen = min(rayLen, 0.9 * dist);
    }

    // The camera-ward lift, then both ray ends and the view-axis reference point
    // projected into clip space once; the loop is pure segment interpolation.
    float3 startWS = world + (eye - world) * biasFraction;
    float4x4 vp = u.projection * u.view;
    float4 startClip = vp * float4(startWS, 1.0);
    float4 endClip = vp * float4(startWS + toLight * rayLen, 1.0);
    if (startClip.w <= 1e-4 || endClip.w <= 1e-4) return 1.0;
    float3 startNDC = startClip.xyz / startClip.w;
    float3 endNDC = endClip.xyz / endClip.w;
    // The same-length ray pointed straight down the view axis: its device-z span
    // is the slope-independent ruler the acceptance band is measured against.
    float4 viewStart = u.view * float4(startWS, 1.0);
    float4 orthoClip = u.projection * float4(viewStart.xy, viewStart.z - rayLen, viewStart.w);
    float zSpan = abs(orthoClip.z / orthoClip.w - startNDC.z);
    float stepT = 1.0 / float(steps);
    float threshold = zSpan * 1.5 * max(0.07, stepT);

    float3 rayStart = float3(startNDC.x * 0.5 + 0.5, 0.5 - startNDC.y * 0.5, startNDC.z);
    float3 rayDir = float3((endNDC.x - startNDC.x) * 0.5,
                           (startNDC.y - endNDC.y) * 0.5,
                           endNDC.z - startNDC.z);

    float dither = ollin_ign(pixel) - 0.5;
    float t = stepT + dither * stepT;
    float occluded = 0.0;
    for (int i = 0; i < steps; i++) {
        float3 s = rayStart + t * rayDir;
        if (any(s.xy < 0.0) || any(s.xy > 1.0)) break;
        float sceneZ = sceneDepth.sample(dsamp, s.xy);
        float depthDiff = sceneZ - s.z;   // positive: the ray is behind the visible surface
        if (depthDiff > 0.0 && abs(threshold - depthDiff) < threshold
            && s.z > 0.0 && s.z < 1.0) {
            occluded = 1.0;
            break;
        }
        t += stepT;
    }

    // The clip-space vignette: a verdict resting on evidence near the screen edge
    // fades out instead of cutting.
    float2 exitNDC = startNDC.xy + (endNDC.xy - startNDC.xy) * t;
    float2 vig = max(6.0 * abs(exitNDC) - 5.0, 0.0);
    float occlusion = occluded * saturate(1.0 - dot(vig, vig));
    return 1.0 - occlusion;
}

// The mask itself: one channel per shadow caster, indexed by slot, so a frame casting
// from a key and a spot gets a contact term under each of them. A slot with no caster
// stays lit, and the mesh fragments read the channel their own slot names, so a
// one-caster frame marches once and reads that one march.
fragment float4 ollin_contact_shadow(PresentOut in [[stage_in]],
                                     constant float4 *params [[buffer(0)]],
                                     constant OllinLighting &light [[buffer(1)]],
                                     constant Uniforms3D &u [[buffer(2)]],
                                     depth2d<float> sceneDepth [[texture(0)]]) {
    float rayLen = params[0].x;
    int steps = int(max(2.0, params[0].z));
    float biasFraction = params[0].w;
    if (light.shadowCasterCount <= 0 || rayLen <= 0.0) return float4(1.0);

    constexpr sampler dsamp(filter::nearest, address::clamp_to_edge);
    float z = sceneDepth.sample(dsamp, in.uv);
    if (ollin_depth_is_backdrop(z)) return float4(1.0);   // background: nothing to shadow

    // The pixel's world position from its depth (uv is top-left origin, NDC y up).
    float2 ndc = float2(in.uv.x * 2.0 - 1.0, 1.0 - in.uv.y * 2.0);
    float4 wh = u.inverseViewProjection * float4(ndc, z, 1.0);
    float3 world = wh.xyz / wh.w;

    float4 mask = float4(1.0);
    for (int c = 0; c < light.shadowCasterCount; c++) {
        int li = light.shadowCasters[c].lightIndex;
        if (li < 0) continue;
        mask[c] = ollin_contact_march(light.lights[li], world, light.cameraPosition.xyz,
                                      u, sceneDepth, rayLen, steps, biasFraction,
                                      in.position.xy);
    }
    return mask;
}

// wipe (combine): turn the base into the aux in an order (see ollin_wipe_order
// in ShaderEffects). params[0...2] the order's rows, params[3] = (progress,
// feather, -, -); texture(2) the permutation strip. The two ends are exact: the
// base at 0, the aux at 1.
fragment float4 ollin_fx_wipe_combine(PresentOut in [[stage_in]],
                                      texture2d<float> base [[texture(0)]],
                                      texture2d<float> other [[texture(1)]],
                                      texture2d<float> perm [[texture(2)]],
                                      sampler samp [[sampler(0)]],
                                      constant float4 *params [[buffer(0)]]) {
    float4 a = base.sample(samp, in.uv);
    float4 b = other.sample(samp, in.uv);
    float progress = params[3].x;
    if (progress <= 0.0) { return a; }
    if (progress >= 1.0) { return b; }
    float m = ollin_wipe_amount(ollin_wipe_order(in.uv, params[0], params[1], params[2], perm),
                                progress, params[3].y);
    return m <= 0.0 ? a : (m >= 1.0 ? b : mix(a, b, m));
}
