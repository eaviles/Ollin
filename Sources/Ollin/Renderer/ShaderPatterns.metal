// Ollin shader library (design patterns: the pattern generators and their
// image-filter siblings), concatenated after ShaderEffects (whose PresentOut /
// fullscreen-triangle vertex it reuses) and compiled as one library, not on
// its own. See MetalRenderer.loadLibrary.
//
// Each fragment fills a layer from its parameters alone (no input texture):
// leading float4 rows carry the scalars (always including the layer aspect so
// compositions stay square), trailing rows carry the palette as straight-alpha
// linear colors. Output is premultiplied linear, the form an Ollin layer holds.
// The multi-stop palettes blend premultiplied and composite over a background
// color inside the fragment, so a translucent stop reads as a soft hole rather
// than fringing dark.

// What this segment builds on. The resolver reads each one in ahead of this file
// and only once, so the segment list itself carries no order (see ShaderIncludes).
#include "ShaderEffects.metal"

// MARK: - Shared pattern helpers

// Centered square-unit coordinates: the shorter side of the layer spans ±0.5,
// the longer extends past, so circular compositions stay circular at any aspect.
static inline float2 ollin_pat_square(float2 uv, float aspect) {
    return (uv - 0.5) * float2(aspect, 1.0) / min(aspect, 1.0);
}

static inline float4 ollin_pat_premul(float4 c) { return float4(c.rgb * c.a, c.a); }

// The gradient field at the contrast the patterns here are tuned on: nothing
// cut off, and a spread of 0.17.
static inline float ollin_pat_noise(float2 p) { return 0.7 * ollin_gradient_field(p).x; }

// Premultiplied source-over: `src` in front of `dst`.
static inline float4 ollin_pat_over(float4 src, float4 dst) {
    return src + dst * (1.0 - src.a);
}

// Palette stops arrive straight-alpha linear, but the pattern generators blend
// and composite *internally in sRGB space*, the space design gradients are
// authored in; a linear-space mix of designer palettes reads washed-out pastel
// (navy + white lands far too light). The result converts to premultiplied
// linear once on output, so the layer contract is unchanged.
static inline float4 ollin_pat_srgb(float4 c) {
    return float4(linearToSrgb(max(c.rgb, 0.0)), c.a);
}
// Straight linear stop -> premultiplied sRGB working color.
static inline float4 ollin_pat_stop(float4 c) { return ollin_pat_premul(ollin_pat_srgb(c)); }

// Walk a palette of `count` stops evenly across t in [0, 1], blending adjacent
// stops in the same premultiplied-sRGB working space as the other walks.
static inline float4 ollin_pat_ramp(constant float4 *colors, int count, float t) {
    if (count <= 1) { return ollin_pat_stop(colors[0]); }
    float x = clamp(t, 0.0, 1.0) * float(count - 1);
    int i = min(int(x), count - 2);
    return mix(ollin_pat_stop(colors[i]), ollin_pat_stop(colors[i + 1]), x - float(i));
}
// Walk the same palette around a circle: t wraps, and the last stop blends back
// into the first, so a quantity that has no end (an angle) gets no seam either.
static inline float4 ollin_pat_wheel(constant float4 *colors, int count, float t) {
    if (count <= 1) { return ollin_pat_stop(colors[0]); }
    float x = fract(t) * float(count);
    int i = min(int(x), count - 1);
    int j = (i + 1) % count;
    return mix(ollin_pat_stop(colors[i]), ollin_pat_stop(colors[j]), x - float(i));
}
// Premultiplied sRGB working color -> the premultiplied linear a layer holds.
static inline float4 ollin_pat_out(float4 c) {
    float3 straight = c.a > 1e-4 ? c.rgb / c.a : c.rgb;
    return float4(srgbToLinear(max(straight, 0.0)) * c.a, c.a);
}

// MARK: - meshGradient
//
// Soft color blobs on independent orbits, blended by inverse-distance weighting
// (Shepard's method) with a distance power of 3.5: low powers wash muddy, high
// powers harden into cells; 3.5 keeps regions blobby but distinct. A two-pass
// domain warp (amplitude strongest mid-canvas, so the composition stays pinned
// to the frame) smears the field organically, and an optional vortex swirl
// winds it around the center. `grain` jitters the *sample position* feeding the
// weighting (dithering the blob boundaries, which melts them far better than
// output noise) and overlays film grain.

fragment float4 ollin_gen_mesh_gradient(PresentOut in [[stage_in]],
                                        constant float4 *params [[buffer(0)]]) {
    int count = int(params[0].x);
    float aspect = params[0].y, distortion = params[0].z, swirl = params[0].w;
    float grain = params[1].x, phase = params[1].y;
    float power = params[1].z;                // the mixing parameter, mapped CPU-side
    constant float4 *colors = params + 2;

    float2 uv = ollin_pat_square(in.uv, aspect) + 0.5;
    float2 grainUV = uv * 1000.0;
    float mixerGrain = 0.4 * grain * (ollin_vnoise(grainUV) - 0.5);

    float t = 0.5 * (phase + 41.5);          // offset so phase 0 already composes
    float radius = smoothstep(0.0, 1.0, length(uv - 0.5));
    float center = 1.0 - radius;
    for (float i = 1.0; i <= 2.0; i += 1.0) {
        uv.x += distortion * (center / i)
              * sin(t + 0.4 * i * smoothstep(0.0, 1.0, uv.y))
              * cos(0.2 * t + 2.4 * i * smoothstep(0.0, 1.0, uv.y));
        uv.y += distortion * (center / i)
              * cos(t + 2.0 * i * smoothstep(0.0, 1.0, uv.x));
    }
    uv = ollin_rot2(uv - 0.5, -3.0 * swirl * radius) + 0.5;

    float4 acc = float4(0.0);
    float wsum = 0.0;
    for (int i = 0; i < count; i++) {
        float fi = float(i);
        float a = 0.37 * fi;
        float b = 0.6 + fract(fi / 3.0) * 0.9;
        float c = 0.8 + fract((fi + 1.0) / 4.0);
        float2 pos = 0.5 + 0.5 * float2(sin(b * t + a), cos(c * t + 1.5 * a)) + mixerGrain;
        float d = length(uv - pos);
        float w = 1.0 / (pow(d, power) + 1e-3);  // the +1e-3 caps each spot's core
        acc += w * ollin_pat_stop(colors[i]);
        wsum += w;
    }
    float4 color = acc / max(wsum, 1e-6);

    if (grain > 0.0) {
        float g = mix(ollin_vnoise(ollin_rot2(grainUV, 1.0) + 3.0),
                      ollin_vnoise(ollin_rot2(grainUV, 2.0) - 1.0), 0.5);
        float v = 2.0 * pow(g, 1.3) - 1.0;
        float strength = pow(grain * abs(v), 0.8);
        float3 overlay = v > 0.0 ? float3(1.0) : float3(0.0);
        color.rgb = mix(color.rgb, overlay * max(color.a, 0.001), 0.35 * strength);
        color.a = min(color.a + 0.35 * 0.5 * strength, 1.0);
    }
    return ollin_pat_out(color);
}

// MARK: - filaments
//
// A cross-octave sine-feedback fractal: 15 octaves whose frequency grows by
// 1.2× while the contribution decays by 1/scale (an fbm-shaped spectrum), with
// the accumulated sines fed back into every later octave's phase; the feedback
// is what strings the ridges into connected filaments instead of blobs. Both
// the coordinate and the accumulator rotate by the same 1 radian per octave;
// they must share the rotating frame or the feedback decoheres. A published
// one-tweet sine-net fractal technique, credited in ATTRIBUTION.md.

fragment float4 ollin_gen_filaments(PresentOut in [[stage_in]],
                                    constant float4 *params [[buffer(0)]]) {
    float scale = params[0].x, aspect = params[0].y;
    float brightness = params[0].z, contrast = params[0].w;
    float phase = params[1].x;
    float4 mid = params[2], front = params[3], back = params[4];

    float2 uv = ollin_pat_square(in.uv, aspect) * 1.4 * scale;
    float t = 0.5 * phase;

    float2 acc = float2(0.0), res = float2(0.0);
    float s = 8.0;
    for (int j = 0; j < 15; j++) {
        uv = ollin_rot2(uv, 1.0);
        acc = ollin_rot2(acc, 1.0);
        float2 layer = uv * s + float(j) + acc - t;
        acc += sin(layer);
        res += (0.5 + 0.5 * cos(layer)) / s;
        s *= 1.2;
    }
    float n = res.x + res.y;
    n = (1.0 + brightness) * n * n;          // square deepens the dark floor
    n = pow(n, 0.7 + 6.0 * contrast);
    n = min(n, 1.4);                          // ceiling reserves the highlight

    float blend = smoothstep(0.7, 1.4, n);    // highlight only at true maxima
    float4 c = mix(ollin_pat_stop(mid), ollin_pat_stop(front), blend);
    c.rgb *= n;
    c.a = min(c.a * n, 1.0);
    return ollin_pat_out(ollin_pat_over(c, ollin_pat_stop(back)));
}

// MARK: - smokeRing
//
// Polar-domain fbm smoke banded through the palette by ring intensity. The
// radial coordinate 0.5·l − 1/√l is the look-defining term: it compresses the
// angular texture near the center and stretches it outward, so the noise reads
// as smoke rising off the ring. Two seam hiders are both load-bearing: the fbm
// runs on two angular domains at once (raw, and x wrapped modulo the angular
// period) blended across the atan2 branch cut, and the radial scroll crossfades
// two phase-shifted copies so the fract wrap never pops.

static inline float2 ollin_ring_fbm2(float2 p, float2 p2, int octaves) {
    float2 v = float2(0.0);
    float amp = 0.4;
    for (int i = 0; i < octaves; i++) {
        v += amp * float2(ollin_vnoise(p), ollin_vnoise(p2));
        p *= 1.99; p2 *= 1.99; amp *= 0.65;   // 1.99, not 2: avoids lattice lock
    }
    return v;
}

fragment float4 ollin_gen_smoke_ring(PresentOut in [[stage_in]],
                                     constant float4 *params [[buffer(0)]]) {
    int count = int(params[0].x);
    float aspect = params[0].y, radius = params[0].z, thickness = params[0].w;
    float fill = params[1].x, nScale = params[1].y;
    int octaves = int(params[1].z);
    float phase = params[1].w;
    float4 back = params[2];
    constant float4 *colors = params + 3;

    float2 uv = ollin_pat_square(in.uv, aspect) * 1.25;
    float theta = ollin_angle(uv) + 0.001;
    float l = max(length(uv), 1e-4);
    float radialOffset = 0.5 * l - rsqrt(l);

    float wrapPeriod = nScale * 6.2831853;
    float P = 6.0;
    float T1 = fract((0.1 * phase + 3.0) / P) * P;
    float T2 = fract(0.1 * phase / P) * P;
    float blendT = 0.5 + 0.5 * sin(0.1 * phase * 3.14159265 / 3.0 - 1.5707963);
    float drift = 0.03 * phase;

    // Wrap the angular coordinate *before* the time drift, so the wrapped
    // lane's seam stays pinned at the front where the raw lane masks it.
    float xRaw = theta * nScale;
    float xWrap = fmod(xRaw + wrapPeriod * 8.0, wrapPeriod);
    float yA = (T1 - radialOffset) * nScale;
    float yB = (T2 - radialOffset) * nScale;
    float2 nA = ollin_ring_fbm2(float2(xRaw, yA) + drift, float2(xWrap, yA) + drift, octaves);
    float2 nB = ollin_ring_fbm2(float2(xRaw, yB) + drift, float2(xWrap, yB) + drift, octaves);
    float seam = smoothstep(-0.25, 0.25, uv.x);   // raw lane where its seam is far
    float noise = mix(mix(nA.y, nA.x, seam), mix(nB.y, nB.x, seam), blendT);

    uv *= (0.8 + 1.2 * noise);                    // the ring outline billows
    float d = length(uv);
    float ring = (1.0 - smoothstep(radius, radius + thickness, d))
               * smoothstep(radius - fill * fill * fill * thickness, radius, d);

    float mixer = ring * ring * float(count - 1); // square favors the hot bands
    float4 c = ollin_pat_stop(colors[count - 1]);
    for (int k = 1; k < count; k++) {
        float lt = clamp(mixer - float(k - 1), 0.0, 1.0);
        c = mix(c, ollin_pat_stop(colors[count - 1 - k]), lt);
    }
    c *= ring;
    return ollin_pat_out(ollin_pat_over(c, ollin_pat_stop(back)));
}

// MARK: - colorPanels
//
// Translucent panes fanning about a central vertical axis in fake perspective:
// each pane is the analytic intersection of the eye ray with a plane through
// the origin rotated by its angle: z = uv.y / (sin A − uv.y·cos A) is the whole
// illusion; the rest is scheduling. Panes fade three ways (spacing ramp, angle
// ramp, depth fades) so a full fan revolves without pops, and near-edge-on
// panes fade out rather than flashing as one-pixel lines.

struct OllinPanel { float mask; float map; };

static OllinPanel ollin_panel(float2 uv, float A, float invLength, float skew,
                              float blur, float aa) {
    OllinPanel p; p.mask = 0.0; p.map = 0.0;
    float sinA = sin(A), cosA = cos(A);
    float denom = sinA - uv.y * cosA;
    if (abs(denom) < 0.01) return p;              // grazing: no stable hit
    float z = uv.y / denom;
    if (z <= 0.0 || z > 0.5) return p;            // behind the eye / past the fan
    float zRatio = 2.0 * z;
    p.map = 1.0 - zRatio;                          // 0 at the axis end, 1 near
    float x = uv.x * (cosA * z + 1.0) * invLength;
    float zOffset = zRatio - 0.5;
    float left = -0.5 + zOffset * skew;
    float right = 0.5 - zOffset * skew;
    float blurX = aa + 2.0 * p.map * blur;
    // Sharp-inner / soft-outer bevels, then squared coverage: the pane edges
    // thin toward the axis instead of haloing.
    float m = smoothstep(left - blurX, left + 0.25 * blurX, x)
            * (1.0 - smoothstep(right - 0.25 * blurX, right + blurX, x));
    m *= mix(0.0, m, smoothstep(0.0, 0.01, p.map));
    float midScreen = abs(sinA);
    if (midScreen < 0.07) { m *= midScreen * 15.0; }   // fade near edge-on
    p.mask = m;
    return p;
}

fragment float4 ollin_gen_color_panels(PresentOut in [[stage_in]],
                                       constant float4 *params [[buffer(0)]]) {
    int count = int(params[0].x);
    float aspect = params[0].y, density = params[0].z, len = params[0].w;
    float skew = params[1].x, blur = params[1].y, gradient = params[1].z, phase = params[1].w;
    float fadeIn = params[2].x, fadeOut = params[2].y;
    int panels = int(params[2].z);
    float nrm = params[2].w;
    float4 back = params[3];
    constant float4 *colors = params + 4;

    float2 uv = ollin_pat_square(in.uv, aspect) * 1.5625;
    float t = fract(0.01 * phase);
    // Two half-phase pane sets; only one runs per half-period, and the 0.5
    // stagger swaps families at the wrap, which is what loops it seamlessly.
    int activeSet = (t < 0.5) ? 1 : 0;
    float aa = 0.005;
    float invLength = 1.5 / max(len, 0.001);
    float panelGrad = 1.0 - gradient;

    float4 acc = float4(0.0);
    // Advancing (+t) family first, painted behind; low pane indices frontmost.
    for (int i = 0; i < panels; i++) {
        int idx = panels - 1 - i;
        float offset = float(idx) / float(panels) + (activeSet == 1 ? 0.5 : 0.0);
        float df = nrm * fract(t + offset);
        float angleNorm = df / density;
        if (df >= 0.5 || angleNorm >= 0.3) continue;
        float smoothD = clamp((0.5 - df) / 0.1, 0.0, 1.0) * clamp(df / 0.01, 0.0, 1.0);
        float smoothA = clamp((0.3 - angleNorm) / 0.05, 0.0, 1.0);
        if (smoothD * smoothA < 0.001) continue;
        angleNorm = min(angleNorm, 0.5);
        OllinPanel pan = ollin_panel(uv, angleNorm * 6.2831853 + 3.14159265,
                                     invLength, skew, blur, aa);
        if (pan.mask <= 0.001) continue;
        float mask = pan.mask * smoothD * smoothA;
        float fade = (1.0 - smoothstep(0.97 - 0.97 * fadeIn, 1.0, pan.map))
                   * smoothstep(-0.2 * (1.0 - fadeOut), fadeOut, pan.map);
        int ci = idx % count;
        float gmix = max(0.0, smoothstep(0.0, 0.45, pan.map) - panelGrad);
        float4 col = mix(ollin_pat_stop(colors[ci]),
                         ollin_pat_stop(colors[(ci + 1) % count]), gmix);
        acc = ollin_pat_over(col * (fade * mask), acc);
    }
    // Receding (−t) family over it, palette mirrored across the axis.
    for (int i = 0; i < panels; i++) {
        int idx = panels - 1 - i;
        float offset = float(idx) / float(panels) + (activeSet == 0 ? 0.5 : 0.0);
        float df = nrm * fract(-t + offset);
        float angleNorm = -df / density;
        if (df >= 0.5 || angleNorm < -0.3) continue;
        float smoothD = clamp((0.5 - df) / 0.1, 0.0, 1.0) * clamp(df / 0.01, 0.0, 1.0);
        float smoothA = clamp((angleNorm + 0.3) / 0.05, 0.0, 1.0);
        if (smoothD * smoothA < 0.001) continue;
        OllinPanel pan = ollin_panel(uv, angleNorm * 6.2831853 + 3.14159265,
                                     invLength, skew, blur, aa);
        float mask = pan.mask * smoothD * smoothA;
        if (mask <= 0.001) continue;
        float fade = (1.0 - smoothstep(0.97 - 0.97 * fadeIn, 1.0, pan.map))
                   * smoothstep(-0.2 * (1.0 - fadeOut), fadeOut, pan.map);
        int ci = (count - (idx % count)) % count;
        float gmix = max(0.0, smoothstep(0.0, 0.45, pan.map) - panelGrad);
        float4 col = mix(ollin_pat_stop(colors[ci]),
                         ollin_pat_stop(colors[(ci + 1) % count]), gmix);
        acc = ollin_pat_over(col * (fade * mask), acc);
    }
    return ollin_pat_out(ollin_pat_over(acc, ollin_pat_stop(back)));
}

// MARK: - spiral
//
// The level set of fract(r^density + θ/2π): an Archimedean spiral at density 1,
// compressing into a whirlpool below it. AA width derives from fwidth of the
// *pre-fract* field (the fract'd value spikes at seams), with an adaptive
// multiplier widening the filter when strokes go extremely thin or fat, the
// moiré guard for the compressed far turns.

fragment float4 ollin_gen_spiral(PresentOut in [[stage_in]],
                                 constant float4 *params [[buffer(0)]]) {
    float aspect = params[0].x, density = params[0].y;
    float distortion = params[0].z, strokeWidth = params[0].w;
    float taper = params[1].x, cap = params[1].y;
    float noiseAmt = params[1].z, noiseScale = params[1].w;
    float softness = params[2].x, scale = params[2].y, phase = params[2].z;
    float4 fg = params[3], bg = params[4];

    float2 uv = ollin_pat_square(in.uv, aspect) * 21.6 * scale;
    float lRaw = max(length(uv), 1e-6);
    float l = pow(lRaw, density);                  // < 1 compresses outer turns
    float thetaN = (ollin_angle(uv) - phase) / 6.2831853;
    float nf = 16.0 * noiseScale * noiseScale * noiseScale;
    thetaN += 0.125 * noiseAmt * ollin_pat_noise(nf * uv * 0.25);

    float offset = l + thetaN
                 - distortion * sin(4.0 * l - 0.5 * phase) * cos(3.14159265 + l + 0.5 * phase);
    float stripe = fract(offset);
    float shape = 2.0 * abs(stripe - 0.5);

    float width = 1.0 - clamp(strokeWidth, 0.005 * taper, 1.0);
    // Round the innermost turn into a dot instead of a pinched wedge.
    float wCap = mix(width, (1.0 - stripe) * (1.0 - step(0.5, stripe)),
                     1.0 - clamp(l, 0.0, 1.0));
    width = mix(width, wCap, cap);
    width *= 1.0 - clamp(taper, 0.0, 1.0) * l;

    float fw = fwidth(offset);
    float fwMult = 4.0 - 3.0 * smoothstep(0.05, 0.4, 2.0 * strokeWidth)
                        * smoothstep(0.05, 0.4, 2.0 * (1.0 - strokeWidth));
    float px = mix(fwMult * fw, fwidth(shape), clamp(fw, 0.0, 1.0));
    float res = smoothstep(width - px - softness, width + px + softness, shape);

    float4 c = ollin_pat_stop(fg) * res;
    return ollin_pat_out(ollin_pat_over(c, ollin_pat_stop(bg)));
}

// MARK: - waves
//
// A displaced-stripe pattern: sin((y + profile(x))·π/spacing) thresholded at a
// duty cycle. The profile morphs continuously zigzag → sine → two irregular
// mixes as `shape` runs 0…3.

fragment float4 ollin_gen_waves(PresentOut in [[stage_in]],
                                constant float4 *params [[buffer(0)]]) {
    float aspect = params[0].x, shape = params[0].y;
    float frequency = params[0].z, amplitude = params[0].w;
    float spacing = params[1].x, proportion = params[1].y;
    float softness = params[1].z, scale = params[1].w;
    float phase = params[2].x;
    float4 fg = params[3], bg = params[4];

    float2 uv = ollin_pat_square(in.uv, aspect) * 24.0 * scale;
    float x = uv.x + phase;

    float zigzag = 2.0 * abs(fract(x * frequency) - 0.5);
    float wave = 0.5 * cos(6.2831853 * x * frequency);
    float irregular = sin(0.25 * 6.2831853 * x * frequency) * cos(6.2831853 * x * frequency);
    float irregular2 = 0.75 * (sin(6.2831853 * x * frequency)
                             + 0.5 * cos(3.14159265 * x * frequency));
    float profile = mix(zigzag, wave, smoothstep(0.0, 1.0, shape));
    profile = mix(profile, irregular, smoothstep(1.0, 2.0, shape));
    profile = mix(profile, irregular2, smoothstep(2.0, 3.0, shape));
    profile *= 2.0 * amplitude;

    float s = 0.5 + 0.5 * sin((uv.y + profile) * 3.14159265 / (0.001 + spacing));
    float dc = 1.0 - proportion;
    float aa = 0.0001 + fwidth(s);
    float res = smoothstep(dc - softness - aa, dc + softness + aa, s);

    float4 c = ollin_pat_stop(fg) * res;
    return ollin_pat_out(ollin_pat_over(c, ollin_pat_stop(bg)));
}

// MARK: - dotOrbit
//
// Worley cells with animated feature points: each dot orbits its own cell
// center with a per-cell phase and a slow precession of the orbit axis. The
// roam is capped at a quarter cell so a feature point can never leave the 3×3
// search window (no popping dots). Colors quantize the palette walk into flat
// shades (smooth gradients would read as blur; quantized reads as print).

fragment float4 ollin_gen_dot_orbit(PresentOut in [[stage_in]],
                                    constant float4 *params [[buffer(0)]]) {
    int count = int(params[0].x);
    float aspect = params[0].y, scale = params[0].z, size = params[0].w;
    float sizeVariation = params[1].x, spread = params[1].y;
    float steps = params[1].z, phase = params[1].w;
    float4 back = params[2];
    constant float4 *colors = params + 3;

    float2 uv = ollin_pat_square(in.uv, aspect) * 16.2 * scale + 100.0;
    float t = 1.5 * phase - 10.0;

    float best = 1e9;
    float2 bestRand = float2(0.0);
    float2 cell = floor(uv);
    for (int dy = -1; dy <= 1; dy++) {
        for (int dx = -1; dx <= 1; dx++) {
            float2 id = cell + float2(dx, dy);
            float2 rnd = hash22(id);
            float2 orbit = 0.25 * spread * cos(t + 6.2831853 * rnd);
            orbit = ollin_rot2(orbit, hash12(rnd) * 6.2831853 + 0.1 * t);
            float2 p = id + 0.501 + orbit;
            float d = length(uv - p);
            if (d < best) { best = d; bestRand = rnd; }
        }
    }

    float radius = max(0.25 * size - 0.5 * sizeVariation * bestRand.y, 0.0);
    float w = fwidth(best) + 1e-4;
    float dots = 1.0 - smoothstep(radius - w, radius + w, best);

    // Closed palette cycle, quantized to `steps` flat shades per stop.
    float m = bestRand.x * float(count);
    int k = int(floor(m));
    float f = round(fract(m) * steps) / max(steps, 1.0);
    float4 c = mix(ollin_pat_stop(colors[k % count]),
                   ollin_pat_stop(colors[(k + 1) % count]), f);
    return ollin_pat_out(ollin_pat_over(c * dots, ollin_pat_stop(back)));
}

// MARK: - grainGradient
//
// Multi-stop banding of a scalar field with the grain added to the *field
// before quantization*, and that's the whole effect: band boundaries tear into
// granules while flat regions stay clean. The grain samples in layer-pixel
// space so it never scales with the composition, and both grain terms are
// normalized by the stop count so their strength feels constant as the
// palette changes.

fragment float4 ollin_gen_grain_gradient(PresentOut in [[stage_in]],
                                         constant float4 *params [[buffer(0)]]) {
    int count = int(params[0].x);
    float aspect = params[0].y;
    int shape = int(params[0].z);
    float softness = params[0].w;
    float intensity = params[1].x, noiseAmt = params[1].y;
    float t = 0.1 * (params[1].z + 7.0);
    float heightPx = params[1].w;
    float4 back = params[2];
    constant float4 *colors = params + 3;

    float2 sq = ollin_pat_square(in.uv, aspect);
    float s = 0.0;
    if (shape == 0) {                          // wave: a sloshing divide
        float2 uv = sq * 4.0;
        float w = cos(0.5 * uv.x - 4.0 * t) * sin(1.5 * uv.x + 2.0 * t)
                * (0.75 + 0.25 * cos(6.0 * t));
        s = 1.0 - smoothstep(-1.0, 1.0, uv.y + w);
    } else if (shape == 1) {                   // dots: columns scroll at random speeds
        float2 uv = sq * 5.4;
        float col = floor(uv.x / 3.14159265);
        // Sign and magnitude share one hash, so one drift direction is
        // systematically faster: the per-column emphasis.
        float r = hash11(col * 100.0);
        float speed = sign(r - 0.5) * pow(4.0 * r, 0.3);
        s = pow(abs(sin(uv.x) * cos(uv.y - 5.0 * speed * t)), 4.0);
    } else if (shape == 2) {                   // truchet: flipped quarter-arc bands
        float2 uv = sq * 5.4;
        float n = 0.1 * (ollin_vnoise(0.4 * uv - 3.75 * t) - 0.5);
        float2 f = fract(uv);
        float h = hash12(floor(uv));
        if (h > 0.75) { f = 1.0 - f; }
        else if (h > 0.5) { f.x = 1.0 - f.x; }
        else if (h > 0.25) { f.y = 1.0 - f.y; }
        float d1 = length(f), d2 = length(1.0 - f);
        float band1 = smoothstep(0.2, 0.55, d1 + n) * (1.0 - smoothstep(0.45, 0.8, d1 - n));
        float band2 = smoothstep(0.2, 0.55, d2 + n) * (1.0 - smoothstep(0.45, 0.8, d2 - n));
        s = clamp(pow(band1 + band2, 1.5), 0.0, 1.0);
    } else if (shape == 3) {                   // corners: two point-symmetric box masks
        float2 u2 = float2(sq.x, -sq.y) * 0.6;
        float2 outer = float2(0.5);
        float2 bl = smoothstep(float2(0.0), outer,
                               u2 + float2(0.1 + 0.1 * sin(3.0 * t), 0.2 - 0.1 * sin(5.25 * t)));
        float2 tr = smoothstep(float2(0.0), outer, 1.0 - u2);
        s = 1.0 - bl.x * bl.y * tr.x * tr.y;
        u2 = -u2;
        bl = smoothstep(float2(0.0), outer,
                        u2 + float2(0.1 + 0.1 * sin(3.0 * t), 0.2 - 0.1 * cos(5.25 * t)));
        tr = smoothstep(float2(0.0), outer, 1.0 - u2);
        s -= bl.x * bl.y * tr.x * tr.y;
        s = 1.0 - smoothstep(0.0, 1.0, s);
    } else if (shape == 4) {                   // ripple: concentric chirped rings
        float2 uv = sq * 4.0;
        float d = length(0.8 * uv);
        s = 0.5 + 0.5 * sin(5.0 * pow(d, 1.2) - 3.0 * t);
    } else if (shape == 5) {                   // blob: orbiting metaballs, self-edged
        float2 uv = sq * 1.6;
        float t2 = 2.0 * t;
        for (int i = 0; i < 4; i++) {
            float fi = float(i);
            float a = 0.37 * fi;
            float b = 0.6 + fract(fi / 3.0) * 0.9;
            float c = 0.8 + fract((fi + 1.0) / 4.0);
            float2 p = 0.35 * float2(sin(b * t2 + a), cos(c * t2 + 1.5 * a));
            s += 0.5 * pow(1.0 - clamp(length(uv - p), 0.0, 1.0), 5.0);
        }
        s = smoothstep(0.0, 0.9, s);
        s *= smoothstep(0.25, 0.3, s);         // the outline that makes it liquid
    } else {                                    // sphere: a Lambert-lit ball
        float2 uv = sq * 2.2;
        float d = 1.0 - dot(uv, uv);
        if (d > 0.0) {
            float3 p = float3(uv, sqrt(d));
            float3 lightDir = normalize(float3(cos(1.5 * t), 0.8, sin(1.25 * t)));
            s = 0.5 + 0.5 * dot(lightDir, p);
        }
    }

    // Screen-anchored grain, centered lanes so the bands don't bias.
    float2 g = in.uv * float2(aspect, 1.0) * heightPx;
    float base = ollin_pat_noise(0.5 * g);
    float lane0 = ollin_fbm(0.002 * g + 10.0) - 0.5;
    float lane1 = ollin_fbm(0.003 * g) - 0.5;
    float lane2 = ollin_fbm(0.001 * g) - 0.5;
    float lane3 = ollin_fbm(ollin_rot2(0.4 * g, 2.0)) - 0.5;
    float grainDist = base * ollin_pat_noise(0.2 * g) - lane0 - lane1;
    // Thresholded so the sparkle collects at band edges instead of dusting the
    // whole field.
    float sparkle = clamp(0.75 * base - lane3 - lane2 - 0.35, 0.0, 1.0);

    float fCount = float(count);
    s += intensity * (2.0 / fCount) * grainDist;
    s += noiseAmt * (10.0 / fCount) * sparkle;

    float aa = fwidth(s);
    s = clamp(s - 0.5 / fCount, 0.0, 1.0);
    float total = smoothstep(0.0, softness + 2.0 * aa, clamp(s * fCount, 0.0, 1.0));
    float mixer = s * (fCount - 1.0);
    float4 c = ollin_pat_stop(colors[0]);
    for (int i = 1; i < count; i++) {
        float lt = smoothstep(0.5 - 0.5 * softness - aa, 0.5 + 0.5 * softness + aa,
                              clamp(mixer - float(i - 1), 0.0, 1.0));
        c = mix(c, ollin_pat_stop(colors[i]), lt);
    }
    return ollin_pat_out(ollin_pat_over(c * total, ollin_pat_stop(back)));
}

// MARK: - pulsingBorder
//
// A rounded-box SDF band hugging the layer edge, with per-color light spots
// racing the perimeter as angular sector masks, a |sin|^10 double-thump
// heartbeat, smoke wisps that widen the band (so the racing spots illuminate
// them), and dual over/additive accumulation whose crossfade is the bloom.
// The bloom factor runs to 4x on purpose: past pure addition it extrapolates
// into an over-bright glow. Softness widens the band toward 3x thickness and
// feathers it inward, with per-corner fade circles evening out the rounded
// corners.

struct OllinBorderBand { float band; float circles; };

static OllinBorderBand ollin_border_box(float2 uv, float2 halfSize, float dist,
                                        float cornerDistance, float thickness,
                                        float softness) {
    float borderDist = abs(dist);
    float aa = 2.0 * fwidth(dist);
    float e0 = mix(thickness, -thickness, softness), e1 = thickness + aa;
    float border = 1.0 - smoothstep(min(e0, e1), max(e0, e1), borderDist);
    float circles = 0.0;
    circles = mix(1.0, circles, smoothstep(0.0, 1.0, length((uv + halfSize) / thickness)));
    circles = mix(1.0, circles, smoothstep(0.0, 1.0, length((uv - float2(-halfSize.x, halfSize.y)) / thickness)));
    circles = mix(1.0, circles, smoothstep(0.0, 1.0, length((uv - float2(halfSize.x, -halfSize.y)) / thickness)));
    circles = mix(1.0, circles, smoothstep(0.0, 1.0, length((uv - halfSize) / thickness)));
    float aac = fwidth(cornerDistance);
    float cornerFade = smoothstep(0.0, mix(aac, thickness, softness), cornerDistance) * circles;
    OllinBorderBand out;
    out.band = border + cornerFade;
    out.circles = circles;
    return out;
}

fragment float4 ollin_gen_pulsing_border(PresentOut in [[stage_in]],
                                         constant float4 *params [[buffer(0)]]) {
    int count = int(params[0].x);
    float aspect = params[0].y, roundness = params[0].z, thickness = params[0].w;
    float softness = params[1].x, intensity = params[1].y;
    float bloomK = params[1].z;
    int spots = int(params[1].w);
    float spotSize = params[2].x, pulseK = params[2].y;
    float smokeK = params[2].z, smokeScale = params[2].w;
    float phase = params[3].x;
    float mL = params[3].y, mR = params[3].z, mT = params[3].w, mB = params[4].x;
    float4 back = params[5];
    constant float4 *colors = params + 6;

    float2 sq = (in.uv - 0.5) * float2(aspect, 1.0) / min(aspect, 1.0);
    float2 halfSize = 0.5 * float2(aspect, 1.0) / min(aspect, 1.0);
    sq -= float2((mL - mR) * 0.5, (mT - mB) * 0.5);
    halfSize -= float2((mL + mR) * 0.5, (mT + mB) * 0.5);
    float t = 1.2 * (phase + 109.0);

    float th = 0.5 * thickness * min(halfSize.x, halfSize.y);
    halfSize -= mix(th, 0.0, softness);
    float radius = mix(0.0, min(halfSize.x, halfSize.y), roundness);
    float2 d2 = abs(sq) - halfSize + radius;
    float outside = length(max(d2, 0.0001)) - radius;
    float inside = min(max(d2.x, d2.y), 0.0001);
    float cornerDistance = abs(min(max(d2.x, d2.y) - 0.45 * radius, 0.0));
    float dist = outside + inside;

    // The heartbeat: lub, then a softer dub 0.15 later.
    float bx = 0.18 * phase;
    float beat = clamp(pow(abs(sin(6.2831853 * bx)), 10.0)
                       + 0.6 * pow(abs(sin(6.2831853 * (bx - 0.15))), 10.0), 0.0, 1.0);
    float pulse = pulseK * beat;

    float bt = mix(th, 3.0 * th, softness);
    float border = ollin_border_box(sq, halfSize, dist, cornerDistance, bt, softness).band;
    border = pow(clamp(border, 0.0, 1.0), 1.0 + softness);

    // Smoke widens the band, so the racing spots light it up.
    float2 smokeUV = 0.3 * smokeScale * sq * 10.8;
    float smoke = clamp(3.0 * ollin_vnoise(2.7 * smokeUV + 0.5 * t), 0.0, 1.0);
    smoke -= ollin_vnoise(3.4 * smokeUV - 0.5 * t);
    float smokeTh = clamp(th + 0.2, 0.1, 0.4);
    smoke *= ollin_border_box(sq, halfSize, dist, cornerDistance, smokeTh, 1.0).band;
    smoke = 30.0 * smoke * smoke;
    smoke *= 0.5 * smokeK * smokeK;
    smoke *= mix(1.0, pulse, pulseK);
    border = clamp(border + clamp(smoke, 0.0, 1.0), 0.0, 1.0);

    float angle = ollin_angle(sq) / 6.2831853;
    float bloom = 4.0 * bloomK;                       // unclamped: extrapolates
    float intensityScale = 1.0 + (1.0 + 4.0 * softness) * intensity;

    float3 blendC = float3(0.0), addC = float3(0.0);
    float blendA = 0.0, addA = 0.0;
    for (int c = 0; c < count; c++) {
        float fc = float(c);
        float4 colP = ollin_pat_stop(colors[c]);
        for (int sp = 0; sp < spots; sp++) {
            float fs = float(sp);
            float2 randVal = hash22(float2(fs * 10.0 + 2.0, 40.0 + fc));
            float speed = (0.1 + 0.15 * abs(sin(fs * (2.0 + fc)) * cos(fs * (2.0 + 2.5 * fc)))) * t
                        + randVal.x * 3.0;
            speed *= mix(1.0, -1.0, step(0.5, randVal.y));
            float mask = 0.5 + 0.5 * mix(sin(t + fs * (5.0 - 1.5 * fc)),
                                         cos(t + fs * (3.0 + 1.3 * fc)),
                                         step(fmod(fc, 2.0), 0.5));
            float p = clamp(2.0 * pulseK - randVal.x, 0.0, 1.0);
            mask = mix(mask, pulse, p);
            float atg = fract(angle + speed);
            float sz = 0.05 + 0.6 * spotSize * spotSize + 0.05 * randVal.x;
            sz = mix(sz, 0.1, p);
            float sector = smoothstep(0.5 - sz, 0.5, atg) * (1.0 - smoothstep(0.5, 0.5 + sz, atg));
            sector = clamp(sector * mask * border * intensityScale, 0.0, 1.0);
            float3 srcC = colP.rgb * sector;
            float srcA = colP.a * sector;
            blendC += (1.0 - blendA) * srcC;          // new spots behind the stack
            blendA += (1.0 - blendA) * srcA;
            addC += srcC;
            addA += srcA;
        }
    }
    float3 accumC = mix(blendC, addC, bloom);
    float accumA = clamp(mix(blendA, addA, bloom), 0.0, 1.0);
    return ollin_pat_out(ollin_pat_over(float4(accumC, accumA), ollin_pat_stop(back)));
}

// MARK: - godRays
//
// Crepuscular rays as polar value noise: streaks = noise(angle·freq, radius −
// scroll)^exponent, two fields multiplied so `breakup` chops streaks into
// dashes, one drifting layer per color. atan2's branch cut is hidden by
// evaluating the field on two parameterizations (−π…π and 0…2π; their seams
// sit on opposite sides) blended across the cut. The bloom parameter crossfades the
// layer stack from alpha compositing to additive light.

fragment float4 ollin_gen_god_rays(PresentOut in [[stage_in]],
                                   constant float4 *params [[buffer(0)]]) {
    int count = int(params[0].x);
    float aspect = params[0].y;
    float2 srcPos = (float2(params[0].z, params[0].w) - 0.5)
                  * float2(aspect, 1.0) / min(aspect, 1.0);
    float density = params[1].x, breakup = params[1].y;
    float coreSize = params[1].z, coreIntensity = params[1].w;
    float intensity = params[2].x, bloom = params[2].y;
    float t = 0.2 * params[2].z;
    float4 bloomTint = params[3];
    float4 back = params[4];
    constant float4 *colors = params + 5;

    float2 sq = ollin_pat_square(in.uv, aspect);
    float2 rel = sq - srcPos;
    float radius = length(rel);

    float dens = 6.0 * density;
    if (density > 0.5) { float e = 4.5 * (density - 0.5); dens += e * e * e * e; }
    float rayExp = 4.0 - 3.0 * intensity;

    float4 acc = float4(0.0);
    for (int i = 0; i < count; i++) {
        float fi = float(i);
        float2 p = ollin_rot2(rel, fi + 1.0);
        float a1 = ollin_angle(p);                       // −π…π, seam at ±π
        float a2 = fract(a1 / 6.2831853) * 6.2831853;      // 0…2π, seam at 0
        float f = mix(1.0, 3.0 + 0.5 * fi, hash11(fi * 15.0)) * dens;
        float r1 = radius * (1.0 + 0.4 * fi) - 3.0 * t;
        float r2 = 0.5 * radius * (1.0 + 6.5 * breakup) - 2.0 * t;
        // The radial noise cell spans ~the whole canvas radius: that stretch is
        // what turns noise into long beams rather than haze.
        float seam = smoothstep(-0.15, 0.15, p.x);
        float n1 = mix(pow(ollin_vnoise(float2(a2 * f * 5.0, r1)), rayExp),
                       pow(ollin_vnoise(float2(a1 * f * 5.0, r1)), rayExp), seam);
        float n2 = mix(pow(ollin_vnoise(float2(a2 * f * 4.0, r2)), rayExp),
                       pow(ollin_vnoise(float2(a1 * f * 4.0, r2)), rayExp), seam);
        float ray = n1 * n2;

        float m = 10.0 * coreSize;
        float mid = pow(pow(coreIntensity, 0.3)
                        * (1.0 - smoothstep(0.02 * m, max(m, 1e-6), 3.0 * radius)), 5.0);
        ray = clamp(ray + (1.0 + 4.0 * ray) * mid, 0.0, 1.0);

        // Earlier colors stay frontmost: the accumulator composites OVER each
        // new layer, and bloom crossfades that stack toward pure addition.
        float4 src = ollin_pat_stop(colors[i]) * ray;
        acc = mix(ollin_pat_over(acc, src), acc + src, bloom);
    }
    // An extra glow wash over the lit areas, scaled by the bloom parameter.
    acc.rgb += ollin_pat_stop(bloomTint).rgb * acc.a * bloom;
    acc.a = min(acc.a, 1.0);
    return ollin_pat_out(ollin_pat_over(acc, ollin_pat_stop(back)));
}

// MARK: - Design filters (texture -> texture)
//
// The image-filter siblings of the pattern generators above. They read and
// write the premultiplied-linear intermediate like every ollin_fx_* pass; the
// chrome/heat/smoke palettes convert through the same sRGB working space as
// the generators so their designer colors read true. The alpha-shape effects
// (liquid metal, heatmap, gem smoke) receive smooth interior/halo fields as
// extra textures: the layer's alpha Gaussian-blurred at one or two radii, a
// crease-free stand-in for a solved interior-inflation field.

// Extract the layer's alpha as a grayscale mask (the blur source).
fragment float4 ollin_fx_alpha_mask(PresentOut in [[stage_in]],
                                    texture2d<float> src [[texture(0)]],
                                    sampler samp [[sampler(0)]],
                                    constant float4 *params [[buffer(0)]]) {
    float a = src.sample(samp, in.uv).a;
    return float4(a, a, a, 1.0);
}

// A soft window that fades samples pushed past the layer's edge, so displaced
// reads feather out instead of clamp-streaking.
static inline float ollin_fx_window(float2 uv, float softness) {
    float s = max(softness, 1e-4);
    return smoothstep(0.0, s, uv.x) * (1.0 - smoothstep(1.0 - s, 1.0, uv.x))
         * smoothstep(0.0, s, uv.y) * (1.0 - smoothstep(1.0 - s, 1.0, uv.y));
}

// flutedGlass: per-flute 1D refraction (params[0]: flutes, aspect, shape,
// profile; params[1]: distortion, shift, stretch, blur; params[2]: edges,
// highlights, shadows, angle; params[3]: margins l/r/t/b; params[4]/[5]:
// highlight/shadow colors). The image is sliced into flutes and each slice's
// sampling coordinate is displaced by a refraction profile; the floor and
// fract parts travel separately so refraction never leaks across a flute
// boundary. Each profile carries its own wide border fade (the displacement
// relaxes toward mid-flute rather than zero) and a frame-fade weight that
// feeds the edge softness, which is what keeps the slices chunky instead of
// combed.

static inline float2 ollin_flute_rotA(float2 p, float a, float aspect) {
    p.x *= aspect;
    p = ollin_rot2(p, a);
    p.x /= aspect;
    return p;
}

// fract with the seam folded back on itself inside a derivative-wide band, so
// quantities derived from it don't alias at flute boundaries.
static inline float ollin_flute_sfract(float x) {
    float f = fract(x);
    float w = fwidth(x);
    float band = smoothstep(-w, w, abs(f - 0.5) - 0.5);
    return mix(f, 1.0 - f, band);
}

static inline float ollin_flute_frame(float2 uv, float th) {
    float t2 = max(th, 1e-4);
    return smoothstep(0.0, t2, uv.y) * (1.0 - smoothstep(1.0 - t2, 1.0, uv.y))
         * smoothstep(0.0, t2, uv.x) * (1.0 - smoothstep(1.0 - t2, 1.0, uv.x));
}

fragment float4 ollin_fx_fluted_glass(PresentOut in [[stage_in]],
                                      texture2d<float> src [[texture(0)]],
                                      sampler samp [[sampler(0)]],
                                      constant float4 *params [[buffer(0)]]) {
    float flutes = params[0].x, aspect = params[0].y;
    int shape = int(params[0].z), profile = int(params[0].w);
    float uDistortion = params[1].x, shift = params[1].y;
    float uStretch = params[1].z, uBlur = params[1].w;
    float edges = params[2].x, uHighlights = params[2].y;
    float uShadows = params[2].z, angle = params[2].w;
    float4 mg = params[3];
    float4 hlColor = params[4], shColor = params[5];
    float sizeT = clamp((200.0 - flutes) / 195.0, 0.0, 1.0);

    float2 uv0 = in.uv;

    // Margin masks: the effect region, an outer ring, and inner/outer strokes.
    float sw = 0.005;
    float mask = smoothstep(mg.x, mg.x + sw, uv0.x + sw)
               * smoothstep(mg.y, mg.y + sw, 1.0 - uv0.x + sw)
               * smoothstep(mg.z, mg.z + sw, uv0.y + sw)
               * smoothstep(mg.w, mg.w + sw, 1.0 - uv0.y + sw);
    float maskOuter = smoothstep(mg.x - sw, mg.x, uv0.x + sw)
                    * smoothstep(mg.y - sw, mg.y, 1.0 - uv0.x + sw)
                    * smoothstep(mg.z - sw, mg.z, uv0.y + sw)
                    * smoothstep(mg.w - sw, mg.w, 1.0 - uv0.y + sw);
    float maskStroke = maskOuter - mask;
    float maskInner = smoothstep(mg.x - 2.0 * sw, mg.x, uv0.x)
                    * smoothstep(mg.y - 2.0 * sw, mg.y, 1.0 - uv0.x)
                    * smoothstep(mg.z - 2.0 * sw, mg.z, uv0.y)
                    * smoothstep(mg.w - 2.0 * sw, mg.w, 1.0 - uv0.y);
    float maskStrokeInner = maskInner - mask;

    float2 p = (uv0 - 0.5) * flutes;
    p = ollin_flute_rotA(p, -angle, aspect);

    float patternY = p.y / aspect;
    float curve = 0.0;
    if (shape == 1) { curve = 0.5 + 0.5 * sin(0.5 * p.x) * sin(1.7 * p.x); }
    else if (shape == 2) { curve = 4.0 * sin(0.23 * patternY); }
    else if (shape == 3) { curve = 10.0 * abs(fract(0.1 * patternY) - 0.5); }
    else if (shape == 4) { curve = 0.5 + 0.5 * sin(0.5 * 3.14159265 * p.x)
                                       * cos(0.5 * 3.14159265 * patternY); }

    float toFract = p.x + curve;
    float2 fractOrig = fract(p);
    float2 floorOrig = floor(p);

    float x = ollin_flute_sfract(toFract);
    float xn = fract(toFract) + 0.0001;

    float hw = 2.0 * max(0.001, fwidth(toFract)) + 2.0 * maskStrokeInner;
    float highlights = 1.0 - smoothstep(0.0, hw, xn) * smoothstep(1.0, 1.0 - hw, xn);
    highlights = clamp(highlights * uHighlights, 0.0, 1.0) * mask;

    float shadows = pow(x, 1.3);
    float distortion = 0.0;
    float frameFade = 0.0;
    float aa = max(max(fwidth(xn), fwidth(p.x)), max(fwidth(toFract), 0.0001));
    float fadeX = 1.0;

    if (profile == 0) {                        // prism
        distortion = -pow(1.5 * x, 3.0) + (0.5 - shift);
        frameFade = pow(1.5 * x, 3.0);
        aa = max(0.2, aa) + mix(0.2, 0.0, sizeT);
        fadeX = smoothstep(0.0, aa, xn) * smoothstep(1.0, 1.0 - aa, xn);
        distortion = mix(0.5, distortion, fadeX);
    } else if (profile == 1) {                 // lens
        distortion = 2.0 * x * x - (0.5 + shift);
        frameFade = pow(abs(x - 0.5), 4.0);
        aa = max(0.2, aa) + mix(0.2, 0.0, sizeT);
        fadeX = smoothstep(0.0, aa, xn) * smoothstep(1.0, 1.0 - aa, xn);
        distortion = mix(0.5, distortion, fadeX);
        frameFade = mix(1.0, frameFade, 0.5 * fadeX);
    } else if (profile == 2) {                 // contour
        float across = 2.0 * (xn - 0.5), across2 = across * across;
        distortion = across2 * across2 * across2 - 0.25 - shift;
        frameFade = 1.0 - 2.0 * pow(abs(x - 0.4), 2.0);
        aa = 0.15 + mix(0.1, 0.0, sizeT);
        fadeX = smoothstep(0.0, aa, xn) * smoothstep(1.0, 1.0 - aa, xn);
        frameFade = mix(1.0, frameFade, fadeX);
    } else if (profile == 3) {                 // cascade
        x = xn;
        distortion = sin((x + 0.25) * 6.2831853);
        shadows = 0.5 + 0.5 * asin(clamp(distortion, -1.0, 1.0)) / (0.5 * 3.14159265);
        distortion = 0.5 * distortion - shift;
        frameFade = 0.5 + 0.5 * sin(x * 6.2831853);
    } else {                                    // flat
        distortion = 0.33 * (-pow(abs(x), 0.2) * x + 0.33 - 3.0 * shift);
        frameFade = 0.3 * smoothstep(0.0, 1.0, x);
        shadows = pow(x, 2.5);
        aa = max(0.1, aa) + mix(0.1, 0.0, sizeT);
        fadeX = smoothstep(0.0, aa, xn) * smoothstep(1.0, 1.0 - aa, xn);
        distortion *= fadeX;
    }

    shadows = min(shadows, 1.0) + maskStrokeInner;
    shadows = min(shadows * mask, 1.0) * uShadows * uShadows;
    shadows = clamp(shadows, 0.0, 1.0);

    distortion *= 3.0 * uDistortion;
    frameFade *= uDistortion;

    fractOrig.x += distortion;
    floorOrig = ollin_flute_rotA(floorOrig, angle, aspect);
    fractOrig = ollin_flute_rotA(fractOrig, angle, aspect);
    float2 uv = (floorOrig + fractOrig) / flutes;
    uv += pow(maskStroke, 4.0);
    uv += 0.5;
    uv = mix(uv0, uv, smoothstep(0.0, 0.7, mask));

    float blurPx = mix(0.0, 50.0, uBlur) * smoothstep(0.5, 1.0, mask);

    float edgeDistortion = (mix(0.0, 0.04, edges) + 0.06 * frameFade * edges) * mask;
    float frame = ollin_flute_frame(uv, edgeDistortion);

    float stretch = 1.0 - smoothstep(0.0, 0.5, xn) * smoothstep(1.0, 0.5, xn);
    stretch = stretch * stretch * mask
            * ollin_flute_frame(uv, 0.1 + 0.05 * mask * frameFade);
    uv.y = mix(uv.y, 0.5, uStretch * stretch);

    // Frost: a vertical blur in image space (premultiplied input, so plain
    // weighted averaging composites correctly).
    float heightPx = max(params[6].x, 1.0);
    float4 image = float4(0.0);
    if (blurPx > 0.5) {
        float wsum = 0.0;
        for (int i = -8; i <= 8; i++) {
            float o = float(i) / 8.0;
            float wgt = exp(-o * o * 3.0);
            image += wgt * src.sample(samp, uv + float2(0.0, o * blurPx / heightPx));
            wsum += wgt;
        }
        image /= wsum;
    } else {
        image = src.sample(samp, uv);
    }

    // Layered compositing: highlights in front, shadows behind them, the
    // refracted image underneath, all premultiplied.
    float3 color = hlColor.rgb * hlColor.a * highlights;
    float opacity = hlColor.a * highlights;

    shadows = mix(shadows * shColor.a, 0.0, highlights);
    color = mix(color, shColor.rgb * shColor.a, 0.5 * shadows);
    color += 0.5 * sqrt(shadows) * shColor.rgb;
    opacity = clamp(opacity + shadows, 0.0, 1.0);
    color = clamp(color, 0.0, 1.0);

    color += image.rgb * (1.0 - opacity) * frame;
    opacity += image.a * (1.0 - opacity) * frame;
    return float4(color, opacity);
}

// water: wave + caustic refraction (params[0]: scale, waves, refraction,
// edges; params[1]: highlights, phase, aspect; params[2]: highlight color).
// The caustic field is the iterated domain-rotated sine accumulation: each
// pass warps the next's phase while the cosine derivatives accumulate, and the
// squared sum concentrates into the thin bright filaments.
static inline float ollin_water_caustic(float2 p, float t, float s0) {
    float2 n = float2(0.1), acc = float2(0.1);
    float s = s0;
    for (int j = 0; j < 6; j++) {
        p = ollin_rot2(p, 0.5);
        n = ollin_rot2(n, 0.5);
        // Only even iterations carry the time drift, all one direction.
        float drift = (0.5 + 0.5 * float(j)) * (float(j % 2) - 1.0);
        float2 q = p * s + float(j) + n + drift * t;
        n += sin(q);
        acc += cos(q) / s;
        s *= 1.1;
    }
    return acc.x + acc.y + 1.0;
}

fragment float4 ollin_fx_water(PresentOut in [[stage_in]],
                               texture2d<float> src [[texture(0)]],
                               sampler samp [[sampler(0)]],
                               constant float4 *params [[buffer(0)]]) {
    float scale = params[0].x, waves = params[0].y;
    float refraction = params[0].z, edges = params[0].w;
    float highlights = params[1].x, t = params[1].y, aspect = params[1].z;
    float4 hl = params[2];

    float layering = params[1].w;
    float2 p = (in.uv - 0.5) * float2(aspect, 1.0) * 5.4 / (0.01 + 0.99 * scale);
    float w = ollin_pat_noise((0.3 + 0.1 * sin(t)) * 0.1 * p + float2(0.0, 0.4 * t));

    // Two registered caustic layers on the wave-displaced domain.
    float2 wd = waves * float2(1.0, -1.0) * w;
    float caustic = ollin_water_caustic(p + wd, 2.0 * t, 1.5)
                  + layering * ollin_water_caustic(p + 2.0 * wd, 1.5 * t, 2.0);
    caustic = caustic * caustic;

    // Border protection: the caustic displacement eases off near the edges
    // unless `edges` lets it through; the broad wave wobble stays unmasked.
    float m = smoothstep(0.0, 0.1, in.uv.x) * smoothstep(0.0, 0.1, 1.0 - in.uv.x)
            * smoothstep(0.0, 0.1, in.uv.y) * smoothstep(0.0, 0.1, 1.0 - in.uv.y);
    m = mix(m, 1.0, edges);

    float2 uvNew = in.uv + 0.1 * waves * w * float2(1.0, -1.0)
                 + 0.02 * refraction * caustic * m;
    float window = ollin_fx_window(uvNew, 0.004);
    float4 c = src.sample(samp, uvNew) * window;

    float mixF = clamp(0.05 * highlights * caustic, 0.0, 1.0);
    c.rgb = mix(c.rgb, hl.rgb * max(c.a, mixF), mixF);
    float spark = 0.025 * highlights * caustic * hl.a * (0.5 + 0.5 * w);
    c.rgb += hl.rgb * spark;
    c.a = min(c.a + spark, 1.0);
    return c;
}

// The crease kernel, the one `Heightfield.creaseProfile` evaluates on the
// CPU: the height a fold adds at `s`, the signed distance from the crease in
// units of its width. A cusp with a rounded tip (the exponential of the
// square root of the squared distance plus a floor), an asymmetric step that
// lifts the flank on the positive side and lowers the other, fading over a
// few widths, and a trough two widths out on both sides.
static inline float ollin_crease_profile(float s) {
    // Past eight widths the kernel is under a thousandth, and tanh of a far
    // distance overflows under fast math, so it is read at eight from there.
    s = clamp(s, -8.0, 8.0);
    const float f = 0.004;
    float cusp = exp(sqrt(f) - sqrt(s * s + f));
    float step = 0.3 * tanh(2.0 * s) * exp(-s * s / 8.0);
    float off = abs(s) - 2.0;
    float trough = -0.35 * exp(-off * off / 0.5);
    return cusp + step + trough;
}

// The kernel's slope across the crease, by a central difference: what tilts
// a normal.
static inline float ollin_crease_slope(float s) {
    const float e = 0.02;
    return (ollin_crease_profile(s + e) - ollin_crease_profile(s - e)) / (2.0 * e);
}

// paperTexture: emboss lighting of a synthesized paper height field
// (params[0]: contrast, roughness, fiber, crumples; params[1]: folds, drops,
// seed, aspect; params[2]/[3]: paper/shading colors). Five signals sum into a
// pseudo-normal lit by one Lambert dot: pixel-locked tooth, cellular crumple
// facets, curly fibers (the gradient magnitude of a domain-rotated fbm), fold
// creases (straight seeded creases shaped by the crease kernel above), and
// speckles. The image is nudged by the relief and re-lit by the same lighting
// so it sits *on* the paper.

static inline float ollin_paper_rough(float2 p) {
    float v = 0.0, amp = 0.5;
    float2 q = p * 0.35;
    for (int i = 0; i < 3; i++) {
        v += amp * ollin_vnoise(q);
        v += amp * 0.2 / exp(2.0 * abs(sin(0.2 * q.x + 0.5 * q.y)));
        q *= 2.0; amp *= 0.5;
    }
    return v;
}

static inline float ollin_paper_fbmrot(float2 p) {
    float v = 0.0, amp = 0.5;
    for (int i = 0; i < 4; i++) {
        v += amp * ollin_vnoise(p);
        p = ollin_rot2(p, 0.7) * 2.0;
        amp *= 0.6;
    }
    return v;
}

// The fiber extractor: gradient magnitude of the rotated fbm; the ridge lines
// of the gradient field read as curly filaments.
static inline float ollin_paper_fiber(float2 p) {
    const float e = 0.02;
    float dx = ollin_paper_fbmrot(p + float2(e, 0.0)) - ollin_paper_fbmrot(p - float2(e, 0.0));
    float dy = ollin_paper_fbmrot(p + float2(0.0, e)) - ollin_paper_fbmrot(p - float2(0.0, e));
    return length(float2(dx, dy)) / (2.0 * e) * 0.35;
}

static inline float ollin_paper_crumple(float2 p, float pw) {
    float2 cell = floor(p), f = fract(p);
    float acc = 0.0, wsum = 1e-5;
    for (int dy = -1; dy <= 1; dy++) {
        for (int dx = -1; dx <= 1; dx++) {
            float2 n = float2(dx, dy);
            float2 off = hash22(cell + n);
            float2 q = f - (n + off);
            float wgt = pow(max(smoothstep(0.0, 1.0, 1.0 - abs(q.x))
                                * smoothstep(0.0, 1.0, 1.0 - abs(q.y)), 0.0), pw);
            acc += wgt * hash12(cell + n + 7.7);
            wsum += wgt;
        }
    }
    return 2.0 * sqrt(acc / wsum);
}

fragment float4 ollin_fx_paper_texture(PresentOut in [[stage_in]],
                                       texture2d<float> src [[texture(0)]],
                                       sampler samp [[sampler(0)]],
                                       constant float4 *params [[buffer(0)]]) {
    float contrast = params[0].x, roughness = params[0].y;
    float fiber = params[0].z, crumples = params[0].w;
    float folds = params[1].x, drops = params[1].y;
    float seed = params[1].z, aspect = params[1].w;
    float4 paper = params[2], shading = params[3];

    float2 p5 = 5.0 * (in.uv - 0.5) * float2(aspect, 1.0);
    float2 px = in.position.xy;

    float roughSig = ollin_paper_rough(px + float2(1.0, 0.0))
                   - ollin_paper_rough(px - float2(1.0, 0.0));

    float2 cp = p5 * 3.0 + seed;
    // Sharp facets live at the coarse scale, soft ones at the finer one.
    float2 ce = float2(0.05, 0.0);
    float crumpleSig = (ollin_paper_crumple((cp + ce) * 0.5, 16.0) * ollin_paper_crumple(cp + ce, 2.0)
                      - ollin_paper_crumple((cp - ce) * 0.5, 16.0) * ollin_paper_crumple(cp - ce, 2.0));

    float fiberSig = 0.8 * fiber * (ollin_paper_fiber(p5 * 2.0 + seed) - 1.0);

    // Folds: five seeded creases, each a straight segment through the sheet
    // with soft ends, the crease kernel's slope across it tilting the normal
    // along the crease's own perpendicular, so each fold catches the light on
    // one flank and shades the other, as a folded sheet does.
    float2 foldN = float2(0.0);
    {
        const float w = 0.03;   // the cusp a few pixels wide on a full sheet
        for (int i = 0; i < 5; i++) {
            float2 rnd = hash22(float2(float(i) * 3.3 + seed, float(i) * 7.1 - seed));
            float2 fp = (rnd - 0.5) * 4.5;
            float2 more = hash22(float2(float(i) * 5.9 - seed, float(i) * 2.3 + seed));
            float fa = more.x * 6.28318530718;
            float reach = 1.2 + 1.6 * more.y;
            float2 dir = float2(cos(fa), sin(fa));
            float2 d = p5 - fp;
            float along = dot(d, dir);
            float across = dir.x * d.y - dir.y * d.x;
            float ends = 1.0 - smoothstep(reach - 0.3, reach + 0.3, abs(along));
            foldN += ollin_crease_slope(across / w) * ends * float2(-dir.y, dir.x);
        }
    }

    // Ink-drop speckles: tight Worley splotches.
    float dropSig = 0.0;
    {
        float2 dp = p5 * 2.2 + seed * 1.7;
        float2 cell = floor(dp), f = fract(dp);
        float dmin = 1e9;
        for (int dy = -1; dy <= 1; dy++) {
            for (int dx = -1; dx <= 1; dx++) {
                float2 n = float2(dx, dy);
                float2 q = n + hash22(cell + n) - f;
                dmin = min(dmin, length(q));
            }
        }
        dropSig = 1.0 - smoothstep(0.05, 0.14, dmin * 0.35);
    }

    float2 nxy = float2(0.0);
    nxy.x += 1.5 * roughSig * roughness;
    nxy += crumpleSig * crumples;
    nxy.x += fiberSig;
    nxy += 0.8 * foldN * folds * min(5.0 * contrast, 1.0);
    nxy += 3.0 * dropSig * drops * 0.15;

    float z = 9.5 - 9.0 * pow(max(contrast, 1e-3), 0.1);
    float3 lightDir = normalize(float3(1.0, -2.0, 1.0));
    float res = dot(normalize(float3(nxy, z)), lightDir);

    // The paper sheet: shading color scaled by the relief over the paper color.
    float3 sheet = mix(paper.rgb, shading.rgb, clamp(1.0 - res, 0.0, 1.0));

    // Lay the image on: nudge its lookup by the relief, re-light it.
    float2 imgUV = in.uv + 0.006 * nxy;
    float4 img = src.sample(samp, imgUV);
    img.rgb += 0.6 * pow(max(contrast, 1e-3), 0.4) * (res - 0.7) * img.a;

    float3 outRGB = mix(sheet, img.rgb / max(img.a, 1e-4), img.a);
    outRGB -= 0.02 * dropSig * drops;
    return float4(max(outRGB, 0.0), 1.0);
}

// liquidMetal: a 1D chrome band pattern indexed by a warped diagonal
// coordinate (params[0]: repetition, softness, dispersion, distortion;
// params[1]: contour, angle, phase, aspect; params[2]: tint; params[3]:
// layer height). The bands, the dome, and the highlights are one composition
// laid over the layer's own box, corner to corner, so the layer's shape is the
// composition's. Two things are not part of it and are measured in pixels: the
// silhouette's wrap, and the noise that wobbles the flow, whose cells are as
// wide as they are tall on a layer of any shape (the aspect is read for that).
// The interior-inflation field acts as curvature: the stripe
// direction compresses over an implied dome and freezes/slides along the
// silhouette. Each cycle is two hot hairlines and then one *wide* smooth
// bright-to-dark gradient spanning the rest of the cycle (the big glossy body
// gradient); the channels sample the pattern at dispersed phases, with the
// dispersion strongest off the dome and along one diagonal, which is what
// pools the warm fringes into localized hot blobs.

static float ollin_metal_pattern(float c1, float c2, float p, float3 w,
                                 float blur, float bumpB, float tint, float tintA) {
    float ch = mix(c2, c1, smoothstep(0.0, 2.0 * blur, p));
    float border = w[0];
    ch = mix(ch, c2, smoothstep(border, border + 2.0 * blur, p));
    border = w[0] + 0.4 * (1.0 - bumpB) * w[1];
    ch = mix(ch, c1, smoothstep(border, border + 2.0 * blur, p));
    border = w[0] + 0.5 * (1.0 - bumpB) * w[1];
    ch = mix(ch, c2, smoothstep(border, border + 2.0 * blur, p));
    border = w[0] + w[1];
    ch = mix(ch, c1, smoothstep(border, border + 2.0 * blur, p));
    float gradientT = (p - w[0] - w[1]) / w[2];
    float gradient = mix(c1, c2, smoothstep(0.0, 1.0, gradientT));
    ch = mix(ch, gradient, smoothstep(border, border + 0.5 * blur, p));
    // Tint as a color burn, so mid grays take the tint and highlights stay hot.
    ch = mix(ch, 1.0 - min(1.0, (1.0 - ch) / max(tint, 1e-4)), tintA);
    return ch;
}

fragment float4 ollin_fx_liquid_metal(PresentOut in [[stage_in]],
                                      texture2d<float> src [[texture(0)]],
                                      texture2d<float> field [[texture(1)]],
                                      sampler samp [[sampler(0)]],
                                      constant float4 *params [[buffer(0)]]) {
    float repetition = params[0].x, softness = params[0].y;
    float dispersion = params[0].z, distortion = params[0].w;
    float uContour = params[1].x, angle = params[1].y;
    float phase = params[1].z, aspect = max(params[1].w, 1e-3);
    float4 tint = params[2];
    float heightPx = max(params[3].x, 1.0);

    float t = 0.3 * (phase + 2.8);
    float2 uv = in.uv;
    float opacity = src.sample(samp, uv).a;

    // The solved inflation ramp: 1 at the silhouette, 0 at the deepest interior.
    float edge = clamp(field.sample(samp, uv).r, 0.0, 1.0);
    edge = pow(edge, 1.6) * smoothstep(0.0, 0.4, uContour);

    float2 rotatedUV = ollin_rot2(uv - 0.5, -angle + 1.2217304) + 0.5;
    float diag1 = rotatedUV.x - rotatedUV.y;
    float diag2 = rotatedUV.x + rotatedUV.y;

    float3 color1 = float3(0.98, 0.98, 1.0);
    float3 color2 = float3(0.1, 0.1, 0.1 + 0.1 * smoothstep(0.7, 1.3, diag2));

    float2 gradUV = uv - 0.5;
    float dist = length(gradUV + float2(0.0, 0.2 * diag1));
    gradUV = ollin_rot2(gradUV, (0.25 - 0.2 * diag1) * 3.14159265);
    float direction = gradUV.x;

    float bump = 1.0 - pow(1.8 * dist, 1.2);
    bump *= pow(uv.y, 0.3);

    float cycleWidth = repetition;
    float strip1Ratio = 0.12 / cycleWidth * (1.0 - 0.4 * bump);
    float strip2Ratio = 0.07 / cycleWidth * (1.0 + 0.4 * bump);
    float wideRatio = 1.0 - strip1Ratio - strip2Ratio;

    // In heights along both axes, so the wobble's cells are not stretched with the layer.
    float noise = ollin_pat_noise(2.0 * (float2(uv.x * aspect, uv.y) - t));
    edge += (1.0 - edge) * distortion * noise;

    direction += diag1;
    direction -= 2.0 * noise * diag1
               * (smoothstep(0.0, 1.0, edge) * (1.0 - smoothstep(0.0, 1.0, edge)));
    float wrapGate = smoothstep(0.5, 1.0, uContour);
    direction *= mix(1.0, 1.0 - edge, wrapGate);
    direction -= 1.7 * edge * wrapGate;
    direction += 0.2 * pow(uContour, 4.0) * (1.0 - smoothstep(0.0, 1.0, edge));

    bump *= clamp(pow(uv.y, 0.1), 0.3, 1.0);
    direction *= (0.1 + (1.1 - edge) * bump);
    direction *= (0.4 + 0.6 * (1.0 - smoothstep(0.5, 1.0, edge)));
    direction += 0.18 * (smoothstep(0.1, 0.2, uv.y) * (1.0 - smoothstep(0.2, 0.4, uv.y)));
    direction += 0.03 * (smoothstep(0.1, 0.2, 1.0 - uv.y)
                         * (1.0 - smoothstep(0.2, 0.4, 1.0 - uv.y)));
    direction *= (0.5 + 0.5 * uv.y * uv.y);
    direction *= cycleWidth;
    direction -= t;

    float colorDispersion = clamp(1.0 - bump, 0.0, 1.0);
    float dispR = colorDispersion + 0.03 * bump * noise;
    dispR += 5.0 * (smoothstep(-0.1, 0.2, uv.y) * (1.0 - smoothstep(0.1, 0.5, uv.y)))
                 * (smoothstep(0.4, 0.6, bump) * (1.0 - smoothstep(0.4, 1.0, bump)));
    dispR -= diag1;
    float dispB = colorDispersion * 1.3;
    dispB += (smoothstep(0.0, 0.4, uv.y) * (1.0 - smoothstep(0.1, 0.8, uv.y)))
           * (smoothstep(0.4, 0.6, bump) * (1.0 - smoothstep(0.4, 0.8, bump)));
    dispB -= 0.2 * edge;
    dispR *= dispersion / 20.0;
    dispB *= dispersion / 20.0;

    float soft5 = 0.05 * softness;
    float blur = soft5 + 0.5 * smoothstep(1.0, 10.0, repetition) * smoothstep(0.0, 1.0, edge);
    blur += (1.0 - smoothstep(100.0, 500.0, heightPx)) * smoothstep(0.0, 1.0, edge);
    float rExtraBlur = soft5 * (0.05 + 0.1 * (dispersion / 20.0) * bump);
    float gExtraBlur = soft5 * 0.05 / max(0.001, abs(1.0 - diag1));

    float3 w = float3(cycleWidth * strip1Ratio, cycleWidth * strip2Ratio, wideRatio);
    w[1] -= 0.02 * smoothstep(0.0, 1.0, edge + bump);
    float bumpB = smoothstep(0.2, 0.8, bump);

    float stripeR = fract(direction + dispR);
    float r = ollin_metal_pattern(color1.r, color2.r, stripeR, w,
                                  blur + fwidth(stripeR) + rExtraBlur, bumpB, tint.r, tint.a);
    float stripeG = fract(direction);
    float g = ollin_metal_pattern(color1.g, color2.g, stripeG, w,
                                  blur + fwidth(stripeG) + gExtraBlur, bumpB, tint.g, tint.a);
    float stripeB = fract(direction - dispB);
    float b = ollin_metal_pattern(color1.b, color2.b, stripeB, w,
                                  blur + fwidth(stripeB), bumpB, tint.b, tint.a);

    float3 col = clamp(float3(r, g, b), 0.0, 1.0);
    return float4(srgbToLinear(col) * opacity, opacity);
}

// heatmap: thermal-camera shading of the alpha shape (params[0]: count,
// contour, innerGlow, outerGlow; params[1]: angle, noise, phase, aspect;
// trailing rows: the palette cold-to-hot). Heat = an interior field carved by
// three phase-staggered traveling occluder waves + an exterior halo swept at
// 3x speed, walked through the palette; the first stop's ramp doubles as the
// output alpha, so cold fades to transparent.
fragment float4 ollin_fx_heatmap(PresentOut in [[stage_in]],
                                 texture2d<float> src [[texture(0)]],
                                 texture2d<float> tight [[texture(1)]],
                                 texture2d<float> wide [[texture(2)]],
                                 sampler samp [[sampler(0)]],
                                 constant float4 *params [[buffer(0)]]) {
    int count = int(params[0].x);
    float contour = params[0].y, innerGlow = params[0].z, outerGlow = params[0].w;
    float angle = params[1].x, noiseAmt = params[1].y;
    float phase = params[1].z, aspect = params[1].w;
    constant float4 *colors = params + 2;

    float A = src.sample(samp, in.uv).a;
    float W = wide.sample(samp, in.uv).r;
    float B = tight.sample(samp, in.uv).r;

    float outerHalo = clamp(W, 0.0, 1.0) * (1.0 - A);
    float innerEdge = clamp((1.0 - W) * 2.0, 0.0, 1.0) * A;
    float contourEdge = clamp((1.0 - B) * 2.5, 0.0, 1.0) * A;

    float2 ruv = ollin_rot2((in.uv - 0.5) * float2(aspect, 1.0), -angle) / float2(aspect, 1.0) + 0.5;
    float t0 = 0.1 * phase - 0.3;

    float inner = 0.8 + 0.8 * innerEdge;
    for (int k = 0; k < 3; k++) {
        float tk = fract(t0 + float(k) / 3.0);
        float posY = mix(-0.8, 1.8, tk);
        float occ = 1.0 - smoothstep(0.15, 0.75, abs(ruv.y - posY));
        inner -= 0.4 * occ;
    }
    inner = clamp(inner * 2.0 * innerGlow + 2.0 * contour * contourEdge, 0.0, 1.0) * A;
    inner = pow(inner, 1.2);

    float t3 = fract(3.0 * t0);
    float yb = fract(ruv.y - t3);
    float band = 0.5 + smoothstep(0.3, 0.65, yb) * (1.0 - smoothstep(0.65, 1.0, yb));
    float outer = band * 0.9 * pow(outerHalo, 0.8) * 5.0 * outerGlow * outerGlow;

    float heat = clamp(inner + outer, 0.0, 1.0);
    heat += (0.005 + 0.35 * noiseAmt) * (hash12(in.position.xy) - 0.5);
    heat = clamp(heat, 0.0, 1.0);

    float mixer = heat * float(count);
    float4 g = ollin_pat_stop(colors[0]);
    float alphaShape = clamp(mixer, 0.0, 1.0);
    // colors[i] takes over on mixer in [i, i+1]: the cold stop holds while the
    // alpha ramps, and the hottest stop saturates exactly at heat = 1.
    for (int i = 1; i < count; i++) {
        float m = clamp(mixer - float(i), 0.0, 1.0);
        g = mix(g, ollin_pat_stop(colors[i]), m);
    }
    return ollin_pat_out(g * alphaShape);
}

// gemSmoke: two warped Gaussian plumes, one trapped inside the alpha shape and
// one leaking outside it, over a glassy body fill (params[0]: count,
// innerSwirl, outerSwirl, innerGlow; params[1]: outerGlow, offset, scale,
// angle; params[2]: phase, aspect; params[3]: body; trailing rows: palette).
// The swirl is the iterated cross-fed cosine warp with derivative damping:
// wherever earlier iterations have stretched the domain enough to alias,
// later swirling backs off, which keeps the smoke silky at high distortion.
fragment float4 ollin_fx_gem_smoke(PresentOut in [[stage_in]],
                                   texture2d<float> src [[texture(0)]],
                                   texture2d<float> field [[texture(1)]],
                                   sampler samp [[sampler(0)]],
                                   constant float4 *params [[buffer(0)]]) {
    int count = int(params[0].x);
    float innerSwirl = params[0].y, outerSwirl = params[0].z, innerGlow = params[0].w;
    float outerGlow = params[1].x, offset = params[1].y;
    float scale = params[1].z, angle = params[1].w;
    float t = params[2].x, aspect = params[2].y;
    float4 body = params[3];
    constant float4 *colors = params + 4;

    float A = src.sample(samp, in.uv).a;
    // Interior depth from the solved inflation ramp (0 at the edge, 1 deep).
    float roundness = 1.0 - clamp(field.sample(samp, in.uv).r, 0.0, 1.0);

    float2 sq = (in.uv - 0.5) * float2(aspect, 1.0) / min(aspect, 1.0);
    float2 base = ollin_rot2(sq, angle) * mix(4.0, 1.0, scale);

    float blobs[2];
    for (int side = 0; side < 2; side++) {
        float2 uv = base;
        float D = side == 0 ? innerSwirl : outerSwirl;
        uv.y += D * (1.0 - smoothstep(0.0, 1.0, length(0.4 * uv))) - 0.4 * D;
        if (side == 0) { uv.y += 0.7 * offset * roundness; }
        float s = 1.2 * D * (side == 0 ? roundness : 1.0);
        for (int i = 1; i <= 4; i++) {
            uv.x += (s / float(i)) * cos(t + 2.9 * float(i) * uv.y);
            uv.y += (s / float(i)) * cos(t + 1.5 * float(i) * uv.x);
            s *= 0.75;
        }
        blobs[side] = exp(-1.5 * dot(uv, uv));
    }
    float inner = blobs[0] * (0.01 + 0.99 * innerGlow) * A;
    float outer = blobs[1] * outerGlow * outerGlow * (1.0 - A);

    float mixer = (inner + outer) * float(count);
    float4 g = ollin_pat_stop(colors[0]);
    float alphaShape = smoothstep(0.0, 1.0, clamp(mixer, 0.0, 1.0));
    for (int i = 1; i < count; i++) {
        float m = smoothstep(0.0, 1.0, clamp(mixer - float(i), 0.0, 1.0));
        g = mix(g, ollin_pat_stop(colors[i]), m);
    }
    float4 smoke = g * alphaShape;
    float4 bodyFill = ollin_pat_stop(body) * A;
    return ollin_pat_out(ollin_pat_over(smoke, bodyFill));
}

// MARK: - melt
//
// Luminance melt: one displacement field does double duty. A two-level domain
// warp (the classic marble construction) yields a displacement vector; the
// field is fbm read through that warp, and the *same* vector shifts where the
// layer is sampled, so the picture smears along the field's own currents
// while its brightness mixes back into the field before the palette ramp.
// The sway offsets are low-amplitude sines at non-commensurate rates, so the
// field churns in place instead of sliding as a sheet. (params[0]: scale,
// liquify, blend, aspect; params[1]: warp, phase; params[2..5]: the four ramp
// stops, dark to light.)
fragment float4 ollin_fx_melt(PresentOut in [[stage_in]],
                              texture2d<float> src [[texture(0)]],
                              sampler samp [[sampler(0)]],
                              constant float4 *params [[buffer(0)]]) {
    float scale = params[0].x, liquify = params[0].y;
    float blend = params[0].z, aspect = params[0].w;
    float warp = params[1].x, phase = params[1].y;

    float2 p = float2((in.uv.x - 0.5) * aspect, in.uv.y - 0.5) * (scale * 3.0);
    float d1 = 1.8 * sin(phase * 0.12) + 1.2 * cos(phase * 0.067);
    float d2 = 1.8 * cos(phase * 0.10) + 1.2 * sin(phase * 0.084);
    float2 m1 = float2(d1, d2);
    float2 m2 = float2(d2, -d1);
    float2 q = float2(ollin_fbm(p + 0.5 * m1),
                      ollin_fbm(p + float2(5.2, 1.3) + 0.5 * m2));
    float2 disp = float2(ollin_fbm(p + warp * q + float2(1.7, 9.2) + m1),
                         ollin_fbm(p + warp * q + float2(8.3, 2.8) + m2));
    float f = clamp((ollin_fbm(p + warp * disp) - 0.5) * 1.5 + 0.5, 0.0, 1.0);
    f = smoothstep(0.08, 0.92, f);

    // The field's displacement liquifies the image; the liquified image's
    // brightness steers the field.
    float2 tuv = clamp(in.uv + (disp - 0.5) * liquify * 0.25, 0.0, 1.0);
    float4 tap = src.sample(samp, tuv);
    float3 straight = tap.a > 1e-4 ? tap.rgb / tap.a : tap.rgb;
    float lum = ollin_luma(linearToSrgb(max(straight, 0.0)));
    f = mix(f, lum, blend);

    float4 c = ollin_pat_ramp(params + 2, 4, f);
    c.rgb += smoothstep(0.72, 1.0, f) * 0.12 * c.a;   // soft highlight bloom
    float alpha = mix(1.0, tap.a, blend);
    return ollin_pat_out(c) * alpha;
}

// MARK: - Interior-inflation field (the alpha-shape filters' curvature proxy)
//
// Solves the pillow-inflation problem over the shape's interior: u satisfying
// a constant-source Poisson equation with u = 0 at the silhouette. Unlike a
// blur of the alpha (leaks across concavities) or a distance transform
// (creases at the medial axis, which fold the chrome bands), the solution is
// smooth everywhere inside and hugs the boundary exactly. Run as coarse-to-
// fine Jacobi relaxation: coarse levels converge the pillow's bulk, finer
// levels refine the silhouette.

// One Jacobi step: u' = (neighbors + C)/4 inside the mask, 0 outside. The
// mask is the full-res alpha, bilinear-sampled and thresholded, so every
// solve resolution reads the same shape. params[0] = (texelX, texelY, C,
// seedZero); seedZero treats the previous field as all-zero (the very first
// pass, where no coarser solution exists yet).
fragment float4 ollin_fx_poisson_jacobi(PresentOut in [[stage_in]],
                                        texture2d<float> mask [[texture(0)]],
                                        texture2d<float> uPrev [[texture(1)]],
                                        sampler samp [[sampler(0)]],
                                        constant float4 *params [[buffer(0)]]) {
    float2 texel = params[0].xy;
    float C = params[0].z;
    float seedZero = params[0].w;
    if (mask.sample(samp, in.uv).r < 0.5) { return float4(0.0, 0.0, 0.0, 1.0); }
    // Named level past that test: outside the mask a pixel is already gone, so the
    // four neighbor reads run on a broken quad and have no derivative to offer.
    float sum = uPrev.sample(samp, in.uv - float2(texel.x, 0.0), level(0.0)).r
              + uPrev.sample(samp, in.uv + float2(texel.x, 0.0), level(0.0)).r
              + uPrev.sample(samp, in.uv - float2(0.0, texel.y), level(0.0)).r
              + uPrev.sample(samp, in.uv + float2(0.0, texel.y), level(0.0)).r;
    float u = (1.0 - seedZero) * sum * 0.25 + C * 0.25;
    return float4(u, 0.0, 0.0, 1.0);
}

// 4x4 max-reduce: each output texel holds the max of its source block; chained
// down to 1x1 it yields the field's peak, the normalizer.
fragment float4 ollin_fx_max_reduce(PresentOut in [[stage_in]],
                                    texture2d<float> src [[texture(0)]],
                                    sampler samp [[sampler(0)]],
                                    constant float4 *params [[buffer(0)]]) {
    float2 texel = params[0].xy;
    float m = 0.0;
    for (int y = 0; y < 4; y++) {
        for (int x = 0; x < 4; x++) {
            m = max(m, src.sample(samp, in.uv + (float2(x, y) - 1.5) * texel).r);
        }
    }
    return float4(m, 0.0, 0.0, 1.0);
}

// Normalize the solved field into the silhouette ramp the consumers read:
// R = 1 - u/u_max inside (1 at the silhouette, falling to 0 at the deepest
// interior), 1 outside the shape.
fragment float4 ollin_fx_poisson_normalize(PresentOut in [[stage_in]],
                                           texture2d<float> u [[texture(0)]],
                                           texture2d<float> umax [[texture(1)]],
                                           texture2d<float> mask [[texture(2)]],
                                           sampler samp [[sampler(0)]],
                                           constant float4 *params [[buffer(0)]]) {
    float peak = max(umax.sample(samp, float2(0.5, 0.5)).r, 1e-5);
    float inside = step(0.5, mask.sample(samp, in.uv).r);
    float R = 1.0 - clamp(u.sample(samp, in.uv).r / peak, 0.0, 1.0);
    return float4(mix(1.0, R, inside), 0.0, 0.0, 1.0);
}

// MARK: - Pattern fields
//
// Closed-form animated fields, each a few lines of math with a strong
// signature look: quasicrystal wave sums, moire ring interference, a gyroid
// slice, the Vogel phyllotaxis spiral, and per-cell pulses on a hex lattice.
// Same conventions as the design patterns above: scalars in leading rows
// (aspect included), palette as trailing rows, sRGB working blends, explicit
// phase for animation.

// quasicrystal: sum `symmetry` plane waves at evenly spaced angles. Each wave
// alone is stripes; the sum is quasiperiodic, ordered but never repeating,
// with crisp N-fold symmetry around its bright centers. The normalized sum
// walks the palette (params[0]: colorCount, aspect, symmetry, scale;
// params[1]: contrast, phase; params[2]: background; then colors).
fragment float4 ollin_gen_quasicrystal(PresentOut in [[stage_in]],
                                       constant float4 *params [[buffer(0)]]) {
    int count = int(params[0].x);
    float aspect = params[0].y;
    int symmetry = int(params[0].z);
    float scale = params[0].w;
    float contrast = params[1].x, phase = params[1].y;
    constant float4 *colors = params + 3;

    float2 p = ollin_pat_square(in.uv, aspect) * 42.0 * scale;
    float sum = 0.0;
    for (int i = 0; i < symmetry; i++) {
        float a = float(i) * 3.14159265 / float(symmetry);
        sum += cos(p.x * cos(a) + p.y * sin(a) + phase);
    }
    float v = 0.5 + 0.5 * (sum / float(symmetry));
    v = clamp((v - 0.5) * (1.0 + 4.0 * contrast) + 0.5, 0.0, 1.0);
    float4 c = ollin_pat_ramp(colors, count, v);
    return ollin_pat_out(ollin_pat_over(c, ollin_pat_stop(params[2])));
}

// moire: a few concentric ring gratings on slowly orbiting centers. Each
// grating alone is even rings; where two overlap, their beat sweeps out the
// large slow fringes the eye actually sees (params[0]: aspect, sources,
// frequency, scale; params[1]: phase; params[2]: foreground, params[3]:
// background).
fragment float4 ollin_gen_moire(PresentOut in [[stage_in]],
                                constant float4 *params [[buffer(0)]]) {
    float aspect = params[0].x;
    int sources = int(params[0].y);
    float freq = params[0].z, scale = params[0].w;
    float phase = params[1].x;

    float2 p = ollin_pat_square(in.uv, aspect) / max(scale, 1e-3);
    float sum = 0.0;
    for (int i = 0; i < sources; i++) {
        float fi = float(i);
        float2 c = 0.17 * float2(sin(phase * (0.20 + 0.05 * fi) + fi * 2.4),
                                 cos(phase * (0.16 + 0.06 * fi) + fi * 1.7));
        sum += cos(length(p - c) * freq * 6.2831853);
    }
    float v = sum / float(sources);
    float aa = fwidth(v) + 0.02;
    float ink = smoothstep(aa, -aa, v);
    float4 c = mix(ollin_pat_stop(params[3]), ollin_pat_stop(params[2]), ink);
    return ollin_pat_out(c);
}

// gyroid: a planar slice of the gyroid, the triply-periodic minimal surface,
// drawn as its zero-set band. Sweeping the slice depth with `phase` makes the
// bands crawl and reconnect like living tissue; a dimmed echo band one layer
// deeper gives the weave depth (params[0]: aspect, scale, thickness, phase;
// params[1]: foreground, params[2]: background).
fragment float4 ollin_gen_gyroid(PresentOut in [[stage_in]],
                                 constant float4 *params [[buffer(0)]]) {
    float aspect = params[0].x, scale = params[0].y;
    float thickness = params[0].z, phase = params[0].w;

    float2 q = ollin_pat_square(in.uv, aspect) * 6.2831853 * scale;
    float z = phase;
    float g = sin(q.x) * cos(q.y) + sin(q.y) * cos(z) + sin(z) * cos(q.x);
    float aa = fwidth(g) + 1e-3;
    float band = 1.0 - smoothstep(thickness - aa, thickness + aa, abs(g));
    float echo = 1.0 - smoothstep(2.0 * thickness - aa, 2.0 * thickness + aa,
                                  abs(g) - 2.0 * thickness);
    float4 fg = ollin_pat_stop(params[1]);
    float4 bg = ollin_pat_stop(params[2]);
    float4 c = mix(bg, mix(fg, bg, 0.72), echo * 0.85);
    c = mix(c, fg, band);
    return ollin_pat_out(c);
}

// phyllotaxis: the Vogel spiral as a continuous field. Every pixel derives its
// approximate spiral index from its radius (r = c * sqrt(n)), scans the nearby
// indices for the closest floret, and shades that floret's dot, colored by its
// age along the palette. The scan window spans the Fibonacci neighbor offsets
// (up to 34) that dominate a spiral of this size (params[0]: colorCount,
// aspect, count, dotSize; params[1]: phase; params[2]: background; colors).
fragment float4 ollin_gen_phyllotaxis(PresentOut in [[stage_in]],
                                      constant float4 *params [[buffer(0)]]) {
    int colorCount = int(params[0].x);
    float aspect = params[0].y;
    float countN = params[0].z, dotSize = params[0].w;
    float phase = params[1].x;
    constant float4 *colors = params + 3;

    float2 p = ollin_pat_square(in.uv, aspect);
    const float GA = 2.39996322973;               // the golden angle
    float c = 0.66 / sqrt(countN);                // outermost floret near the frame
    float r = length(p);
    float n0 = (r / c) * (r / c);

    float best = 1e9;
    float bestN = 0.0;
    for (int j = -34; j <= 34; j++) {
        float m = floor(n0) + float(j);
        if (m < 0.0 || m >= countN) { continue; }
        float a = m * GA + phase;
        float2 dpos = c * sqrt(m) * float2(cos(a), sin(a));
        float d = length(p - dpos);
        if (d < best) { best = d; bestN = m; }
    }

    float radius = c * 0.95 * dotSize;
    float aa = fwidth(p.x) * 1.2 + 1e-5;
    float cov = 1.0 - smoothstep(radius - aa, radius + aa, best);
    float4 dotColor = ollin_pat_ramp(colors, colorCount, bestN / max(countN - 1.0, 1.0));
    return ollin_pat_out(ollin_pat_over(dotColor * cov, ollin_pat_stop(params[2])));
}

// hexPulse: per-cell pulses over a hexagonal lattice. The two-lattice modulo
// trick picks each pixel's nearest hex center; every cell then breathes on its
// own hashed phase and rate, its brightness (and a little of its size) following
// the pulse, its color a hashed palette pick (params[0]: colorCount, aspect,
// scale, gap; params[1]: phase; params[2]: background; then colors).
fragment float4 ollin_gen_hexpulse(PresentOut in [[stage_in]],
                                   constant float4 *params [[buffer(0)]]) {
    int colorCount = int(params[0].x);
    float aspect = params[0].y;
    float scale = params[0].z, gap = params[0].w;
    float phase = params[1].x;
    constant float4 *colors = params + 3;

    float2 p = ollin_pat_square(in.uv, aspect) * scale;
    const float2 s = float2(1.0, 1.7320508);
    float2 m1 = p - s * floor(p / s) - s * 0.5;
    float2 shifted = p - s * 0.5;
    float2 m2 = shifted - s * floor(shifted / s) - s * 0.5;
    float2 h = dot(m1, m1) < dot(m2, m2) ? m1 : m2;
    float2 id = p - h;                            // unique per cell

    // Hex distance: the nearest of the six neighbor bisectors (side neighbors
    // at (±1, 0), diagonal ones at (±0.5, ±√3/2)), so the cell edge sits at 0.5.
    float2 ha = abs(h);
    float hd = max(dot(ha, float2(0.5, 0.8660254)), ha.x);

    float2 rnd = hash22(floor(id * 4.0 + 100.0) / 4.0 + 31.7);
    float rate = 0.7 + 0.7 * rnd.y;
    float pulse = 0.5 + 0.5 * sin(phase * rate + rnd.x * 6.2831853);
    pulse = pulse * pulse;

    float limit = 0.5 * (1.0 - gap) * (0.86 + 0.14 * pulse);
    float aa = fwidth(hd) + 1e-4;
    float cov = 1.0 - smoothstep(limit - aa, limit + aa, hd);

    int pick = min(int(rnd.x * float(colorCount)), colorCount - 1);
    float4 cell = ollin_pat_stop(colors[pick]) * (0.3 + 0.7 * pulse);
    return ollin_pat_out(ollin_pat_over(cell * cov, ollin_pat_stop(params[2])));
}

// chladni: the standing-wave field of a square plate (the library's `chladni`,
// two mirrored plate modes superposed), read two ways. Sand: ink accumulates
// around the nodal zero set with a Gaussian falloff in field units, `grain`
// melting the smooth density into a per-cell speckle re-thrown as `phase`
// advances (the grains shivering on the ringing plate). Wave: the signed field
// swings the antinodes between the colors by cos(phase) while the nodes hold
// still. (params[0]: aspect, m, n, scale; params[1]: style, weight, grain,
// phase; params[2]: foreground, params[3]: background.)
fragment float4 ollin_gen_chladni(PresentOut in [[stage_in]],
                                  constant float4 *params [[buffer(0)]]) {
    float aspect = params[0].x, m = params[0].y, n = params[0].z, scale = params[0].w;
    float style = params[1].x, weight = params[1].y;
    float grain = params[1].z, phase = params[1].w;

    float2 p = (ollin_pat_square(in.uv, aspect) + 0.5) * scale;
    float s = chladni(p, m, n);

    if (style < 0.5) {   // sand
        float density = exp(-(s * s) / (weight * weight));
        float2 cell = floor(p * 900.0);
        float speck = step(hash12(cell + floor(phase * 8.0) * 17.31), density);
        float ink = mix(density, speck, grain);
        float4 sand = ollin_pat_stop(params[2]) * ink;
        return ollin_pat_out(ollin_pat_over(sand, ollin_pat_stop(params[3])));
    }
    // wave
    float t = 0.5 + 0.5 * s * cos(phase);
    float4 c = mix(ollin_pat_stop(params[3]), ollin_pat_stop(params[2]), t);
    return ollin_pat_out(c);
}

// MARK: - Escape-time fractals
//
// The Mandelbrot iteration z = z^2 + c, escape-time colored: pixels whose orbit
// flies off are shaded by *when* it escaped (the smooth, stepless iteration
// count), banded through the palette by a cosine fold so `phase` cycles the
// colors seamlessly; pixels that never escape are the set, painted the interior
// color. Mode 0 is the Mandelbrot set (c = the pixel, z starts at 0); mode 1 a
// Julia set (z starts at the pixel, c fixed). Float precision holds the zoom to
// a few thousand times before the plane quantizes. The plane is framed as the
// domain coloring frames it: `center` in the middle, 3 / zoom units across the
// shorter side, and the imaginary axis up, so the uv's y (down the canvas) is
// negated once on the way in. (params[0]: colorCount, aspect, mode, iterations;
// params[1]: center.xy, zoom, cycles; params[2]: c.xy, phase; params[3]:
// interior; then colors).
fragment float4 ollin_gen_escape(PresentOut in [[stage_in]],
                                 constant float4 *params [[buffer(0)]]) {
    int count = int(params[0].x);
    float aspect = params[0].y;
    int mode = int(params[0].z);
    int maxIter = int(params[0].w);
    float2 center = params[1].xy;
    float zoom = max(params[1].z, 1e-3);
    float cycles = params[1].w;
    float2 cFixed = params[2].xy;
    float phase = params[2].z;
    constant float4 *colors = params + 4;

    float2 q = ollin_pat_square(in.uv, aspect) * (3.0 / zoom);
    float2 p = float2(q.x, -q.y) + center;
    float2 z = (mode == 0) ? float2(0.0) : p;
    float2 c = (mode == 0) ? p : cFixed;

    float sn = -1.0;
    for (int i = 0; i < 400; i++) {
        if (i >= maxIter) { break; }
        z = float2(z.x * z.x - z.y * z.y, 2.0 * z.x * z.y) + c;
        float m = dot(z, z);
        if (m > 256.0) {
            sn = float(i) + 1.0 - log2(0.5 * log2(m));   // smooth iteration count
            break;
        }
    }
    if (sn < 0.0) { return ollin_pat_out(ollin_pat_stop(params[3])); }

    float t = sqrt(clamp(sn / float(maxIter), 0.0, 1.0));   // spread the rim detail
    float tt = 0.5 + 0.5 * cos(6.2831853 * (t * cycles + phase));
    return ollin_pat_out(ollin_pat_ramp(colors, count, tt));
}

// Orbit trap: the same z = z^2 + c iteration, but each pixel keeps the minimum
// distance its orbit ever reached to a trap shape held in the plane (a point, a
// cross of two axis lines, a circle outline, or a square outline), and that
// closest pass is the color: exp falloff over `glow` plane units through the
// palette, so grazing orbits glow through the last stop and distant ones sit in
// the first. The trap is turned by `angle` about its own center (the sample is
// counter-rotated, which is the same thing). Escaped and trapped pixels are
// colored alike; the escape test only ends the orbit. (params[0]: colorCount,
// aspect, mode, iterations; params[1]: center.xy, zoom, glow; params[2]: c.xy,
// trap, angle; params[3]: trap center.xy, radius; then colors.)
fragment float4 ollin_gen_orbittrap(PresentOut in [[stage_in]],
                                    constant float4 *params [[buffer(0)]]) {
    int count = int(params[0].x);
    float aspect = params[0].y;
    int mode = int(params[0].z);
    int maxIter = int(params[0].w);
    float2 center = params[1].xy;
    float zoom = max(params[1].z, 1e-3);
    float glow = max(params[1].w, 1e-4);
    float2 cFixed = params[2].xy;
    int trap = int(params[2].z);
    float angle = params[2].w;
    float2 tc = params[3].xy;
    float radius = params[3].z;
    constant float4 *colors = params + 4;

    // The same framing as the escape-time fractal, imaginary axis up.
    float2 q = ollin_pat_square(in.uv, aspect) * (3.0 / zoom);
    float2 p = float2(q.x, -q.y) + center;
    float2 z = (mode == 0) ? float2(0.0) : p;
    float2 c = (mode == 0) ? p : cFixed;
    float ca = cos(angle), sa = sin(angle);

    float dist = 1e20;
    for (int i = 0; i < 400; i++) {
        if (i >= maxIter) { break; }
        z = float2(z.x * z.x - z.y * z.y, 2.0 * z.x * z.y) + c;
        float2 q = z - tc;
        q = float2(ca * q.x + sa * q.y, ca * q.y - sa * q.x);
        float d;
        if (trap == 0)      { d = length(q); }
        else if (trap == 1) { d = min(abs(q.x), abs(q.y)); }
        else if (trap == 2) { d = abs(length(q) - radius); }
        else                { d = abs(max(abs(q.x), abs(q.y)) - radius); }
        dist = min(dist, d);
        if (dot(z, z) > 256.0) { break; }
    }
    return ollin_pat_out(ollin_pat_ramp(colors, count, exp(-dist / glow)));
}

// MARK: - domainColoring
//
// Domain coloring: a complex function drawn over the plane it acts on. A
// complex function would need four dimensions to graph, so instead every pixel
// stands for one number z, the function is evaluated there, and the *direction*
// its answer points picks a color off a wheel that wraps. What that buys is the
// argument principle made visible: around a zero the whole wheel appears once
// counter-clockwise, around a pole once clockwise, so the picture counts its own
// zeros and poles.
//
// The plane runs the way mathematics writes it, imaginary axis up, so the uv's
// y (which runs down the canvas) is negated once on the way in. Everything
// downstream, the placed zeros and poles included, then reads as written.
//
// Shading adds what the color alone cannot say. `modulus` ramps dark to light
// between one doubling of |f| and the next, a contour map of size. `conformal`
// rules the direction the same way, twelve sectors to the turn; away from the
// zeros and poles the two rulings meet at right angles, in the little squares
// that are what "conformal" means. The rulings read |f| and arg(f) directly
// rather than the palette position, so `phase` only ever recolors.
// (params[0]: colorCount, aspect, mode, shading; params[1]: center.xy, zoom,
// phase; params[2]: strength, exponent, zeroCount, poleCount; params[3..4]: up
// to four zeros, two per row; params[5..6]: up to four poles; then colors.)

static inline float2 ollin_cmul(float2 a, float2 b) {
    return float2(a.x * b.x - a.y * b.y, a.x * b.y + a.y * b.x);
}

static inline float2 ollin_cdiv(float2 a, float2 b) {
    float d = max(dot(b, b), 1e-24);
    return float2(a.x * b.x + a.y * b.y, a.y * b.x - a.x * b.y) / d;
}

// z^n by polar form. A fractional n is multi-valued, and this takes the
// principal branch, so the seam along the negative real axis is real and shown.
static inline float2 ollin_cpow(float2 z, float n) {
    float r = length(z);
    if (r < 1e-24) { return float2(0.0); }
    float a = ollin_angle(z);
    return pow(r, n) * float2(cos(n * a), sin(n * a));
}

// The three transcendentals clamp their input before the exponential, so a
// far-out pixel saturates instead of returning an infinity that atan2 cannot
// take a direction from.
static inline float2 ollin_cexp(float2 z) {
    return exp(clamp(z.x, -60.0, 60.0)) * float2(cos(z.y), sin(z.y));
}

static inline float2 ollin_csin(float2 z) {
    float y = clamp(z.y, -60.0, 60.0);
    return float2(sin(z.x) * cosh(y), cos(z.x) * sinh(y));
}

static inline float2 ollin_ccos(float2 z) {
    float y = clamp(z.y, -60.0, 60.0);
    return float2(cos(z.x) * cosh(y), -sin(z.x) * sinh(y));
}

fragment float4 ollin_gen_domain(PresentOut in [[stage_in]],
                                 constant float4 *params [[buffer(0)]]) {
    int count = int(params[0].x);
    float aspect = params[0].y;
    int mode = int(params[0].z);
    int shading = int(params[0].w);
    float2 center = params[1].xy;
    float zoom = max(params[1].z, 1e-3);
    float phase = params[1].w;
    float strength = params[2].x;
    float exponent = params[2].y;
    int zeroCount = int(params[2].z);
    int poleCount = int(params[2].w);
    float2 zeros[4] = { params[3].xy, params[3].zw, params[4].xy, params[4].zw };
    float2 poles[4] = { params[5].xy, params[5].zw, params[6].xy, params[6].zw };
    constant float4 *colors = params + 7;

    float2 q = ollin_pat_square(in.uv, aspect) * (3.0 / zoom);
    float2 p = float2(q.x, -q.y) + center;

    float2 f;
    if (mode == 0) {
        float2 num = float2(1.0, 0.0);
        for (int i = 0; i < 4; i++) {
            if (i >= zeroCount) { break; }
            num = ollin_cmul(num, p - zeros[i]);
        }
        float2 den = float2(1.0, 0.0);
        for (int i = 0; i < 4; i++) {
            if (i >= poleCount) { break; }
            den = ollin_cmul(den, p - poles[i]);
        }
        f = ollin_cdiv(num, den);
    } else if (mode == 1) {
        f = ollin_cpow(p, exponent);
    } else if (mode == 2) {
        f = ollin_cexp(p);
    } else if (mode == 3) {
        f = ollin_csin(p);
    } else if (mode == 4) {
        f = ollin_cdiv(ollin_csin(p), ollin_ccos(p));
    } else {
        f = float2(log(max(length(p), 1e-24)), ollin_angle(p));
    }

    float arg = ollin_angle(f);
    float turn = arg * 0.15915494;                     // arg / 2 pi, in turns
    float4 color = ollin_pat_wheel(colors, count, turn + phase);

    if (shading > 0) {
        float ruling = 0.55 + 0.45 * fract(log2(max(length(f), 1e-24)));
        if (shading > 1) { ruling *= 0.6 + 0.4 * fract(turn * 12.0); }
        color.rgb *= mix(1.0, ruling, strength);
    }
    return ollin_pat_out(color);
}

// MARK: - newton (Newton's basins)
//
// Newton's method, z -= a p(z) / p'(z), run from every pixel over the polynomial
// with the given roots, each pixel colored by the root it lands on and shaded by
// how many steps that took. With p written as the product of (z - r_i), p'/p is
// the sum of 1/(z - r_i), so the step is the reciprocal of that sum and no
// coefficient is ever formed; up to eight roots. A pixel has landed once it sits
// within eps of a root (eps a thousandth of the framed span, so a zoom keeps
// its contours), and the step count is made continuous the way the escape
// count is: near a simple root the error squares each step, so the fraction of
// a step still owed is log2 of the ratio of the logs, clamped to one step for
// the linear cases (a repeated root, a relaxation off 1). A sum near zero is a
// critical point, where the step blows up: that pixel is left trapped, as is
// one that never lands within the cap. Root i takes the palette wheel at
// i / rootCount (+ phase), and the shading is 1 / (1 + 0.12 nu) with a
// contour per whole step, mixed in by `shading`. (params[0]: colorCount,
// aspect, rootCount, iterations; params[1]: center.xy, zoom, phase; params[2]:
// shading, relaxation; params[3]: trapped; params[4..7]: roots, two per row;
// then colors.)
fragment float4 ollin_gen_newton(PresentOut in [[stage_in]],
                                 constant float4 *params [[buffer(0)]]) {
    int count = int(params[0].x);
    float aspect = params[0].y;
    int rootCount = min(int(params[0].z), 8);
    int maxIter = int(params[0].w);
    float2 center = params[1].xy;
    float zoom = max(params[1].z, 1e-3);
    float phase = params[1].w;
    float shading = params[2].x;
    float relaxation = params[2].y;
    float2 roots[8] = { params[4].xy, params[4].zw, params[5].xy, params[5].zw,
                        params[6].xy, params[6].zw, params[7].xy, params[7].zw };
    constant float4 *colors = params + 8;

    float span = 3.0 / zoom;
    float2 q = ollin_pat_square(in.uv, aspect) * span;
    float2 z = float2(q.x, -q.y) + center;
    float eps = max(1e-3 * span, 1e-6);
    float eps2 = eps * eps;

    int landed = -1;
    float nu = 0.0;
    for (int n = 0; n < 200; n++) {
        if (n >= maxIter) { break; }
        // Landed? The nearest root within eps claims the pixel.
        int nearest = -1;
        float best = eps2;
        for (int i = 0; i < 8; i++) {
            if (i >= rootCount) { break; }
            float2 d = z - roots[i];
            float dd = dot(d, d);
            if (dd < best) { best = dd; nearest = i; }
        }
        if (nearest >= 0) {
            landed = nearest;
            float ratio = log(max(sqrt(best), 1e-30)) / log(eps);
            nu = max(float(n) - clamp(log2(max(ratio, 1.0)), 0.0, 1.0), 0.0);
            break;
        }
        // The step: the reciprocal of the sum of 1 / (z - r_i), scaled.
        float2 s = float2(0.0);
        for (int i = 0; i < 8; i++) {
            if (i >= rootCount) { break; }
            s += ollin_cdiv(float2(1.0, 0.0), z - roots[i]);
        }
        if (dot(s, s) < 1e-20) { break; }   // a critical point: no step to take
        z -= relaxation * ollin_cdiv(float2(1.0, 0.0), s);
    }
    if (landed < 0) { return ollin_pat_out(ollin_pat_stop(params[3])); }

    float4 color = ollin_pat_wheel(colors, count, float(landed) / float(rootCount) + phase);
    float tone = 1.0 / (1.0 + 0.12 * nu);
    float contour = 0.8 + 0.2 * (1.0 - fract(nu));
    color.rgb *= mix(1.0, tone * contour, shading);
    return ollin_pat_out(color);
}

// MARK: - diffuse (diffusion curves)
//
// Hold every drawn pixel as a color source and let the color out into the empty
// space between them until it settles. That is a Laplace solve: away from the
// sources every texel ends up the average of its four neighbors, which is the
// rule a soap film obeys, so nothing overshoots and no color appears that was
// not put there.
//
// Run coarse to fine. One Jacobi pass moves information one texel, so a solve
// at layer size alone would need thousands of passes to carry a color across
// the picture; starting a few texels across and doubling, a few dozen passes
// do it. The constraints go down that ladder as a *premultiplied* pyramid
// (color x weight, weight) rather than being resampled from the layer at each
// level, which is what keeps a hairline mark alive at the coarse sizes: summing
// that form keeps the color exactly, and a block with any held texel in it is
// held at every size above.

// The layer's marks as color sources, kept in the premultiplied form the
// pyramid averages: the layer's own color and alpha where it is opaque enough,
// nothing where it is not. Alpha travels as the source's *weight*, so a
// half-covered texel pulls half as hard, which is what a partly covered coarse
// texel is. params[0].x is the alpha a pixel needs to count as a source at all.
fragment float4 ollin_fx_diffuse_sources(PresentOut in [[stage_in]],
                                         texture2d<float> src [[texture(0)]],
                                         sampler samp [[sampler(0)]],
                                         constant float4 *params [[buffer(0)]]) {
    float threshold = params[0].x;
    float4 c = src.sample(samp, in.uv);
    if (c.a < threshold) { return float4(0.0); }
    return c;
}

// One step down the constraint pyramid: the 2x2 block of the finer level
// *summed* in the premultiplied form, the weight clamped at one and the color
// kept as the weighted mean. A sum rather than a mean is the operators' scale:
// each level's step averages a texel with its neighbors one texel away, and a
// texel here is two of the finer level's, so a mark that holds a texel there
// holds this one four times as hard. The scale compounds, so a hairline is a
// wall at every size, one texel wide, and its two sides never share a texel
// that is free to average them. (A weight that fell off with the size instead
// left the coarsest levels nearly free to drift, and the correction they sent
// up grew with each cycle.) params[0].xy is the *finer* level's texel size, so
// the four taps land on its texel centers.
fragment float4 ollin_fx_diffuse_reduce(PresentOut in [[stage_in]],
                                        texture2d<float> src [[texture(0)]],
                                        sampler samp [[sampler(0)]],
                                        constant float4 *params [[buffer(0)]]) {
    float2 texel = params[0].xy;
    float4 sum = src.sample(samp, in.uv + float2(-0.5, -0.5) * texel, level(0.0))
               + src.sample(samp, in.uv + float2( 0.5, -0.5) * texel, level(0.0))
               + src.sample(samp, in.uv + float2(-0.5,  0.5) * texel, level(0.0))
               + src.sample(samp, in.uv + float2( 0.5,  0.5) * texel, level(0.0));
    return sum.a > 1.0 ? sum / sum.a : sum;
}

// One Jacobi step: every texel becomes the average of its four neighbors, pulled
// toward its own source color by that source's weight. At the layer's own size
// the weight is the mark's alpha, so a half-covered texel pulls half as hard;
// at the coarse sizes it is the pyramid's compounded one, and a texel holding
// both sides of a curve holds their mean. That mean is a color the true field
// never has, and the cascade alone leaves it as a smooth error along the curve
// that a few fine passes cannot undo; the V-cycles below are what take it out.
//
// The previous field is read by uv, so seeding a finer level from the coarser
// solution is a free bilinear upsample. params[0].xy is this level's texel size.
fragment float4 ollin_fx_diffuse_jacobi(PresentOut in [[stage_in]],
                                        texture2d<float> sources [[texture(0)]],
                                        texture2d<float> prev [[texture(1)]],
                                        sampler samp [[sampler(0)]],
                                        constant float4 *params [[buffer(0)]]) {
    float2 texel = params[0].xy;
    float4 s = sources.sample(samp, in.uv, level(0.0));
    // Named level throughout: a fragment may sample past a branch its neighbors
    // in the quad did not take, and a derived level would be undefined there.
    float3 sum = prev.sample(samp, in.uv - float2(texel.x, 0.0), level(0.0)).rgb
               + prev.sample(samp, in.uv + float2(texel.x, 0.0), level(0.0)).rgb
               + prev.sample(samp, in.uv - float2(0.0, texel.y), level(0.0)).rgb
               + prev.sample(samp, in.uv + float2(0.0, texel.y), level(0.0)).rgb;
    float3 relaxed = sum * 0.25;
    float weight = min(s.a, 1.0);
    float3 source = weight > 1e-4 ? s.rgb / s.a : relaxed;
    return float4(mix(relaxed, source, weight), 1.0);
}

// The four moves of a multigrid V-cycle over the same pyramid, which is what
// takes the solve the rest of the way. The cascade above hands down a first
// guess, and a guess is all it can be: at the coarse sizes both sides of a thin
// curve land in one texel, which then holds their mean, and the fine passes
// that follow reach only a few texels from the curve, so a region held by one
// side of a curve alone came out the mean of both, however many passes it got.
// A V-cycle solves for the correction instead. The residual of the fine level
// (what one relaxation step would still move each texel by) is restricted to
// the level below, the correction is solved there with every held texel a wall
// of zero correction, so the two sides of a curve stay apart at every size, and
// the correction is prolonged back up and added wherever a texel is free. The
// long waves of the error, the far side of a curve at the wrong color, are
// what the coarse levels are good at, and a few cycles settle them.

// The defect of a relaxation step at `u`: `(1 - w) avg(u) + held - u`, where
// `held` is `w` times the source color (params[0].z = 0, `term` the level's
// premultiplied sources) or a residual carried down from a finer level
// (params[0].z = 1, `term` that residual). Zero at a converged texel.
fragment float4 ollin_fx_diffuse_defect(PresentOut in [[stage_in]],
                                        texture2d<float> walls [[texture(0)]],
                                        texture2d<float> term [[texture(1)]],
                                        texture2d<float> u [[texture(2)]],
                                        sampler samp [[sampler(0)]],
                                        constant float4 *params [[buffer(0)]]) {
    float2 texel = params[0].xy;
    bool residual = params[0].z > 0.5;
    float4 s = walls.sample(samp, in.uv, level(0.0));
    float w = min(s.a, 1.0);
    float3 avg = 0.25 * (u.sample(samp, in.uv - float2(texel.x, 0.0), level(0.0)).rgb
                       + u.sample(samp, in.uv + float2(texel.x, 0.0), level(0.0)).rgb
                       + u.sample(samp, in.uv - float2(0.0, texel.y), level(0.0)).rgb
                       + u.sample(samp, in.uv + float2(0.0, texel.y), level(0.0)).rgb);
    float3 held = residual ? term.sample(samp, in.uv, level(0.0)).rgb
                           : (w > 1e-4 ? w * (s.rgb / s.a) : float3(0.0));
    float3 mine = u.sample(samp, in.uv, level(0.0)).rgb;
    return float4((1.0 - w) * avg + held - mine, 1.0);
}

// The finer level's residual restricted onto this one: the 2x2 block's mean
// times four, and nothing at all where this level holds a wall. The four is the
// operators' scale: each level's step averages a texel with its neighbors one
// texel away, and a texel here is two of the finer level's, so the same defect
// stands for four times the curvature. params[0].xy is the *finer* level's
// texel size, so the four taps land on its texel centers.
fragment float4 ollin_fx_diffuse_restrict(PresentOut in [[stage_in]],
                                          texture2d<float> walls [[texture(0)]],
                                          texture2d<float> fine [[texture(1)]],
                                          sampler samp [[sampler(0)]],
                                          constant float4 *params [[buffer(0)]]) {
    float2 texel = params[0].xy;
    float4 s = walls.sample(samp, in.uv, level(0.0));
    if (s.a >= 1.0) { return float4(0.0, 0.0, 0.0, 1.0); }
    float3 sum = fine.sample(samp, in.uv + float2(-0.5, -0.5) * texel, level(0.0)).rgb
               + fine.sample(samp, in.uv + float2( 0.5, -0.5) * texel, level(0.0)).rgb
               + fine.sample(samp, in.uv + float2(-0.5,  0.5) * texel, level(0.0)).rgb
               + fine.sample(samp, in.uv + float2( 0.5,  0.5) * texel, level(0.0)).rgb;
    return float4(sum, 1.0);
}

// One step on the correction equation, `e = (1 - w) avg(e) + r`: a held texel
// (w = 1) stays at its residual, which restriction left at zero. params[0].z = 1
// says there is no `e` yet, so its average reads as zero.
fragment float4 ollin_fx_diffuse_correct(PresentOut in [[stage_in]],
                                         texture2d<float> walls [[texture(0)]],
                                         texture2d<float> residual [[texture(1)]],
                                         texture2d<float> prev [[texture(2)]],
                                         sampler samp [[sampler(0)]],
                                         constant float4 *params [[buffer(0)]]) {
    float2 texel = params[0].xy;
    bool fresh = params[0].z > 0.5;
    float w = min(walls.sample(samp, in.uv, level(0.0)).a, 1.0);
    float3 r = residual.sample(samp, in.uv, level(0.0)).rgb;
    float3 avg = fresh ? float3(0.0)
               : 0.25 * (prev.sample(samp, in.uv - float2(texel.x, 0.0), level(0.0)).rgb
                       + prev.sample(samp, in.uv + float2(texel.x, 0.0), level(0.0)).rgb
                       + prev.sample(samp, in.uv - float2(0.0, texel.y), level(0.0)).rgb
                       + prev.sample(samp, in.uv + float2(0.0, texel.y), level(0.0)).rgb);
    return float4((1.0 - w) * avg + r, 1.0);
}

// The coarser correction prolonged and added: `fine + (1 - w) coarse`, the
// coarse read by uv so the sampler's own filtering is the bilinear upsample,
// and a held texel takes none of it.
fragment float4 ollin_fx_diffuse_prolong(PresentOut in [[stage_in]],
                                         texture2d<float> walls [[texture(0)]],
                                         texture2d<float> coarse [[texture(1)]],
                                         texture2d<float> fine [[texture(2)]],
                                         sampler samp [[sampler(0)]],
                                         constant float4 *params [[buffer(0)]]) {
    float w = min(walls.sample(samp, in.uv, level(0.0)).a, 1.0);
    float3 e = coarse.sample(samp, in.uv, level(0.0)).rgb;
    float3 f = fine.sample(samp, in.uv, level(0.0)).rgb;
    return float4(f + (1.0 - w) * e, 1.0);
}

// holographicFoil: the layer's alpha shape as a crumpled sheet of holographic
// foil. The sheet arrives as a lookup strip at texture(1) (FoilTable packs it):
// a cell grid in front of the facets, so a pixel reads its cell, walks the few
// facets the cell lists, and keeps the one that holds it. From that facet it has
// its corners and the heights of two of them above the third, which give the
// normal (lifted by the layer's own luminance at the corners when `relief`
// asks), and from the normal the facet's shade under the light, the stripe of
// the stepped spectrum it sits under (the band coordinate moved by the tilt,
// which is what breaks the rainbow at a crease), its nearest crease lit or
// darkened by how the light crosses it, and a cross glint at its corners when
// it faces the light hardest. params[0]: bandWidth, bandAngle, bandShift,
// phase; params[1]: lightAngle, lightElevation, relief, creases; params[2]:
// glints, amount, the spectrum strip's texel count, the layer's width in
// pixels; params[3]: its height, and the spectrum's stop count (one band each).
// The spectrum is texture(2), read by texel so a stepped ramp keeps its edges.
// A pixel off the sheet (the default sheet covers the layer, a handed-in one
// may not) reads as a flat facet with no creases and no glints. The corner
// samples name level(0), since they follow a loop a pixel leaves early.

static inline float4 ollin_foil_read(texture2d<float> strip, int i) {
    return strip.read(uint2(uint(max(i, 0)), 0u));
}

// The distance from p to the segment a-b.
static inline float ollin_foil_segment(float2 p, float2 a, float2 b) {
    float2 ab = b - a;
    float t = clamp(dot(p - a, ab) / max(dot(ab, ab), 1e-9), 0.0, 1.0);
    return length(p - (a + ab * t));
}

// A cross-shaped glint around the origin: a soft core and two thin arms.
static inline float ollin_foil_star(float2 r) {
    return exp(-dot(r, r) / 7.0)
         + 0.55 * exp(-abs(r.x) / 0.7 - abs(r.y) / 6.5)
         + 0.55 * exp(-abs(r.y) / 0.7 - abs(r.x) / 6.5);
}

fragment float4 ollin_fx_holographic_foil(PresentOut in [[stage_in]],
                                          texture2d<float> src [[texture(0)]],
                                          texture2d<float> facets [[texture(1)]],
                                          texture2d<float> bands [[texture(2)]],
                                          sampler samp [[sampler(0)]],
                                          constant float4 *params [[buffer(0)]]) {
    float bandWidth = max(params[0].x, 1.0), bandAngle = params[0].y;
    float bandShift = params[0].z, phase = params[0].w;
    float lightAngle = params[1].x, lightElevation = params[1].y;
    float relief = params[1].z, creases = params[1].w;
    float glints = params[2].x, amount = params[2].y;
    int stripCount = max(int(params[2].z), 1);
    float2 size = float2(max(params[2].w, 1.0), max(params[3].x, 1.0));
    float stops = max(params[3].y, 1.0);

    float4 s = src.sample(samp, in.uv);
    float2 p = in.uv * size;

    // The facet under the pixel: its cell's candidates, the first that holds it.
    float4 head = ollin_foil_read(facets, 0);
    float4 grid = ollin_foil_read(facets, 1);
    int columns = max(int(head.x), 1), rows = max(int(head.y), 1);
    float cell = max(head.z, 1e-6);
    int candidateStart = int(head.w), facetStart = int(grid.z);
    int cx = clamp(int(floor((p.x - grid.x) / cell)), 0, columns - 1);
    int cy = clamp(int(floor((p.y - grid.y) / cell)), 0, rows - 1);
    float4 slot = ollin_foil_read(facets, 2 + cy * columns + cx);
    int start = int(slot.x), count = min(int(slot.y), 48);
    bool found = false;
    float2 A = p, B = p, C = p;
    float2 dh = float2(0.0, 0.0);
    for (int k = 0; k < count; k++) {
        int index = start + k;
        float4 four = ollin_foil_read(facets, candidateStart + index / 4);
        int lane = index - (index / 4) * 4;
        float which = lane == 0 ? four.x : (lane == 1 ? four.y : (lane == 2 ? four.z : four.w));
        int base = facetStart + int(which) * 2;
        float4 t0 = ollin_foil_read(facets, base);
        float4 t1 = ollin_foil_read(facets, base + 1);
        float2 a = t0.xy, b = t0.zw, c = t1.xy;
        float2 v0 = b - a, v1 = c - a, v2 = p - a;
        float d = v0.x * v1.y - v1.x * v0.y;
        if (abs(d) < 1e-9) continue;
        float v = (v2.x * v1.y - v1.x * v2.y) / d;
        float w = (v0.x * v2.y - v2.x * v0.y) / d;
        float u = 1.0 - v - w;
        if (u >= -1e-4 && v >= -1e-4 && w >= -1e-4) {
            found = true;
            A = a; B = b; C = c;
            dh = t1.zw;
            break;
        }
    }

    // The normal of the lifted face, the layer's luminance added at the corners.
    float3 n = float3(0.0, 0.0, 1.0);
    if (found) {
        float ha = 0.0, hb = dh.x, hc = dh.y;
        if (relief > 0.0) {
            ha += relief * ollin_luma(ollin_unpremul(src.sample(samp, clamp(A / size, 0.0, 1.0), level(0))));
            hb += relief * ollin_luma(ollin_unpremul(src.sample(samp, clamp(B / size, 0.0, 1.0), level(0))));
            hc += relief * ollin_luma(ollin_unpremul(src.sample(samp, clamp(C / size, 0.0, 1.0), level(0))));
        }
        float3 e1 = float3(B - A, hb - ha), e2 = float3(C - A, hc - ha);
        n = cross(e1, e2);
        if (n.z < 0.0) n = -n;
        float len = length(n);
        n = len > 0.0 ? n / len : float3(0.0, 0.0, 1.0);
    }

    float3 L = float3(cos(lightAngle) * cos(lightElevation),
                      sin(lightAngle) * cos(lightElevation), sin(lightElevation));
    float ndotl = max(dot(n, L), 0.0);
    float3 tint = ollin_unpremul(s);

    // The base: a metal shade of the layer's own color, with a marker step
    // across the face on its downhill half.
    float2 centroid = (A + B + C) / 3.0;
    float marker = found ? 0.07 * (smoothstep(-0.75, 0.75, dot(p - centroid, n.xy)) - 0.5) : 0.0;
    float shade = 0.26 + 0.64 * pow(ndotl, 1.4) + marker;
    float3 color = tint * shade;

    // The stripes: the band coordinate, moved by the tilt, through the spectrum.
    float2 along = float2(cos(bandAngle), sin(bandAngle));
    float2 off = float2(cos(bandAngle + 0.65), sin(bandAngle + 0.65));
    float cycle = bandWidth * stops;
    float u = dot(p, along) + bandShift * dot(n.xy, off) + phase / 6.2831853 * cycle;
    float t = fract(u / cycle);
    float4 stripe = ollin_foil_read(bands, clamp(int(t * float(stripCount)), 0, stripCount - 1));
    // How much of the rainbow a facet shows: a sheen that follows its tilt
    // against a direction tied to the light, so some facets flash color and
    // others stay silver, and which ones changes as the light turns. A flat
    // sheet shows an even sheen.
    float2 sheenDir = float2(cos(lightAngle + 1.2), sin(lightAngle + 1.2));
    float sheen = found ? clamp(0.3 + 0.7 * (0.5 + 1.8 * dot(n.xy, sheenDir)), 0.0, 1.0) : 0.65;
    float3 stripeColor = mix(float3(0.85, 0.85, 0.85), stripe.rgb, 0.85) * (0.45 + 0.75 * ndotl);
    color = mix(color, stripeColor, stripe.a * sheen);
    color += 0.35 * pow(ndotl, 28.0);

    // The nearest crease: lit where the light crosses it squarely or the face
    // meets the light, dark otherwise.
    if (found && creases > 0.0) {
        float dAB = ollin_foil_segment(p, A, B);
        float dBC = ollin_foil_segment(p, B, C);
        float dCA = ollin_foil_segment(p, C, A);
        float dEdge = min(dAB, min(dBC, dCA));
        float2 edge = dEdge == dAB ? (B - A) : (dEdge == dBC ? (C - B) : (A - C));
        float across = abs(edge.x * L.y - edge.y * L.x) / (max(length(edge), 1e-6) * max(length(L.xy), 1e-6));
        float lit = max(smoothstep(0.72, 0.95, across), smoothstep(0.75, 0.92, ndotl));
        float halfWidth = 0.8 * creases;
        float mask = 1.0 - smoothstep(halfWidth - 0.5, halfWidth + 0.5, dEdge);
        float3 creaseColor = mix(float3(0.07, 0.07, 0.08), float3(1.1, 1.1, 1.15), lit);
        color = mix(color, creaseColor, mask * 0.85);
    }

    // The glints: a cross at each corner of a face that meets the light hardest.
    if (found && glints > 0.0) {
        float g = glints * smoothstep(0.74, 0.92, ndotl);
        float star = ollin_foil_star(p - A) + ollin_foil_star(p - B) + ollin_foil_star(p - C);
        color += g * 1.8 * star;
    }

    float4 foil = ollin_premul(max(color, 0.0), s.a);
    return amount <= 0.0 ? s : mix(s, foil, amount);
}

// chrome: the layer's alpha shape as airbrushed lettering chrome, the logo
// convention rather than a reflection. One signed distance does the work: the
// pixel's height above or below a horizon that crosses the layer at `horizon`
// of its height, bent by a sine of x and a cosine at a second frequency and
// drifting with the phase. Above it the sky strip (texture(1)) runs from the
// top of the layer to the horizon; below it the floor strip (texture(2)) runs
// from the horizon to the bottom, under a dark core band that fades into it.
// At the horizon a razor break of black, with a bright wire of the same height
// just above it in the sky. The strips are read with a lerp between texels so
// a page needs no float filtering. params[0]: horizon, warp, waves, phase;
// params[1]: coreWidth, breakWidth, amount, the layer's width in pixels;
// params[2]: its height; params[3]: the core color; params[4]: the wire color.
// The layer's own color tints the chrome, and its alpha is kept as it was.

static inline float3 ollin_chrome_strip(texture2d<float> strip, float t) {
    float x = clamp(t, 0.0, 1.0) * 255.0;
    float i = floor(x);
    float3 a = strip.read(uint2(uint(i), 0u)).rgb;
    float3 b = strip.read(uint2(uint(min(i + 1.0, 255.0)), 0u)).rgb;
    return mix(a, b, x - i);
}

fragment float4 ollin_fx_chrome(PresentOut in [[stage_in]],
                                texture2d<float> src [[texture(0)]],
                                texture2d<float> sky [[texture(1)]],
                                texture2d<float> floorStrip [[texture(2)]],
                                sampler samp [[sampler(0)]],
                                constant float4 *params [[buffer(0)]]) {
    float horizon = params[0].x, warp = params[0].y, waves = params[0].z, phase = params[0].w;
    float coreWidth = max(params[1].x, 0.0), breakWidth = max(params[1].y, 0.0);
    float amount = params[1].z;
    float2 size = float2(max(params[1].w, 1.0), max(params[2].x, 1.0));
    float4 core = params[3], wire = params[4];

    float4 s = src.sample(samp, in.uv);
    if (amount <= 0.0) return s;   // zero is an exact identity, not a round trip
    float3 c = ollin_unpremul(s);
    float2 p = in.uv * size;

    // The horizon under this column, and the pixel's signed height from it
    // (negative in the sky, positive on the floor), with a pixel of coverage.
    float k = 6.28318530718 * waves / size.x;
    float bend = sin(p.x * k + phase) + 0.55 * cos(p.x * k * 2.37 - 0.61 * phase);
    float hy = horizon * size.y + warp * bend;
    float d = p.y - hy;
    float aa = max(fwidth(d), 1e-3);

    // The sky from the top of the layer to the horizon, the floor from the
    // horizon to the bottom, and the core band fading into the floor.
    float3 skyC = ollin_chrome_strip(sky, p.y / max(hy, 1.0));
    float3 floorC = ollin_chrome_strip(floorStrip, d / max(size.y - hy, 1.0));
    float gap = breakWidth * 0.5;
    float3 below = mix(core.rgb, floorC, smoothstep(0.0, max(coreWidth, 1.0), d - gap));

    // The bands at the horizon: the wire in the sky, the black break, the floor
    // side. A break thinner than a pixel keeps its ink by coverage.
    float ink = min(breakWidth / aa, 1.0);
    float wireBand = smoothstep(-3.0 * gap - aa, -3.0 * gap + aa, d)
                   * (1.0 - smoothstep(-gap - aa, -gap + aa, d)) * ink;
    float breakBand = smoothstep(-gap - aa, -gap + aa, d)
                    * (1.0 - smoothstep(gap - aa, gap + aa, d)) * ink;
    float floorSide = smoothstep(gap - aa, gap + aa, d);
    float3 chrome = skyC;
    chrome = mix(chrome, wire.rgb, wireBand * wire.a);
    chrome = mix(chrome, float3(0.0), breakBand);
    chrome = mix(chrome, below, floorSide);

    return ollin_premul(mix(c, chrome * c, amount), s.a);
}

// MARK: - Material textures

// The cell grid in front of a TextureTable strip (the blooms of a Patina, the
// chips of a Terrazzo), read the way the foil reads its sheet: the two header
// texels, then the cell under p and its candidate list.
struct OllinTableCell {
    int start;            // where the cell's candidates start in the list
    int count;            // how many it lists
    int candidateStart;   // where the list starts in the strip
    int recordStart;      // where the records start in the strip
};

static inline OllinTableCell ollin_table_cell(texture2d<float> strip, float2 p) {
    float4 head = ollin_foil_read(strip, 0);
    float4 grid = ollin_foil_read(strip, 1);
    int columns = max(int(head.x), 1), rows = max(int(head.y), 1);
    float cell = max(head.z, 1e-6);
    int cx = clamp(int(floor((p.x - grid.x) / cell)), 0, columns - 1);
    int cy = clamp(int(floor((p.y - grid.y) / cell)), 0, rows - 1);
    float4 slot = ollin_foil_read(strip, 2 + cy * columns + cx);
    OllinTableCell c;
    c.start = int(slot.x);
    c.count = min(int(slot.y), 32);
    c.candidateStart = int(head.w);
    c.recordStart = int(grid.z);
    return c;
}

// The record index of candidate k of a cell, four to a texel.
static inline int ollin_table_candidate(texture2d<float> strip, OllinTableCell c, int k) {
    int index = c.start + k;
    float4 four = ollin_foil_read(strip, c.candidateStart + index / 4);
    int lane = index - (index / 4) * 4;
    return int(lane == 0 ? four.x : (lane == 1 ? four.y : (lane == 2 ? four.z : four.w)));
}

// A straight-alpha color laid over a premultiplied one.
static inline float4 ollin_texture_lay(float3 rgb, float a, float4 under) {
    float4 mark = float4(rgb * a, a);
    return mark + under * (1.0 - a);
}

// patina (rust, verdigris): corrosion read from a TextureTable strip at
// texture(0) (TextureTable.pack(Patina)), seven texels a blob: the center,
// mean radius, and tone; the four harmonic amplitudes; their phases; two
// blisters' centers; their radii and the mass offset; two more centers; their
// radii and the blister count. A pixel reads its cell, walks the blobs the
// cell lists, and for each one that reaches it lays the blob's stack over
// what is there. At crust 0 the blob is a bloom (the rust): the outer tone
// grained and darkened toward the core, the two nested masses in the next
// tones (the same waver at smaller scales, shifted off center), and the
// flaked lip (the outline displaced away from the light drawn dark and
// displaced toward it drawn light, both kept inside the bloom). At crust 1 it
// is a crust (the verdigris): a mottled film of the second tone with lighter
// patches of the first and worn patches of the third, pale mineral crust
// where the mottle peaks, and a powdery edge, the outline frayed by a noise
// and shedding specks just outside it. Either way the blisters (a dark arc
// on the side away from the light, a bright arc on the side toward it), the
// tide line (a pale deposit inside the edge that a noise around the blob
// turns on and off), and the drips (streaks running down from the blob's
// lower edge, tapering, in the stain's own color) are laid where their
// amounts ask. Every edge is a pixel of coverage from the ring function's
// own distance, so no derivative is taken inside the loop. params[0]: the
// layer's width and height in pixels, the light angle, lip; params[1]:
// blisters, tide, grain, a seed hash; params[2]: the background;
// params[3..6]: the four tones, outer to core; params[7]: drips, crust.

static inline float ollin_patina_waver(float angle, float4 amp, float4 phase) {
    return amp.x * sin(2.0 * angle + phase.x) + amp.y * sin(3.0 * angle + phase.y)
         + amp.z * sin(5.0 * angle + phase.z) + amp.w * sin(8.0 * angle + phase.w);
}

// The signed distance from p to a wavering ring around c (negative inside):
// the radial distance less the ring's radius at p's angle, the phases turned
// by `turn`.
static inline float ollin_patina_ring(float2 p, float2 c, float r, float4 amp, float4 phase, float turn) {
    float2 d = p - c;
    float angle = ollin_angle(d);
    return length(d) - r * (1.0 + ollin_patina_waver(angle, amp, phase + turn));
}

fragment float4 ollin_gen_patina(PresentOut in [[stage_in]],
                                 texture2d<float> strip [[texture(0)]],
                                 constant float4 *params [[buffer(0)]]) {
    float2 size = float2(max(params[0].x, 1.0), max(params[0].y, 1.0));
    float lightAngle = params[0].z, lip = params[0].w;
    float blisters = params[1].x, tide = params[1].y, grain = params[1].z, seed = params[1].w;
    float4 T0 = params[3], T1 = params[4], T2 = params[5], T3 = params[6];
    float drips = params[7].x, crust = clamp(params[7].y, 0.0, 1.0);
    float bloom = 1.0 - crust;
    float2 p = in.uv * size;
    float2 L = float2(cos(lightAngle), sin(lightAngle));
    float3 pale = mix(T0.rgb, float3(1.0), 0.55);

    float4 color = ollin_pat_premul(params[2]);
    OllinTableCell cell = ollin_table_cell(strip, p);
    for (int k = 0; k < cell.count; k++) {
        int base = cell.recordStart + ollin_table_candidate(strip, cell, k) * 7;
        float4 t0 = ollin_foil_read(strip, base);
        float2 c = t0.xy;
        float r = t0.z, tone = t0.w;
        if (r <= 0.0) continue;
        float4 amp = ollin_foil_read(strip, base + 1);
        float4 phase = ollin_foil_read(strip, base + 2);
        float d = ollin_patina_ring(p, c, r, amp, phase, 0.0);
        float2 rel = p - c;
        float g = 1.0 + grain * (0.35 * (ollin_vnoise(p * 0.45 + seed) - 0.5)
                              + 0.15 * (hash12(floor(p) + seed) - 0.5));

        // The drips: a few streaks down from the blob's lower edge, each in
        // its own column, tapering over a length of its own, read as the
        // ring's distance in that column so they start at the edge.
        if (drips > 0.0 && rel.y > 0.0 && d > 0.0 && d < 1.6 * r) {
            // Widest where it leaves the blob, wandering a little on the way
            // down, and ending in a drop, in the patina's own pale tone (the
            // crust) or its stain (the bloom): a water track, not a line.
            float3 stain = crust > 0.5 ? mix(T0.rgb, pale, 0.6) : mix(T1.rgb, T2.rgb, 0.5);
            for (int j = 0; j < 3; j++) {
                float hj = hash12(float2(tone * 31.0 + float(j) * 7.3, seed + float(j)));
                float hk = hash12(float2(seed * 3.0 + float(j) * 2.1, tone * 17.0));
                if (hk < 0.45) continue;
                float wander = (0.03 * r + 1.0) * sin(p.y * 0.045 + hj * 20.0);
                float xj = c.x + (hj - 0.5) * 1.2 * r + wander;
                float dx = abs(p.x - xj);
                if (dx > 0.08 * r + 4.0) continue;
                float reach = (0.5 + 1.2 * hk) * r * min(drips, 1.5);
                float below = ollin_patina_ring(float2(xj, p.y), c, r, amp, phase, 0.0);
                if (below <= 0.0 || below > reach + 0.1 * r) continue;
                float t = clamp(below / reach, 0.0, 1.0);
                float top = 0.05 * r + 1.5;
                float wj = top * (0.3 + 0.7 * (1.0 - t));
                // The drop at the end: the track swells again just before it stops.
                float past = (below - reach) / (0.06 * r + 1.0);
                float drop = exp(-past * past);
                wj = max(wj, top * 0.6 * drop);
                float a = (1.0 - smoothstep(wj - 1.2, wj + 1.2, dx)) * (0.5 + 0.5 * drop) * (1.0 - 0.6 * t);
                color = ollin_texture_lay(stain * g, 0.6 * a, color);
            }
        }

        if (d > 0.12 * r + 2.0) continue;
        float inside = 1.0 - smoothstep(-0.7, 0.7, d);
        float radial = clamp(length(rel) / max(r, 1e-3), 0.0, 1.0);
        float4 t4 = ollin_foil_read(strip, base + 4);

        if (bloom > 0.0) {
            // The bloom: the outer tone, grained, darkening toward the core.
            float3 body = mix(T0.rgb, T1.rgb, 0.3 * (1.0 - radial)) * (0.9 + 0.2 * tone) * g;
            color = ollin_texture_lay(body, T0.a * inside * bloom, color);

            // The nested masses, the next two tones, each shifted off center.
            float2 off = t4.zw * r;
            float d1 = ollin_patina_ring(p, c + off, 0.62 * r, amp, phase, 0.9);
            float m1 = (1.0 - smoothstep(-1.2, 1.2, d1)) * inside;
            color = ollin_texture_lay(T1.rgb * (0.92 + 0.16 * tone) * g, T1.a * m1 * bloom, color);
            float d2 = ollin_patina_ring(p, c + off * 1.7, 0.36 * r, amp, phase, 1.8);
            float m2 = (1.0 - smoothstep(-1.2, 1.2, d2)) * inside;
            color = ollin_texture_lay(T2.rgb * g, T2.a * m2 * bloom, color);
        }

        if (crust > 0.0) {
            // The crust: a mottled film, lighter patches, worn patches, and
            // pale mineral crust where the mottle peaks, under a powdery edge
            // frayed by a noise, shedding specks just outside it.
            float n1 = 0.6 * ollin_vnoise(p * 0.035 + float2(seed, tone * 9.0))
                     + 0.4 * ollin_vnoise(p * 0.09 + float2(tone * 3.0, seed));
            float n2 = ollin_vnoise(p * 0.06 + float2(tone * 5.0, seed * 2.0));
            float3 film = mix(T1.rgb, T0.rgb, smoothstep(0.35, 0.7, n1));
            // Worn patches: the film thins to the darker tone and lets the
            // surface under it show through.
            float worn = 1.0 - smoothstep(0.28, 0.42, n2);
            film = mix(film, T2.rgb, 0.5 * worn);
            float3 mineral = mix(T0.rgb, float3(1.0), 0.55);
            film = mix(film, mineral, 0.7 * smoothstep(0.6, 0.75, n1));
            float fray = (0.03 * r + 1.5) * 2.0 * (ollin_vnoise(p * 0.35 + seed) - 0.5);
            float frayed = 1.0 - smoothstep(-2.0, 1.5, d + fray);
            color = ollin_texture_lay(film * g, T1.a * frayed * crust * (1.0 - 0.45 * worn), color);
            // Specks shed just past the edge, none inside.
            float powder = step(0.955, hash12(floor(p * 0.5) + seed))
                         * smoothstep(-0.5, 1.0, d) * (1.0 - smoothstep(0.0, 0.12 * r, d));
            color = ollin_texture_lay(mineral, 0.8 * powder * crust, color);
        }

        // The flaked lip: the outline displaced away from the light drawn dark,
        // displaced toward it drawn light, both inside the bloom.
        if (lip > 0.0) {
            float e = lip * (1.5 + 0.02 * r);
            float lw = 0.8 + 0.012 * r;
            float dDark = ollin_patina_ring(p + L * e, c, r, amp, phase, 0.0);
            float dLight = ollin_patina_ring(p - L * e, c, r, amp, phase, 0.0);
            float dark = (1.0 - smoothstep(lw - 0.7, lw + 0.7, abs(dDark))) * inside;
            float light = (1.0 - smoothstep(lw - 0.7, lw + 0.7, abs(dLight))) * inside;
            color = ollin_texture_lay(T3.rgb, 0.9 * dark, color);
            color = ollin_texture_lay(pale, 0.7 * light, color);
        }

        // The blisters: a dark arc away from the light, a bright arc toward it.
        if (blisters > 0.0) {
            float4 t3 = ollin_foil_read(strip, base + 3);
            float4 t5 = ollin_foil_read(strip, base + 5);
            float4 t6 = ollin_foil_read(strip, base + 6);
            int count = clamp(int(t6.z), 0, 4);
            for (int j = 0; j < count; j++) {
                float2 cb = j == 0 ? t3.xy : (j == 1 ? t3.zw : (j == 2 ? t5.xy : t5.zw));
                float rb = j == 0 ? t4.x : (j == 1 ? t4.y : (j == 2 ? t6.x : t6.y));
                if (rb <= 0.0) continue;
                float2 db = p - cb;
                float dist = length(db);
                float facing = dist > 1e-4 ? dot(db / dist, L) : 0.0;
                float ring = 1.0 - smoothstep(0.6, 1.8, abs(dist - rb));
                float dome = 1.0 - smoothstep(-0.7, 0.7, dist - rb);
                float strength = min(blisters, 1.0);
                color = ollin_texture_lay(T2.rgb, 0.25 * strength * dome * inside, color);
                color = ollin_texture_lay(T3.rgb, 0.9 * blisters * ring * pow(max(-facing, 0.0), 1.5) * inside, color);
                color = ollin_texture_lay(pale, 0.8 * blisters * ring * pow(max(facing, 0.0), 1.5) * inside, color);
            }
        }

        // The tide line: a pale deposit inside the edge, gated around the
        // bloom by a noise read on the circle so it has no seam.
        if (tide > 0.0) {
            float tw = tide * (2.0 + 0.04 * r);
            float band = smoothstep(-tw - 1.5, -tw, d) * (1.0 - smoothstep(-1.5, -0.5, d));
            float angle = ollin_angle(rel);
            float n = ollin_vnoise(float2(cos(angle), sin(angle)) * 4.0 + float2(seed, tone * 7.0));
            float gate = smoothstep(0.5, 0.62, n);
            color = ollin_texture_lay(mix(T0.rgb, float3(1.0), 0.6), 0.85 * min(tide, 1.0) * band * gate, color);
        }
    }
    return color;
}

// terrazzo: chips read from a TextureTable strip at texture(0)
// (TextureTable.pack(Terrazzo)), four texels a chip: the center, radius, and
// rotation; the side count, tone, tier, and a hash; the corners' radius
// fractions, four and four. A pixel inside a chip's circle finds its angular
// sector, takes the two corners that bound it, and reads its signed distance
// from the edge between them (the chip is star-shaped about its center, so
// the sector's edge is the right one). The chip is its tone, jittered per chip
// and grained, with fine hatch lines at its own angle when its size allows
// them (the spacing follows the radius, and a chip too small for lines stays
// flat), a thin shade at its rim, and a pixel of coverage at the edge. The
// binder between chips is the background, speckled. params[0]: the layer's
// width and height in pixels, hatching, grain; params[1]: the tone count, a
// seed hash; params[2]: the background; params[3...]: the tones.

static inline float ollin_terrazzo_corner(float4 a, float4 b, int k) {
    float4 v = k < 4 ? a : b;
    int j = k < 4 ? k : k - 4;
    return j == 0 ? v.x : (j == 1 ? v.y : (j == 2 ? v.z : v.w));
}

fragment float4 ollin_gen_terrazzo(PresentOut in [[stage_in]],
                                   texture2d<float> strip [[texture(0)]],
                                   constant float4 *params [[buffer(0)]]) {
    float2 size = float2(max(params[0].x, 1.0), max(params[0].y, 1.0));
    float hatching = params[0].z, grain = params[0].w;
    int toneCount = max(int(params[1].x), 1);
    float seed = params[1].y;
    float2 p = in.uv * size;

    // The binder: the background, speckled like a poured floor.
    float4 bg = params[2];
    float speck = grain * (0.08 * (hash12(floor(p) + seed) - 0.5)
                        + 0.05 * (ollin_vnoise(p * 0.2 + seed) - 0.5));
    float4 color = ollin_pat_premul(float4(bg.rgb * (1.0 + speck), bg.a));

    OllinTableCell cell = ollin_table_cell(strip, p);
    for (int k = 0; k < cell.count; k++) {
        int base = cell.recordStart + ollin_table_candidate(strip, cell, k) * 4;
        float4 t0 = ollin_foil_read(strip, base);
        float2 c = t0.xy;
        float r = t0.z, rot = t0.w;
        float2 d = p - c;
        if (r <= 0.0 || dot(d, d) > (r + 1.5) * (r + 1.5)) continue;
        float4 t1 = ollin_foil_read(strip, base + 1);
        float4 c0 = ollin_foil_read(strip, base + 2);
        float4 c1 = ollin_foil_read(strip, base + 3);
        int n = clamp(int(t1.x), 3, 8);
        int tone = clamp(int(t1.y), 0, toneCount - 1);
        float h = t1.w;

        // The sector the pixel is in, and the edge between its two corners.
        float sector = 6.28318530718 / float(n);
        float u = fract((ollin_angle(d) - rot) / 6.28318530718) * float(n);
        int k0 = min(int(u), n - 1);
        int k1 = (k0 + 1) % n;
        float a0 = rot + float(k0) * sector, a1 = rot + float(k1) * sector;
        float2 P0 = c + float2(cos(a0), sin(a0)) * (r * ollin_terrazzo_corner(c0, c1, k0));
        float2 P1 = c + float2(cos(a1), sin(a1)) * (r * ollin_terrazzo_corner(c0, c1, k1));
        float2 edge = P1 - P0;
        float2 normal = normalize(float2(-edge.y, edge.x) + float2(1e-9, 0.0));
        float side = dot(p - P0, normal);
        float sd = dot(c - P0, normal) > 0.0 ? -side : side;   // negative inside
        float inside = 1.0 - smoothstep(-0.7, 0.7, sd);
        if (inside <= 0.0) continue;

        // The chip's tone, jittered per chip and grained, hatched by size.
        float4 T = params[3 + tone];
        float speckle = 1.0 + grain * 0.12 * (ollin_vnoise(p * 0.35 + h * 50.0) - 0.5);
        float3 col = T.rgb * (0.92 + 0.16 * h) * speckle;
        float spacing = r * 0.2;
        if (hatching > 0.0 && spacing >= 2.5) {
            float2 q = ollin_rot2(d, -rot - 0.35);
            float lineD = abs(fract(q.y / spacing + 0.5) - 0.5) * spacing;
            float lineW = 0.45 + 0.012 * r;
            float line = 1.0 - smoothstep(lineW - 0.6, lineW + 0.6, lineD);
            float margin = 1.0 - smoothstep(-2.5 - lineW, -1.0, sd);
            col *= 1.0 - 0.3 * min(hatching, 1.0) * line * margin;
        }
        float rim = smoothstep(-2.0, -0.3, sd);
        col *= 1.0 - 0.18 * rim;
        color = ollin_texture_lay(col, T.a * inside, color);
    }
    return color;
}

// bubbleWrap: a sheet of bubble wrap over the layer. The bubbles sit on a hex
// lattice with `radius` plus half the `gap` between a bubble's center and the
// film's middle; a pixel finds the nearest center (the nearer of the two
// interleaved rectangular lattices) and, inside the lens, reads the layer
// pulled toward the center by the magnification, more toward the rim as a
// dome bends more there. Over that: a shadow ring at the rim, a bright
// meniscus arc on the side toward the light and a dark one on the side away,
// a highlight spot on the dome toward the light with a fainter one opposite,
// and the faint milk of the film everywhere. The lens read follows a per-pixel
// return, so it names level(0). params[0]: radius, gap, magnification,
// lightAngle; params[1]: highlight, amount, the layer's width and height in
// pixels. A radius or an amount of zero returns the layer untouched.

static inline float2 ollin_bubble_center(float2 p, float pitch) {
    float rowH = pitch * 0.86602540378;
    float2 a = float2(round(p.x / pitch) * pitch, round(p.y / (2.0 * rowH)) * 2.0 * rowH);
    float2 b = float2((round(p.x / pitch - 0.5) + 0.5) * pitch,
                      (round(p.y / (2.0 * rowH) - 0.5) + 0.5) * 2.0 * rowH);
    return distance(p, a) < distance(p, b) ? a : b;
}

fragment float4 ollin_fx_bubble_wrap(PresentOut in [[stage_in]],
                                     texture2d<float> src [[texture(0)]],
                                     sampler samp [[sampler(0)]],
                                     constant float4 *params [[buffer(0)]]) {
    float radius = params[0].x, gap = params[0].y;
    float mag = max(params[0].z, 1.0), lightAngle = params[0].w;
    float highlight = params[1].x, amount = params[1].y;
    float2 size = float2(max(params[1].z, 1.0), max(params[1].w, 1.0));

    float4 s = src.sample(samp, in.uv);
    if (radius <= 0.0 || amount <= 0.0) return s;   // zero is an exact identity
    float2 p = in.uv * size;
    float pitch = 2.0 * radius + gap;
    float2 c = ollin_bubble_center(p, pitch);
    float2 d = p - c;
    float dist = length(d);
    float q = min(dist / radius, 1.0);
    float lens = 1.0 - smoothstep(radius - 0.7, radius + 0.7, dist);
    float2 L = float2(cos(lightAngle), sin(lightAngle));

    // The layer under the lens, pulled toward the center, more at the rim.
    float dome = sqrt(max(0.0, 1.0 - q * q));
    float2 pulled = c + d * ((1.0 / mag) * (0.75 + 0.25 * dome));
    float2 readAt = mix(p, pulled, lens) / size;
    float4 under = src.sample(samp, clamp(readAt, 0.0, 1.0), level(0));

    // The sheet's marks, each a straight color over what is there.
    float facing = dist > 1e-4 ? dot(d / dist, L) : 0.0;
    float ring = 1.0 - smoothstep(0.08, 0.22, abs(q - 0.86));
    float4 color = under;
    color = ollin_texture_lay(float3(1.0), 0.06 - 0.03 * lens, color);
    color = ollin_texture_lay(float3(0.0), 0.35 * smoothstep(0.7, 1.0, q) * lens, color);
    color = ollin_texture_lay(float3(0.0), 0.45 * ring * pow(max(-facing, 0.0), 1.5) * lens, color);
    color = ollin_texture_lay(float3(1.0), 0.6 * ring * pow(max(facing, 0.0), 1.5) * lens, color);
    float2 spot = c + L * (0.38 * radius);
    float2 glance = c - L * (0.5 * radius);
    float sr = 0.2 * radius, gr = 0.14 * radius;
    float spotA = exp(-dot(p - spot, p - spot) / (sr * sr));
    float glanceA = exp(-dot(p - glance, p - glance) / (gr * gr));
    color = ollin_texture_lay(float3(1.0), highlight * (0.85 * spotA + 0.25 * glanceA) * lens, color);

    return mix(s, color, amount);
}

// MARK: - scratches
//
// Hairline scratches on film: the layer is cut into lanes across the
// scratches' direction, and each lane may hold one scratch, a fine line at a
// thickness with a slow sideways wobble, running part of the way along the
// layer and broken into gaps where noise along it dips. A scratch keeps its
// place for a life of a few dozen frames, then the lane re-rolls it (or
// leaves it empty); while it lives it flickers on and off and in strength
// frame to frame, at film's 24 frames a second. Neighboring lanes are read
// too, so a wobble crosses a lane's edge without a cut. params[0]: count
// (lanes), thickness (pixels), length (a fraction of the layer), angle;
// params[1]: wobble (pixels), flicker, phase (seconds), seed; params[2]: the
// width and height; params[3]: the color (straight, linear).
fragment float4 ollin_gen_scratches(PresentOut in [[stage_in]],
                                    constant float4 *params [[buffer(0)]]) {
    float count = max(params[0].x, 1.0), thickness = params[0].y, length = params[0].z;
    float angle = params[0].w;
    float wobble = params[1].x, flicker = params[1].y;
    uint seed = uint(params[1].w);
    float frame = floor(params[1].z * 24.0);
    float2 size = params[2].xy;
    float2 center = 0.5 * size;
    float2 p = ollin_rot2(in.uv * size - center, -angle) + center;
    float span = abs(cos(angle)) * size.y + abs(sin(angle)) * size.x;
    float width = abs(cos(angle)) * size.x + abs(sin(angle)) * size.y;
    float lane = width / count;
    float home = floor((p.x - (center.x - 0.5 * width)) / lane);
    float alpha = 0.0;
    for (int k = -1; k <= 1; k++) {
        float i = home + float(k);
        // A lane's draws are keyed by whole numbers: the lane, the seed with
        // the kind of draw in its top byte, and the life or the frame the
        // draw belongs to. What the lane keeps for good is keyed by neither.
        uint id = uint(int(i));
        float2 kept = random2(uint3(id, seed, 0u));
        float life = 12.0 + 36.0 * kept.x;
        float epoch = floor(frame / life + kept.y);
        uint which = uint(int(epoch));
        float3 place = random3(uint3(id, seed ^ 0x01000000u, which));   // present, across, bends
        float3 run = random3(uint3(id, seed ^ 0x02000000u, which));     // turn, middle, reach
        float3 now = random3(uint3(id, seed ^ 0x03000000u, uint(int(frame))));   // off, shake, strength
        if (place.x > 0.7) continue;                       // an empty lane this life
        if (now.x < 0.6 * flicker) continue;               // off this frame
        float x = center.x - 0.5 * width + (i + 0.2 + 0.6 * place.y) * lane;
        x += wobble * sin(p.y / span * (3.0 + 5.0 * place.z) + 6.2831853 * run.x);
        x += (now.y - 0.5) * 0.6 * flicker;
        float d = abs(p.x - x);
        float line = saturate(0.5 * thickness + 0.5 - d);
        if (line <= 0.0) continue;
        // Where along the layer it runs, softened at its ends, and its gaps.
        float mid = (0.1 + 0.8 * run.y) * span;
        float reach = 0.5 * span * length * (0.6 + 0.8 * run.z);
        float along = abs(p.y - (center.y - 0.5 * span) - mid);
        float ends = 1.0 - smoothstep(reach * 0.85, reach, along);
        float gaps = smoothstep(0.25, 0.45, ollin_vnoise(float2(p.y / 23.0, i * 5.3 + epoch)));
        float strength = 1.0 - 0.45 * flicker * now.z;
        alpha = max(alpha, line * ends * gaps * strength * thickness / max(thickness, 1.0));
    }
    float a = alpha * params[3].a;
    return float4(params[3].rgb * a, a);
}
