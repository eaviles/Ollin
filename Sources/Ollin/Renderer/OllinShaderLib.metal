// Ollin shader library: the shared helper foundation.
//
// This is the first segment the renderer concatenates (see
// MetalRenderer.shaderSourceNames / loadLibrary / composeShaderSource), so it
// carries the preamble, the shared CPU/GPU struct definitions, and the general
// reusable helpers every later segment builds on (color management, hashing,
// noise, palettes, smooth-min, domain operators, and complex arithmetic).
//
// It is ONE library, used two ways: the framework's own shader segments are
// concatenated after it (and use these helpers directly), and a user-supplied
// shader is compiled with this same source spliced in as its prelude, so a
// sketch's shader can call `palette`, `valueNoise`, `smin`, `sdf` helpers, and
// the rest. Helpers meant only for the renderer's internal pipelines (the
// coverage tail, the SDF tagged-union decode, the present-pass dither) stay in
// their own segments, not here.
//
// Each helper is our own implementation written from the published technique;
// the technique sources are credited in the README's "Techniques" list, not
// named here. Sections are delimited with `// OLLIN_LIB_BEGIN <module>` /
// `// OLLIN_LIB_END <module>` so a user shader can opt into a subset of the
// library (the `using:` lever); the framework library always splices the whole
// file. The `base` and `user` sections are always included.

#include <metal_stdlib>
using namespace metal;

// The CPU/GPU shared structs (OllinVertex, Uniforms, SDFInstance, and the rest)
// are defined once in this header so their layout can't drift from the Swift
// side. At runtime the shader compiler has no include path, so MetalRenderer
// splices the header's text in here before compiling (see composeShaderSource),
// which is why the header ships beside the segments as a resource.
#include "OllinShaderTypes.h"

// OLLIN_LIB_BEGIN base
// MARK: - Color management
//
// The render targets composite in linear light, so colors are linearized before
// blending and encoded back to sRGB at the end. These two conversions are the
// foundation the whole pipeline (and any user shader's color math) leans on.

// Mirrored about zero, as the CPU curve is: a component below zero (a color
// outside sRGB named in Display P3) decodes as the light of its magnitude with
// the sign kept, so the same color lands on the same linear value either way.
static inline float3 srgbToLinear(float3 c) {
    float3 v = abs(c);
    float3 lo = v * (1.0 / 12.92);
    float3 hi = pow((v + 0.055) * (1.0 / 1.055), float3(2.4));
    return sign(c) * select(lo, hi, v > 0.04045);
}

static inline float3 linearToSrgb(float3 c) {
    c = clamp(c, 0.0, 1.0);
    float3 lo = c * 12.92;
    float3 hi = 1.055 * pow(c, float3(1.0 / 2.4)) - 0.055;
    return select(lo, hi, c > 0.0031308);
}

// Remap geometric anti-aliasing coverage to the alpha that, blended in linear
// light over a light ground, lands at the perceptual darkness the coverage
// implies. Used for strokes and small dots so a thin mark reads evenly dark at
// any angle (a linear-light blend would make a partially covered dark pixel read
// too light). It only touches partial coverage: perceptualCoverage(1) == 1 and
// perceptualCoverage(0) == 0, and never a shape's own fill/stroke alpha.
static inline float perceptualCoverage(float c) {
    return 1.0 - srgbToLinear(float3(1.0 - c)).x;
}

// Linear-light luminance (Rec. 709), the value tone and stylize math keys on.
// The internal name stays here because the always-spliced sections and the
// framework's own segments read it; the public `luma` lives under `color`, so a
// shader that asks for a narrower library can define a `luma` of its own.
static inline float ollin_luma(float3 c) { return dot(c, float3(0.2126, 0.7152, 0.0722)); }

// Un-premultiply / re-premultiply: a color op acts on straight color, but a
// composited layer stays premultiplied. Matters only where alpha < 1; an opaque
// frame is byte-unchanged.
static inline float3 ollin_unpremul(float4 c) { return c.a > 1e-4 ? c.rgb / c.a : c.rgb; }
static inline float4 ollin_premul(float3 rgb, float a) { return float4(rgb * a, a); }

// Rotate a 2D coordinate by `a` radians. The internal name stays here because the
// segments read it; the public `rotate2D` lives under `domain`, beside the other
// operators that move the point a field is evaluated at.
static inline float2 ollin_rot2(float2 p, float a) {
    float c = cos(a), s = sin(a);
    return float2(p.x * c - p.y * s, p.x * s + p.y * c);
}

// A signed -1...1 value read as a 0...1 amount, and back. sin and cos answer
// signed, while almost everything they drive (a mix, a brightness, a size)
// wants the unsigned form, so the pair is worth a name here as well as on the
// sketch side.
static inline float unipolar(float v) { return v * 0.5 + 0.5; }
static inline float2 unipolar(float2 v) { return v * 0.5 + 0.5; }
static inline float3 unipolar(float3 v) { return v * 0.5 + 0.5; }
static inline float4 unipolar(float4 v) { return v * 0.5 + 0.5; }
static inline float bipolar(float v) { return v * 2.0 - 1.0; }
static inline float2 bipolar(float2 v) { return v * 2.0 - 1.0; }
static inline float3 bipolar(float3 v) { return v * 2.0 - 1.0; }
static inline float4 bipolar(float4 v) { return v * 2.0 - 1.0; }
// OLLIN_LIB_END base

// OLLIN_LIB_BEGIN user
// MARK: - Light past white
//
// The sRGB encode with nothing cut off: the curve of `linearToSrgb` carried past
// 1 and mirrored about zero, so it is the inverse of `srgbToLinear` everywhere.
// A shader that works in light returns through it, and light past white (or a
// negative an earlier pass left) survives the return, where `linearToSrgb` hands
// back white. Written to give exactly 1 at 1.
//
// A section of its own, and one no module names: a shader of a sketch's own is
// given it whatever library it asks for, and the framework's own programs on an
// exported page, which carry `base` whole, do not carry it.
static inline float3 linearToExtendedSrgb(float3 c) {
    float3 v = abs(c);
    float3 lo = v * 12.92;
    float3 hi = 1.055 * (pow(v, float3(1.0 / 2.4)) - 1.0) + 1.0;
    return sign(c) * select(lo, hi, v > 0.0031308);
}
// OLLIN_LIB_END user

// OLLIN_LIB_BEGIN hash
// MARK: - Hashing
//
// Texture-free pseudo-random hashes (a few fract/dot rounds), plus a hash-driven
// disc sampler. The naming follows the common convention hashNM: N output
// channels from an M-component seed. They are for a seed that is a place (a
// pixel, a point of a field). A seed that is a counter (a thread's index, a
// frame, a step, a cell number in the thousands) goes to the whole-number
// draws below (`random`), since a float hash folds a counter into a few
// thousand values.

// 1 channel from a float seed, in [0, 1).
static inline float hash11(float p) {
    p = fract(p * 0.1031);
    p *= p + 33.33;
    p *= p + p;
    return fract(p);
}

// 1 channel from a float2 seed, in [0, 1).
static inline float hash12(float2 p) {
    float3 p3 = fract(float3(p.xyx) * 0.1031);
    p3 += dot(p3, p3.yzx + 33.33);
    return fract((p3.x + p3.y) * p3.z);
}

// 1 channel from a float3 seed, in [0, 1).
static inline float hash13(float3 p3) {
    p3 = fract(p3 * 0.1031);
    p3 += dot(p3, p3.zyx + 31.32);
    return fract((p3.x + p3.y) * p3.z);
}

// 2 channels from a float2 seed, each in [0, 1).
static inline float2 hash22(float2 p) {
    float3 p3 = fract(float3(p.xyx) * float3(0.1031, 0.1030, 0.0973));
    p3 += dot(p3, p3.yzx + 33.33);
    return fract((p3.xx + p3.yz) * p3.zy);
}

// 3 channels from a float3 seed, each in [0, 1).
static inline float3 hash33(float3 p3) {
    p3 = fract(p3 * float3(0.1031, 0.1030, 0.0973));
    p3 += dot(p3, p3.yxz + 33.33);
    return fract((p3.xxy + p3.yxx) * p3.zyx);
}

// MARK: Whole-number draws
//
// A draw keyed by whole numbers: a thread's index, a frame, a cell, a seed,
// which draw of the step this is. Every key is a draw of its own, uniform in
// [0, 1) on steps of 2^-24, so a million indices are a million places in the
// plane, give or take a pair that meets by chance, and two frames are two
// draws however far apart they are. A key is three numbers;
// the shorter forms fill the rest with 0, and one key's draws are the same
// whichever form asks (`random(a, b)` is `random2(a, b).x`).

// Three whole numbers hashed to three: the PCG3D hash, with each number's top
// half folded into its bottom half first. As published, two keys that differ
// only in a top bit give draws that lean the same way; folded, they do not.
static inline uint3 ollin_pcg3d(uint3 v) {
    v ^= v >> 16u;
    v = v * 1664525u + 1013904223u;
    v.x += v.y * v.z; v.y += v.z * v.x; v.z += v.x * v.y;
    v ^= v >> 16u;
    v.x += v.y * v.z; v.y += v.z * v.x; v.z += v.x * v.y;
    return v;
}

// One draw: the top 24 bits of the hash's first word, which a float holds
// exactly. The one to compare a probability against. It is exactly 0 once in
// 16,777,216 draws, where `hash12` is about once in 1,800, so a chance below
// that (a forest fire's lightning, a cold magnet's flip) fires at its own
// rate instead of at the hash's floor.
static inline float random(uint3 key) {
    return float(ollin_pcg3d(key).x >> 8u) * (1.0 / 16777216.0);
}
static inline float random(uint a, uint b, uint c) { return random(uint3(a, b, c)); }
static inline float random(uint a, uint b) { return random(uint3(a, b, 0u)); }

// Two draws from one key, and three: one from each word of the hash. The ones
// to place a sample with. The float hashes are coarse (about half of what
// `hash13` returns sits on a grid of 1,024 steps), and a sample placed on a
// grid leaves a ripple that no number of samples averages away.
static inline float2 random2(uint3 key) {
    return float2(ollin_pcg3d(key).xy >> 8u) * (1.0 / 16777216.0);
}
static inline float2 random2(uint a, uint b, uint c) { return random2(uint3(a, b, c)); }
static inline float2 random2(uint a, uint b) { return random2(uint3(a, b, 0u)); }
static inline float3 random3(uint3 key) {
    return float3(ollin_pcg3d(key) >> 8u) * (1.0 / 16777216.0);
}
static inline float3 random3(uint a, uint b, uint c) { return random3(uint3(a, b, c)); }
static inline float3 random3(uint a, uint b) { return random3(uint3(a, b, 0u)); }

// Two independent draws from the bell curve (mean 0, spread 1) from one key,
// by the Box-Muller transform. The radius takes the log of 1 minus a draw,
// which is never 0, so no draw is held to a floor: the longest radius, 5.77,
// comes once in 16,777,216 keys.
static inline float2 randomGaussian2(uint3 key) {
    float2 u = random2(key);
    float r = sqrt(-2.0 * log(1.0 - u.x));
    float a = 6.283185307179586 * u.y;
    return float2(r * cos(a), r * sin(a));
}
static inline float2 randomGaussian2(uint a, uint b, uint c) { return randomGaussian2(uint3(a, b, c)); }
static inline float2 randomGaussian2(uint a, uint b) { return randomGaussian2(uint3(a, b, 0u)); }

// A point in the unit disc, uniform over its *area* (radius via sqrt so samples
// don't bunch at the center), the right scatter for energy-conserving bokeh.
// `seed` is any per-sample value to decorrelate the draws.
static inline float2 discSample(float2 seed) {
    float2 h = hash22(seed);
    float r = sqrt(h.x);
    float a = h.y * 6.28318530718;
    return float2(cos(a), sin(a)) * r;
}

// A point in the unit ball, uniform over its *volume* (radius via the cube root,
// direction uniform over the sphere), from three numbers each uniform in
// [0, 1): the scatter a depth-of-field lens applies to a sample in camera
// space, where a point out of focus lands anywhere in a ball rather than a
// disc. The caller draws the numbers, so it chooses how good they are.
static inline float3 ballPoint(float3 u) {
    float r = pow(u.x, 1.0 / 3.0);
    float cosTheta = u.y * 2.0 - 1.0;
    float sinTheta = sqrt(max(1.0 - cosTheta * cosTheta, 0.0));
    float phi = u.z * 6.28318530718;
    return float3(sinTheta * cos(phi), sinTheta * sin(phi), cosTheta) * r;
}

// ballPoint with its three numbers hashed from `seed`, any per-sample value to
// decorrelate the draws: the three-dimensional counterpart of discSample.
static inline float3 ballSample(float3 seed) {
    return ballPoint(hash33(seed));
}
// A point in the iris a lens with straight blades leaves, from three numbers
// each uniform in [0, 1): a regular polygon of `blades` sides with the area of
// the unit disc, so a count of blades changes a highlight's shape and not the
// area it covers or the light it holds. With no turn the middle of an edge
// points along -x (an odd count points a corner along +x, an even one a flat
// side); `turn` is radians counterclockwise from there. Uniform over the
// polygon's area and exact, with no rejection and nothing thrown away, because
// every wedge of a regular polygon has the same area: one number picks the
// wedge, two more place the point in that wedge's triangle (the square root is
// what makes a triangle's own sampling uniform rather than bunched at its
// apex). A point in the aperture plane, which has no depth.
static inline float2 irisPoint(float3 u, uint blades, float turn) {
    float n = float(max(blades, 3u));
    float span = 6.28318530718 / n;
    float reach = sqrt(6.28318530718 / (n * sin(span)));
    float wedge = min(floor(u.x * n), n - 1.0);
    float a0 = turn + 3.14159265359 + 0.5 * span + wedge * span;
    float a1 = a0 + span;
    float2 corner0 = float2(cos(a0), sin(a0));
    float2 corner1 = float2(cos(a1), sin(a1));
    return reach * sqrt(u.y) * ((1.0 - u.z) * corner0 + u.z * corner1);
}
// OLLIN_LIB_END hash

// OLLIN_LIB_BEGIN noise
// MARK: - Noise
//
// Value noise (smoothed interpolation of per-cell hashes, in 2D and 3D, with a
// four-layer sum of its own, `valueFbm`), simplex noise (2D/3D, [-1, 1]),
// Worley cellular noise (2D/3D nearest/second-nearest distances), and gradient
// noise (2D/3D, [-1, 1]) with the family built on it: `fbm`, ridged and
// turbulence fbm, warped fbm (all [0, 1]), and the curl of the field in the
// plane and in space.
//
// The gradient family is the sketch's own, call for call: `gradientNoise` is
// `signedNoise`, and `fbm`, `ridgedFbm`, `turbulence`, `warpedFbm`, and
// `curlNoise` are the calls of the same names at their default settings. A
// shader has no seed, so the numbers are another draw of the field. Every
// measure of it is the sketch's: the range, the spread, the share that sits
// on an end of the range, and the size of its features at the same
// coordinates. A look tuned in draw() carries into per-pixel code. The one
// difference is the period: a seed's field repeats every 256 cells, and this
// one does not repeat.

static inline float ollin_vnoise(float2 p) {
    float2 i = floor(p), f = fract(p);
    float2 u = f * f * (3.0 - 2.0 * f);
    float a = hash12(i), b = hash12(i + float2(1, 0));
    float c = hash12(i + float2(0, 1)), d = hash12(i + float2(1, 1));
    return mix(mix(a, b, u.x), mix(c, d, u.x), u.y);
}
static inline float ollin_fbm(float2 p) {
    float v = 0.0, amp = 0.5;
    for (int i = 0; i < 4; i++) { v += amp * ollin_vnoise(p); p *= 2.0; amp *= 0.5; }
    return v / 0.9375;   // sum of amplitudes (0.5+0.25+0.125+0.0625)
}
static inline float valueNoise(float2 p) { return ollin_vnoise(p); }   // public-facing name
static inline float valueFbm(float2 p) { return ollin_fbm(p); }        // public-facing name

// The four-layer sum over the 3D value noise below, normalized to [0, 1]: the
// volumetric sibling of the sum in the plane.
static inline float valueNoise(float3 p);
static inline float ollin_fbm(float3 p) {
    float v = 0.0, amp = 0.5;
    for (int i = 0; i < 4; i++) { v += amp * valueNoise(p); p *= 2.0; amp *= 0.5; }
    return v / 0.9375;   // sum of amplitudes (0.5+0.25+0.125+0.0625)
}
static inline float valueFbm(float3 p) { return ollin_fbm(p); }        // public-facing name

// 3D value noise: trilinear interpolation of per-corner hashes.
static inline float valueNoise(float3 p) {
    float3 i = floor(p), f = fract(p);
    f = f * f * (3.0 - 2.0 * f);
    float c000 = hash13(i + float3(0.0, 0.0, 0.0));
    float c100 = hash13(i + float3(1.0, 0.0, 0.0));
    float c010 = hash13(i + float3(0.0, 1.0, 0.0));
    float c110 = hash13(i + float3(1.0, 1.0, 0.0));
    float c001 = hash13(i + float3(0.0, 0.0, 1.0));
    float c101 = hash13(i + float3(1.0, 0.0, 1.0));
    float c011 = hash13(i + float3(0.0, 1.0, 1.0));
    float c111 = hash13(i + float3(1.0, 1.0, 1.0));
    float x00 = mix(c000, c100, f.x), x10 = mix(c010, c110, f.x);
    float x01 = mix(c001, c101, f.x), x11 = mix(c011, c111, f.x);
    return mix(mix(x00, x10, f.y), mix(x01, x11, f.y), f.z);
}

// Simplex noise: gradient noise on the triangular (2D) / tetrahedral (3D)
// simplex lattice, in [-1, 1]. Rounder, more even grain than a square
// lattice's, with no axis-aligned bias. The sketch's `signedSimplexNoise`: the
// contrast gains are kept in sync with the CPU field (NoiseVariants.swift), so
// both sides read alike.

// The 12 gradient directions (a cube's edge midpoints), picked by a cell hash.
constant float3 ollin_grad3[12] = {
    float3( 1,  1, 0), float3(-1,  1, 0), float3( 1, -1, 0), float3(-1, -1, 0),
    float3( 1,  0, 1), float3(-1,  0, 1), float3( 1,  0,-1), float3(-1,  0,-1),
    float3( 0,  1, 1), float3( 0, -1, 1), float3( 0,  1,-1), float3( 0, -1,-1),
};

// One corner's contribution: a radial kernel ((0.5 - d^2)^4, zero beyond its
// ring, so corners hand off seamlessly) times the hashed gradient's pull.
static inline float ollin_simplex_corner(float2 d, float2 cell) {
    float t = 0.5 - dot(d, d);
    if (t < 0.0) return 0.0;
    t *= t;
    float3 g = ollin_grad3[int(hash12(cell) * 12.0)];
    return t * t * (g.x * d.x + g.y * d.y);
}

static inline float ollin_simplex_corner(float3 d, float3 cell) {
    float t = 0.5 - dot(d, d);
    if (t < 0.0) return 0.0;
    t *= t;
    float3 g = ollin_grad3[int(hash13(cell) * 12.0)];
    return t * t * dot(g, d);
}

static inline float simplexNoise(float2 p) {
    const float F2 = 0.3660254038;   // skew: simplex lattice -> square grid
    const float G2 = 0.2113248654;   // unskew, back to the plane
    float s = (p.x + p.y) * F2;
    float2 i = floor(p + s);
    float t = (i.x + i.y) * G2;
    float2 d0 = p - (i - t);
    float2 i1 = d0.x > d0.y ? float2(1, 0) : float2(0, 1);   // which triangle
    float2 d1 = d0 - i1 + G2;
    float2 d2 = d0 - 1.0 + 2.0 * G2;
    float n = ollin_simplex_corner(d0, i)
            + ollin_simplex_corner(d1, i + i1)
            + ollin_simplex_corner(d2, i + 1.0);
    return clamp(n * 81.3, -1.0, 1.0);
}

static inline float simplexNoise(float3 p) {
    const float F3 = 1.0 / 3.0, G3 = 1.0 / 6.0;
    float s = (p.x + p.y + p.z) * F3;
    float3 i = floor(p + s);
    float t = (i.x + i.y + i.z) * G3;
    float3 d0 = p - (i - t);
    // Rank the offsets: the descent order through the tetrahedron's corners.
    // x comes before y, y before z, and x before z, a tie going to the first
    // of the pair each time, so three equal offsets still rank as an order.
    float3 g = step(d0.yzx, d0.xyz);
    g.z = 1.0 - step(d0.z, d0.x);
    float3 l = 1.0 - g;
    float3 i1 = min(g, l.zxy);
    float3 i2 = max(g, l.zxy);
    float3 d1 = d0 - i1 + G3;
    float3 d2 = d0 - i2 + 2.0 * G3;
    float3 d3 = d0 - 1.0 + 3.0 * G3;
    float n = ollin_simplex_corner(d0, i)
            + ollin_simplex_corner(d1, i + i1)
            + ollin_simplex_corner(d2, i + i2)
            + ollin_simplex_corner(d3, i + 1.0);
    return clamp(n * 87.7, -1.0, 1.0);
}

// Cellular (Worley) noise: one hashed feature point per unit cell; worley2
// returns the distances to the nearest and second-nearest points (their gap is
// zero on the borders between cells, the crack-and-vein reading). The nearest
// distance reads roughly in [0, 1]: dark cell cores, bright walls. `jitter`
// runs the cells from a regular grid (0) to fully organic (1), and is held to
// that range: past 1 a point would leave its cell, where no search finds it.
//
// The search is exact. The two nearest points are almost always in the cells
// around the sample's own, and now and then the second-nearest is two cells
// away, which a search of the near cells alone shows as a seam in the second
// distance. So the cells two away are read as well, only where a point there
// could beat the second-nearest found, and each of them only when the nearest
// its point can be is nearer than that.
//
// A cell is keyed by its whole-number coordinates, taken from the sample once,
// so a cell's point is the same bits wherever it is asked for and no stretch
// of cells repeats another.

// A whole number mixed so that every bit asked moves every bit answered: two
// rounds of a shift and a multiply.
static inline uint ollin_mix_bits(uint h) {
    h ^= h >> 16u; h *= 0x21F0AAADu;
    h ^= h >> 15u; h *= 0x735A2D97u;
    h ^= h >> 15u;
    return h;
}

// A cell's word, one coordinate folded in at a time, so a search that walks a
// block of cells mixes a column once and a row once. The first coordinates
// take one multiply and a shift each; the last is spread over the word by an
// odd multiplier, and the full mix runs once, on the sum.
static inline uint ollin_worley_column(int x) {
    uint h = uint(x) * 0x9E3779B1u;
    return h ^ (h >> 15u);
}
static inline uint ollin_worley_row(uint column, int y) {
    uint h = (column + uint(y)) * 0x85EBCA77u;
    return h ^ (h >> 13u);
}
static inline uint ollin_worley_word(int2 cell) {
    return ollin_mix_bits(ollin_worley_column(cell.x) + uint(cell.y) * 0x85EBCA77u);
}
static inline uint ollin_worley_word(int3 cell) {
    return ollin_mix_bits(ollin_worley_row(ollin_worley_column(cell.x), cell.y) + uint(cell.z) * 0xC2B2AE3Du);
}

// A cell's feature point in the cell's own unit square, from the cell's word:
// 16 bits a coordinate. With `orbits` the point circles inside its cell as
// `phase` runs, a whole turn every 2π; either way it keeps between
// 0.5 - jitter / 2 and 0.5 + jitter / 2 of the way across.
static inline float2 ollin_worley_point(uint word, float jitter, float phase, bool orbits) {
    float2 u = float2(float(word & 0xFFFFu), float(word >> 16u)) * (1.0 / 65536.0);
    if (orbits) { return 0.5 + 0.5 * jitter * sin(phase + 6.28318530718 * u); }
    return 0.5 + (u - 0.5) * jitter;
}
// The same in a unit cube: 11 bits for x and for y, 10 for z.
static inline float3 ollin_worley_point(uint word, float jitter) {
    float3 u = float3(float(word & 0x7FFu), float((word >> 11u) & 0x7FFu), float(word >> 22u))
             * float3(1.0 / 2048.0, 1.0 / 2048.0, 1.0 / 1024.0);
    return 0.5 + (u - 0.5) * jitter;
}

// The plane's search: the squared distances to the nearest and second-nearest
// points in xy, and the nearest point's cell in zw.
static inline float4 ollin_worley_search(float2 p, float jitter, float phase, bool orbits) {
    jitter = clamp(jitter, 0.0, 1.0);
    float2 i = floor(p), f = p - i;
    int2 ci = int2(i);
    float f1 = 64.0, f2 = 64.0;
    float2 winner = float2(0.0);
    uint first = uint(ci.y - 1) * 0x85EBCA77u;
    for (int x = -1; x <= 1; x++) {
        uint column = ollin_worley_column(ci.x + x);
        uint spread = first;
        for (int y = -1; y <= 1; y++) {
            float2 nb = float2(x, y);
            float2 d = nb + ollin_worley_point(ollin_mix_bits(column + spread), jitter, phase, orbits) - f;
            float dd = dot(d, d);
            if (dd < f1) { f2 = f1; f1 = dd; winner = nb; } else if (dd < f2) { f2 = dd; }
            spread += 0x85EBCA77u;
        }
    }
    // A cell's point keeps between `low` and `high` of the way across it, so
    // the nearest a point two cells off can be is 1 + low past the sample's
    // nearest side of its own cell. The entry is taken a hair early, so a
    // second distance that rounds onto that bound still reads the ring.
    float low = 0.5 + (0.0 - 0.5) * jitter, high = 0.5 + (1.0 - 0.5) * jitter;
    float2 edge = min(f, 1.0 - f);
    float reach = 1.0 + low + min(edge.x, edge.y);
    if (f2 > reach * reach * 0.99999) {
        for (int x = -2; x <= 2; x++) {
            for (int y = -2; y <= 2; y++) {
                if (abs(x) < 2 && abs(y) < 2) continue;
                float2 nb = float2(x, y);
                float2 gap = max(max(nb + low - f, f - (nb + high)), 0.0);
                if (dot(gap, gap) >= f2) continue;
                float2 d = nb + ollin_worley_point(ollin_worley_word(ci + int2(x, y)), jitter, phase, orbits) - f;
                float dd = dot(d, d);
                if (dd < f1) { f2 = f1; f1 = dd; winner = nb; } else if (dd < f2) { f2 = dd; }
            }
        }
    }
    return float4(f1, f2, i + winner);
}

static inline float2 worley2(float2 p, float jitter) {
    return sqrt(ollin_worley_search(p, jitter, 0.0, false).xy);
}
static inline float2 worley2(float2 p) { return worley2(p, 1.0); }
static inline float worley(float2 p, float jitter) { return worley2(p, jitter).x; }
static inline float worley(float2 p) { return worley2(p, 1.0).x; }

// 3D cellular noise, by the same exact search: the cells around the sample's
// own, then the shell two away where a point there could be the answer. Drift
// z over time to bubble the cells.
static inline float2 worley2(float3 p, float jitter) {
    jitter = clamp(jitter, 0.0, 1.0);
    float3 i = floor(p), f = p - i;
    int3 ci = int3(i);
    float f1 = 64.0, f2 = 64.0;   // squared; the two winners are rooted at the end
    uint first = uint(ci.z - 1) * 0xC2B2AE3Du;
    for (int x = -1; x <= 1; x++) {
        uint column = ollin_worley_column(ci.x + x);
        for (int y = -1; y <= 1; y++) {
            uint row = ollin_worley_row(column, ci.y + y);
            uint spread = first;
            for (int z = -1; z <= 1; z++) {
                float3 d = float3(x, y, z) + ollin_worley_point(ollin_mix_bits(row + spread), jitter) - f;
                float dd = dot(d, d);
                if (dd < f1) { f2 = f1; f1 = dd; } else if (dd < f2) { f2 = dd; }
                spread += 0xC2B2AE3Du;
            }
        }
    }
    float low = 0.5 + (0.0 - 0.5) * jitter, high = 0.5 + (1.0 - 0.5) * jitter;
    float3 edge = min(f, 1.0 - f);
    float reach = 1.0 + low + min(edge.x, min(edge.y, edge.z));
    if (f2 > reach * reach * 0.99999) {
        for (int x = -2; x <= 2; x++) {
            for (int y = -2; y <= 2; y++) {
                for (int z = -2; z <= 2; z++) {
                    if (abs(x) < 2 && abs(y) < 2 && abs(z) < 2) continue;
                    float3 nb = float3(x, y, z);
                    float3 gap = max(max(nb + low - f, f - (nb + high)), 0.0);
                    if (dot(gap, gap) >= f2) continue;
                    float3 d = nb + ollin_worley_point(ollin_worley_word(ci + int3(x, y, z)), jitter) - f;
                    float dd = dot(d, d);
                    if (dd < f1) { f2 = f1; f1 = dd; } else if (dd < f2) { f2 = dd; }
                }
            }
        }
    }
    return sqrt(float2(f1, f2));
}
static inline float2 worley2(float3 p) { return worley2(p, 1.0); }
static inline float worley(float3 p, float jitter) { return worley2(p, jitter).x; }
static inline float worley(float3 p) { return worley2(p, 1.0).x; }

// MARK: Gradient noise
//
// A direction at every lattice corner, one of the twelve a cube's edges point
// along, and between corners the pulls of the cell's corners faded into one
// another by the quintic curve. The field is zero at every corner, and its
// features are a cell across.

// A corner's word, from its whole-number coordinates: one coordinate folded in
// at a time, as a cell's word is above, with multipliers of its own. A corner's
// direction and the feature point of the cell at the same coordinates are read
// from two unrelated words.
static inline uint ollin_lattice_column(int x) {
    uint h = uint(x) * 0x27D4EB2Fu;
    return h ^ (h >> 15u);
}
static inline uint ollin_lattice_row(uint column, int y) {
    uint h = (column + uint(y)) * 0x165667B1u;
    return h ^ (h >> 13u);
}
static inline uint ollin_lattice_word(uint row, int z) {
    return ollin_mix_bits(row + uint(z) * 0x7FEB352Du);
}

// One of the twelve directions, named by the top half of a corner's word.
static inline float3 ollin_lattice_direction(uint word) {
    return ollin_grad3[int(((word >> 16u) * 12u) >> 16u)];
}
// The direction at one corner. The fields below walk a cell's corners with the
// column and the row words shared; this is the same answer for a corner alone.
static inline float3 ollin_lattice_corner(int3 corner) {
    return ollin_lattice_direction(
        ollin_lattice_word(ollin_lattice_row(ollin_lattice_column(corner.x), corner.y), corner.z));
}

// The fade between corners and its slope: 6t^5 - 15t^4 + 10t^3, level at both
// ends to the second derivative, so the field has no crease along a cell's edge.
static inline float2 ollin_fade(float2 t) { return t * t * t * (t * (t * 6.0 - 15.0) + 10.0); }
static inline float3 ollin_fade(float3 t) { return t * t * t * (t * (t * 6.0 - 15.0) + 10.0); }
static inline float2 ollin_fade_slope(float2 t) { return 30.0 * t * t * (t - 1.0) * (t - 1.0); }
static inline float3 ollin_fade_slope(float3 t) { return 30.0 * t * t * (t - 1.0) * (t - 1.0); }

// The field in the plane before its gain and its clamp, with its slope: the
// value in x (between -1 and 1, and within 0.5 of zero over all but four
// points in a hundred), the slope along x and y in yz, worked out in
// closed form from the one walk of the cell's four corners. The plane is the
// field in space at z = 0: a corner's word there is its word in space, and the
// corners above the plane carry no weight.
static inline float3 ollin_gradient_field(float2 p) {
    float2 i = floor(p), f = p - i;
    int2 c = int2(i);
    float2 u = ollin_fade(f), du = ollin_fade_slope(f);
    uint x0 = ollin_lattice_column(c.x), x1 = ollin_lattice_column(c.x + 1);
    float2 g00 = ollin_lattice_direction(ollin_lattice_word(ollin_lattice_row(x0, c.y), 0)).xy;
    float2 g10 = ollin_lattice_direction(ollin_lattice_word(ollin_lattice_row(x1, c.y), 0)).xy;
    float2 g01 = ollin_lattice_direction(ollin_lattice_word(ollin_lattice_row(x0, c.y + 1), 0)).xy;
    float2 g11 = ollin_lattice_direction(ollin_lattice_word(ollin_lattice_row(x1, c.y + 1), 0)).xy;
    float n00 = dot(g00, f), n10 = dot(g10, f - float2(1.0, 0.0));
    float n01 = dot(g01, f - float2(0.0, 1.0)), n11 = dot(g11, f - float2(1.0, 1.0));
    float2 iu = 1.0 - u;
    float value = (n00 * iu.x + n10 * u.x) * iu.y + (n01 * iu.x + n11 * u.x) * u.y;
    float2 slope = (g00 * iu.x + g10 * u.x) * iu.y + (g01 * iu.x + g11 * u.x) * u.y;
    slope.x += du.x * ((n10 - n00) * iu.y + (n11 - n01) * u.y);
    slope.y += du.y * ((n01 - n00) * iu.x + (n11 - n10) * u.x);
    return float3(value, slope);
}

// The same in space: the value in x, the slope along x, y, and z in yzw, from
// one walk of the cell's eight corners.
static inline float4 ollin_gradient_field(float3 p) {
    float3 i = floor(p), f = p - i;
    int3 c = int3(i);
    float3 u = ollin_fade(f), du = ollin_fade_slope(f);
    uint x0 = ollin_lattice_column(c.x), x1 = ollin_lattice_column(c.x + 1);
    uint r00 = ollin_lattice_row(x0, c.y), r10 = ollin_lattice_row(x1, c.y);
    uint r01 = ollin_lattice_row(x0, c.y + 1), r11 = ollin_lattice_row(x1, c.y + 1);
    float3 g000 = ollin_lattice_direction(ollin_lattice_word(r00, c.z));
    float3 g100 = ollin_lattice_direction(ollin_lattice_word(r10, c.z));
    float3 g010 = ollin_lattice_direction(ollin_lattice_word(r01, c.z));
    float3 g110 = ollin_lattice_direction(ollin_lattice_word(r11, c.z));
    float3 g001 = ollin_lattice_direction(ollin_lattice_word(r00, c.z + 1));
    float3 g101 = ollin_lattice_direction(ollin_lattice_word(r10, c.z + 1));
    float3 g011 = ollin_lattice_direction(ollin_lattice_word(r01, c.z + 1));
    float3 g111 = ollin_lattice_direction(ollin_lattice_word(r11, c.z + 1));
    float n000 = dot(g000, f), n100 = dot(g100, f - float3(1.0, 0.0, 0.0));
    float n010 = dot(g010, f - float3(0.0, 1.0, 0.0)), n110 = dot(g110, f - float3(1.0, 1.0, 0.0));
    float n001 = dot(g001, f - float3(0.0, 0.0, 1.0)), n101 = dot(g101, f - float3(1.0, 0.0, 1.0));
    float n011 = dot(g011, f - float3(0.0, 1.0, 1.0)), n111 = dot(g111, f - float3(1.0, 1.0, 1.0));
    float3 iu = 1.0 - u;
    // The four edges along x, then the two faces, then the cell.
    float nx00 = n000 * iu.x + n100 * u.x, nx10 = n010 * iu.x + n110 * u.x;
    float nx01 = n001 * iu.x + n101 * u.x, nx11 = n011 * iu.x + n111 * u.x;
    float value = (nx00 * iu.y + nx10 * u.y) * iu.z + (nx01 * iu.y + nx11 * u.y) * u.z;
    float3 gx00 = g000 * iu.x + g100 * u.x, gx10 = g010 * iu.x + g110 * u.x;
    float3 gx01 = g001 * iu.x + g101 * u.x, gx11 = g011 * iu.x + g111 * u.x;
    float3 slope = (gx00 * iu.y + gx10 * u.y) * iu.z + (gx01 * iu.y + gx11 * u.y) * u.z;
    // The fade's own slope along each axis, weighted by the other two.
    slope.x += du.x * (((n100 - n000) * iu.y + (n110 - n010) * u.y) * iu.z
                     + ((n101 - n001) * iu.y + (n111 - n011) * u.y) * u.z);
    slope.y += du.y * ((nx10 - nx00) * iu.z + (nx11 - nx01) * u.z);
    slope.z += du.z * ((nx01 - nx00) * iu.y + (nx11 - nx10) * u.y);
    return float4(value, slope);
}

// Gradient noise in [-1, 1]: the field at the sketch's gain, cut off at both
// ends. The gain fills the range (the spread is a quarter of it, where the
// bare field's is an eighth), and about four points in a hundred sit exactly
// on an end in the plane, six in space. The sketch's `signedNoise(x, y)` and `signedNoise(x, y, z)`; map
// it with 0.5 + 0.5 * n for the sketch's `noise`.
static inline float gradientNoise(float2 p) {
    return clamp(2.0 * ollin_gradient_field(p).x, -1.0, 1.0);
}
static inline float gradientNoise(float3 p) {
    return clamp(2.0 * ollin_gradient_field(p).x, -1.0, 1.0);
}

// Where layer `k` of a layered sum reads the field: `k` steps of
// (31.416, 47.853, 12.679) along, added after the layer's own scaling, the
// first layer (k = 0) where it is. The field is zero at every lattice corner,
// and with each layer twice as fine as the last a whole-number point is a
// corner of every layer at once: unmoved, `fbm` is exactly its middle value
// there, `turbulence` 0, and `ridgedFbm` 1. The step has a fraction on every axis, so a layer past the first is
// off the lattice wherever the first is on it. The layers are moved and never
// turned, so an axis that carries time, or one stretched on purpose, reads the
// same way in every layer.
static inline float2 ollin_layer_place(float2 p, int k) { return p + float(k) * float2(31.416, 47.853); }
static inline float3 ollin_layer_place(float3 p, int k) { return p + float(k) * float3(31.416, 47.853, 12.679); }

// Fractal noise in [0, 1]: four layers of the gradient noise, each twice as
// fine as the last and half its weight, each at its own place. The sketch's
// `fbm(x, y)` and `fbm(x, y, z)` at their default settings.
static inline float fbm(float2 p) {
    float sum = 0.0, amp = 1.0, frequency = 1.0;
    for (int k = 0; k < 4; k++) {
        sum += amp * (0.5 + 0.5 * gradientNoise(ollin_layer_place(p * frequency, k)));
        amp *= 0.5;
        frequency *= 2.0;
    }
    return sum / 1.875;   // the layers' weights: 1 + 0.5 + 0.25 + 0.125
}
static inline float fbm(float3 p) {
    float sum = 0.0, amp = 1.0, frequency = 1.0;
    for (int k = 0; k < 4; k++) {
        sum += amp * (0.5 + 0.5 * gradientNoise(ollin_layer_place(p * frequency, k)));
        amp *= 0.5;
        frequency *= 2.0;
    }
    return sum / 1.875;
}

// Ridged fbm: each layer folds the signed field into creases ((1 - |n|)
// squared), and a layer only contributes where the one below was strong, so
// bright ridge lines gather over dark valleys (the mountainous-terrain look).
// In [0, 1]; four layers at their own places, like fbm. The sketch's
// `ridgedFbm(x, y)`.
static inline float ridgedFbm(float2 p) {
    float sum = 0.0, amp = 1.0, frequency = 1.0, feedback = 1.0;
    for (int k = 0; k < 4; k++) {
        float s = 1.0 - abs(gradientNoise(ollin_layer_place(p * frequency, k)));
        s *= s;
        s *= feedback;
        sum += s * amp;
        feedback = clamp(s * 2.0, 0.0, 1.0);
        amp *= 0.5;
        frequency *= 2.0;
    }
    return sum / 1.875;
}

// Turbulence: fbm over the folded field (each layer takes |signed noise|), so
// the layers pile into billows with creased seams, the classic cloud and
// marble basis. In [0, 1]; four layers at their own places, like fbm. The
// sketch's `turbulence(x, y)`.
static inline float turbulence(float2 p) {
    float sum = 0.0, amp = 1.0, frequency = 1.0;
    for (int k = 0; k < 4; k++) {
        sum += amp * abs(gradientNoise(ollin_layer_place(p * frequency, k)));
        amp *= 0.5;
        frequency *= 2.0;
    }
    return sum / 1.875;
}

// Warped fbm: the field displaces its own sampling coordinates, twice over,
// smearing the layers into flowing marble and cloud forms. `warp` scales the
// displacement: 0 is exactly fbm(p), 1 the classic strength. In [0, 1]. The
// sketch's `warpedFbm(x, y, warp:)`.
static inline float warpedFbm(float2 p, float warp) {
    // No warp displaces nothing, so the four sums that would have displaced
    // it are not read.
    if (warp == 0.0) { return fbm(p); }
    float k = 4.0 * warp;
    float2 q = float2(fbm(p), fbm(p + float2(5.2, 1.3)));
    float2 r = float2(fbm(p + k * q + float2(1.7, 9.2)),
                      fbm(p + k * q + float2(8.3, 2.8)));
    return fbm(p + k * r);
}

// The same recipe over the value sum.
static inline float ollin_warped_fbm(float2 p, float warp) {
    float k = 4.0 * warp;
    float2 q = float2(ollin_fbm(p), ollin_fbm(p + float2(5.2, 1.3)));
    float2 r = float2(ollin_fbm(p + k * q + float2(1.7, 9.2)),
                      ollin_fbm(p + k * q + float2(8.3, 2.8)));
    return ollin_fbm(p + k * r);
}

// Curl noise: the divergence-free 2D flow that is the curl of the gradient
// field ψ, i.e. (∂ψ/∂y, −∂ψ/∂x). Particles advected by it swirl and never
// converge to sinks, the classic flow-field look. ψ is the sketch's `noise`
// before its clamp, and the slope is its own, in closed form: the flow has no
// patches where it stands still, and a step along it costs one walk of a cell.
// The sketch's `curlNoise(x, y)`.
static inline float2 curlNoise(float2 p) {
    float2 slope = ollin_gradient_field(p).yz;
    return float2(slope.y, -slope.x);
}

// The curl of a value-noise potential, by differences a tenth of a cell to
// each side: a gentler flow with broader eddies.
static inline float2 ollin_value_curl(float2 p) {
    const float e = 0.1;
    float n_yp = ollin_vnoise(p + float2(0.0, e));
    float n_ym = ollin_vnoise(p - float2(0.0, e));
    float n_xp = ollin_vnoise(p + float2(e, 0.0));
    float n_xm = ollin_vnoise(p - float2(e, 0.0));
    float dpsidy = (n_yp - n_ym) / (2.0 * e);
    float dpsidx = (n_xp - n_xm) / (2.0 * e);
    return float2(dpsidy, -dpsidx);
}

// The 3D form: the curl of a vector potential made of three copies of the
// gradient field, each read at its own offset. Divergence-free like the 2D
// one, so a particle it carries swirls and never gathers, and geometry it
// bends bends as if a fluid had passed through. The sketch's
// `curlNoise(x, y, z)`.
static inline float3 curlNoise(float3 p) {
    float3 a = ollin_gradient_field(p).yzw;
    float3 b = ollin_gradient_field(p + float3(31.4, -47.2, 12.9)).yzw;
    float3 c = ollin_gradient_field(p + float3(-71.1, 23.6, -58.3)).yzw;
    // Each component is a difference of two partials: (dψc/dy - dψb/dz, ...).
    return float3(c.y - b.z, a.z - c.x, b.x - a.y);
}

// The Chladni standing-wave field of a square plate: two mirrored plate modes
// superposed, a*cos(n*pi*x)*cos(m*pi*y) + b*cos(m*pi*x)*cos(n*pi*y) over plate
// coordinates 0...1, normalized to [-1, 1]. Sand gathers on the zero set.
// Mirrors the CPU helper of the same name; m == n cancels to zero at the
// default amplitudes (1, -1).
static inline float chladni(float2 p, float m, float n, float a, float b) {
    float span = abs(a) + abs(b);
    if (span <= 0.0) return 0.0;
    float value = a * cos(n * M_PI_F * p.x) * cos(m * M_PI_F * p.y)
                + b * cos(m * M_PI_F * p.x) * cos(n * M_PI_F * p.y);
    return value / span;
}
static inline float chladni(float2 p, float m, float n) {
    return chladni(p, m, n, 1.0, -1.0);
}

// Gabor noise: sparse convolution with Gabor kernels, a noise whose power
// spectrum is designed rather than inherited. Each impulse of a Poisson field
// carries one Gabor kernel (a Gaussian envelope times a cosine wave), so the
// spectrum is a ring at the principal frequency, as thin as `bandwidth` asks,
// and pinned to one direction when `spread` is small. Coordinates are pixels:
// `wavelength` is the wave period in pixels, `bandwidth` its spectral width as
// a fraction of the frequency (the kernel radius is wavelength / bandwidth),
// `angle` the wave direction (0 oscillates along x, so the stripes stand
// vertical), `spread` how far each kernel's own direction may wander from it
// (pi is every direction, the isotropic field), `impulses` the kernel count
// per kernel area (the quality dial), `phase` slides every wave along its own
// direction (periodic over 2pi), and `seed` picks the field. The kernel is
// filtered for a one-pixel footprint, so a wavelength shrinking toward two
// pixels fades to gray instead of aliasing. Reads about [0, 1] (three
// standard deviations mapped onto the range). Mirrors the CPU `gaborNoise`.
struct OllinGabor {
    float radius;          // kernel radius, which is also the cell size (pixels)
    float density;         // mean impulses per cell
    float a, f, k;         // the filtered kernel: envelope width, frequency, gain
    float norm;            // 1 / (3 sigma) of the unfiltered noise
    float angle, spread, phase;
    uint seed;
};

// The Borosh-Niederreiter multiplicative congruential step; the state stays
// odd, so the sequence never collapses. The draw is the state's top 24 bits,
// which a float holds exactly, so it is always under 1.
static inline float ollin_gabor_uniform(thread uint &x) {
    x *= 3039177861u;
    return float(x >> 8u) * (1.0 / 16777216.0);
}

// One well-mixed seed per cell, made odd for the generator above.
static inline uint ollin_gabor_cell_seed(int i, int j, uint seed) {
    uint h = ((uint(i) + 1073741824u) * 0x9E3779B1u) ^ ((uint(j) + 1073741824u) * 0x85EBCA77u)
           ^ (seed * 0xC2B2AE3Du);
    // A negative coordinate adds a constant of its own. Without them a cell
    // shares its seed with the cell opposite it through the origin whenever
    // its two coordinates end in the same number of zero bits, a third of all
    // cells: negating both negates both products, and two negated products
    // exclusive-or to what the plain ones do.
    h ^= (uint(i >> 31) & 0x6A09E667u) ^ (uint(j >> 31) & 0xBB67AE85u);
    h ^= h >> 16; h *= 0x7FEB352Du; h ^= h >> 15; h *= 0x846CA68Bu; h ^= h >> 16;
    return h | 1u;
}

static inline OllinGabor ollin_gabor_setup(float wavelength, float bandwidth, float angle,
                                           float spread, float impulses, float phase,
                                           uint seed) {
    OllinGabor g;
    float f0 = 1.0 / max(wavelength, 1.0);
    float a0 = clamp(bandwidth, 0.05, 4.0) * f0;
    float n = clamp(impulses, 1.0, 128.0);
    g.radius = 1.0 / a0;
    g.density = n / M_PI_F;
    // The pixel footprint, a Gaussian of sigma 0.5 px, applied in the frequency
    // domain: the product of two Gaussians is a Gaussian, so the filtered kernel
    // is again a Gabor kernel, with a narrower band, a lower frequency, and less
    // gain. Aliasing becomes a fade.
    const float s2 = 0.25;
    float aa = a0 * a0;
    float a1sq = 1.0 / (1.0 / aa + 2.0 * M_PI_F * s2);
    g.a = sqrt(a1sq);
    g.f = f0 / (1.0 + 2.0 * M_PI_F * s2 * aa);
    g.k = (a1sq / aa) * exp(-0.5 * f0 * f0 / (1.0 / (4.0 * M_PI_F * M_PI_F * s2) + aa / (2.0 * M_PI_F)));
    // Variance of the unfiltered noise: impulse density times E[w^2] (1/3 for
    // weights uniform on [-1, 1]) times the kernel's squared integral,
    // (1 + cos(2 phase) exp(-2 pi f0^2 / a0^2)) / (4 a0^2). With the density
    // n / (pi r^2) and r = 1 / a0, the widths cancel. The phase term is how
    // much of the wave's square sits under the blob: nothing at a narrow band,
    // and at a wide one the difference between a crest and a crossing there.
    float variance = n * (1.0 + cos(2.0 * phase) * exp(-2.0 * M_PI_F * f0 * f0 / aa)) / (12.0 * M_PI_F);
    g.norm = 1.0 / (3.0 * sqrt(variance));
    g.angle = angle; g.spread = clamp(spread, 0.0, M_PI_F); g.phase = phase; g.seed = seed;
    return g;
}

// The sum over one cell's impulses; `local` is the point in that cell's own
// unit square (it may lie outside it, up to one cell away).
static inline float ollin_gabor_cell(OllinGabor g, int i, int j, float2 local) {
    uint x = ollin_gabor_cell_seed(i, j, g.seed);
    // Knuth's small-mean Poisson draw for the impulse count, bounded so a
    // freak cell cannot stall the fragment.
    float limit = exp(-g.density);
    float t = ollin_gabor_uniform(x);
    int count = 0;
    while (t > limit && count < 48) { count += 1; t *= ollin_gabor_uniform(x); }
    float sum = 0.0;
    for (int m = 0; m < count; m++) {
        float2 center = float2(ollin_gabor_uniform(x), ollin_gabor_uniform(x));
        float w = ollin_gabor_uniform(x) * 2.0 - 1.0;
        float omega = g.angle + g.spread * (ollin_gabor_uniform(x) * 2.0 - 1.0);
        float2 d = local - center;
        if (dot(d, d) < 1.0) {
            float2 px = d * g.radius;
            float envelope = g.k * exp(-M_PI_F * g.a * g.a * dot(px, px));
            float wave = cos(2.0 * M_PI_F * g.f * (px.x * cos(omega) + px.y * sin(omega)) + g.phase);
            sum += w * envelope * wave;
        }
    }
    return sum;
}

// The noise at pixel `p`, the nine cells around it summed.
static inline float ollin_gabor_sum(OllinGabor g, float2 p) {
    float2 q = p / g.radius;
    float2 cell = floor(q), frac = q - cell;
    int i = int(cell.x), j = int(cell.y);
    float sum = 0.0;
    for (int dj = -1; dj <= 1; dj++) {
        for (int di = -1; di <= 1; di++) {
            sum += ollin_gabor_cell(g, i + di, j + dj, frac - float2(di, dj));
        }
    }
    return sum;
}

static inline float gaborNoise(float2 p, float wavelength, float bandwidth, float angle,
                               float spread, float impulses, float phase, uint seed) {
    OllinGabor g = ollin_gabor_setup(wavelength, bandwidth, angle, spread, impulses, phase, seed);
    return clamp(0.5 + 0.5 * ollin_gabor_sum(g, p) * g.norm, 0.0, 1.0);
}
// The short form: one wave direction with a little wander, 32 impulses, seed 0.
static inline float gaborNoise(float2 p, float wavelength, float bandwidth, float angle,
                               float spread) {
    return gaborNoise(p, wavelength, bandwidth, angle, spread, 32.0, 0.0, 0u);
}
// Isotropic: every direction at once.
static inline float gaborNoise(float2 p, float wavelength, float bandwidth) {
    return gaborNoise(p, wavelength, bandwidth, 0.0, M_PI_F, 32.0, 0.0, 0u);
}
// OLLIN_LIB_END noise

// OLLIN_LIB_BEGIN color
// MARK: - Palettes & perceptual color
//
// A cosine gradient palette (cheap, expressive procedural color) plus the OKLab
// perceptual color space (linear RGB <-> OKLab <-> OKLCH) for even lightness and
// hue interpolation. OKLab math assumes non-negative linear RGB input.

// Linear-light luminance (Rec. 709). A thin public name over `ollin_luma`, which
// the always-spliced part keeps for itself.
static inline float luma(float3 c) { return ollin_luma(c); }

// Cosine gradient palette: col(t) = a + b * cos(2*pi*(c*t + d)).
static inline float3 palette(float t, float3 a, float3 b, float3 c, float3 d) {
    return a + b * cos(6.28318530718 * (c * t + d));
}

static inline float3 linearToOklab(float3 c) {
    float l = 0.4122214708 * c.r + 0.5363325363 * c.g + 0.0514459929 * c.b;
    float m = 0.2119034982 * c.r + 0.6806995451 * c.g + 0.1073969566 * c.b;
    float s = 0.0883024619 * c.r + 0.2817188376 * c.g + 0.6299787005 * c.b;
    float l_ = pow(max(l, 0.0), 1.0 / 3.0);
    float m_ = pow(max(m, 0.0), 1.0 / 3.0);
    float s_ = pow(max(s, 0.0), 1.0 / 3.0);
    return float3(0.2104542553 * l_ + 0.7936177850 * m_ - 0.0040720468 * s_,
                  1.9779984951 * l_ - 2.4285922050 * m_ + 0.4505937099 * s_,
                  0.0259040371 * l_ + 0.7827717662 * m_ - 0.8086757660 * s_);
}
static inline float3 oklabToLinear(float3 lab) {
    float l_ = lab.x + 0.3963377774 * lab.y + 0.2158037573 * lab.z;
    float m_ = lab.x - 0.1055613458 * lab.y - 0.0638541728 * lab.z;
    float s_ = lab.x - 0.0894841775 * lab.y - 1.2914855480 * lab.z;
    float l = l_ * l_ * l_, m = m_ * m_ * m_, s = s_ * s_ * s_;
    return float3(4.0767416621 * l - 3.3077115913 * m + 0.2309699292 * s,
                 -1.2684380046 * l + 2.6097574011 * m - 0.3413193965 * s,
                 -0.0041960863 * l - 0.7034186147 * m + 1.7076147010 * s);
}
static inline float3 oklabToOklch(float3 lab) { return float3(lab.x, length(lab.yz), atan2(lab.z, lab.y)); }
static inline float3 oklchToOklab(float3 lch) { return float3(lch.x, lch.y * cos(lch.z), lch.y * sin(lch.z)); }

// MARK: - Thin-film interference
//
// The color a clear film makes when it lies on a surface: light reflects off the top
// of the film and off the bottom, the second wave travels a little farther, and the
// two meet again out of step. Wavelengths that come back in step add and the ones
// that come back opposed cancel, so the surviving color is made by the geometry
// rather than by any pigment. It is what colors a soap bubble, an oil slick on a
// puddle, the oxide on anodized metal, and the inside of a shell.
//
// Two numbers set it: how thick the film is (in nanometers, because that is the
// scale light itself works at) and how far the light bends going in. The color also
// moves with the angle you look from, because a slanted path through the film is a
// longer one. The eye's own response is what turns that phase difference into a
// color, so the three sensitivity curves are summed in the frequency domain rather
// than by marching over wavelengths, which is what makes this cheap enough to run
// per pixel. The technique is credited in ATTRIBUTION.md.

// Reflectance straight on at the boundary between two indices.
static inline float ollin_film_r0(float inner, float outer) {
    float r = (inner - outer) / (inner + outer);
    return r * r;
}
static inline float3 ollin_film_r0(float3 inner, float outer) {
    float3 r = (inner - outer) / (inner + outer);
    return r * r;
}

// The index a surface must have to reflect `f0` straight on: the inverse of the
// above, which is how a base coat described by its reflectance rejoins the optics.
static inline float3 ollin_film_ior(float3 f0) {
    float3 s = sqrt(clamp(f0, 0.0, 0.9999));
    return (1.0 + s) / max(1.0 - s, 1e-4);
}

// Reflectance away from straight on (the standard cheap approximation).
static inline float ollin_film_fresnel(float f0, float cosTheta) {
    float m = clamp(1.0 - cosTheta, 0.0, 1.0);
    float m2 = m * m;
    return f0 + (1.0 - f0) * (m2 * m2 * m);
}
static inline float3 ollin_film_fresnel3(float3 f0, float cosTheta) {
    float m = clamp(1.0 - cosTheta, 0.0, 1.0);
    float m2 = m * m;
    return f0 + (1.0 - f0) * (m2 * m2 * m);
}

// How much color a given phase difference leaves behind: the eye's three response
// curves, each fitted as a Gaussian and evaluated in the frequency domain, which
// turns an integral over every wavelength into a handful of instructions. `opd` is
// the extra distance the second reflection travels, in nanometers; `shift` is the
// phase each face of the film adds on reflection.
static inline float3 ollin_film_sensitivity(float opd, float3 shift) {
    float phase = 6.28318530718 * opd * 1.0e-9;
    float3 amp   = float3(5.4856e-13, 4.4201e-13, 5.2481e-13);
    float3 center = float3(1.6810e+06, 1.7953e+06, 2.2084e+06);
    float3 width  = float3(4.3278e+09, 9.3046e+09, 6.6121e+09);
    float phase2 = phase * phase;
    float3 xyz = amp * sqrt(6.28318530718 * width)
               * cos(center * phase + shift) * exp(-phase2 * width);
    // The x response has a second, smaller lobe at the blue end.
    xyz.x += 9.7470e-14 * sqrt(6.28318530718 * 4.5282e+09)
           * cos(2.2399e+06 * phase + shift.x) * exp(-4.5282e+09 * phase2);
    xyz /= 1.0685e-7;
    // Straight to linear light, which is the space everything here composites in.
    return float3( 3.2404542 * xyz.x - 1.5371385 * xyz.y - 0.4985314 * xyz.z,
                  -0.9692660 * xyz.x + 1.8760108 * xyz.y + 0.0415560 * xyz.z,
                   0.0556434 * xyz.x - 0.2040259 * xyz.y + 1.0572252 * xyz.z);
}

/// The reflectance of a clear film of `thicknessNm` nanometers and index `filmIor`,
/// lying on a surface that reflects `baseF0` straight on, seen at `cosTheta` (the
/// cosine between the surface normal and the eye). Returns one reflectance per
/// channel, so it drops in wherever a plain Fresnel term would go. At a thickness of
/// zero it returns the plain reflectance of the surface under it.
static inline float3 thinFilm(float cosTheta, float3 baseF0, float filmIor, float thicknessNm) {
    // A film that is not there must not bend the light: fade its index back to the
    // air's over the first fraction of a nanometer so the whole term stays continuous
    // as the thickness runs to zero.
    float eta = mix(1.0, filmIor, smoothstep(0.0, 0.03, thicknessNm));
    // Where the light goes once it enters the film.
    float sinT2sq = (1.0 / (eta * eta)) * (1.0 - cosTheta * cosTheta);
    float cosT2sq = 1.0 - sinT2sq;
    if (cosT2sq < 0.0) return float3(1.0);       // the light never gets in: a mirror
    float cosT2 = sqrt(cosT2sq);

    // The film's own top face.
    float R12 = ollin_film_fresnel(ollin_film_r0(eta, 1.0), cosTheta);
    float T121 = 1.0 - R12;
    // Reflecting off something denser turns the wave over; off something thinner
    // leaves it alone. That half-turn is what makes a very thin film go dark.
    float phi12 = eta < 1.0 ? 3.14159265 : 0.0;
    float phi21 = 3.14159265 - phi12;

    // The face where the film meets the surface under it.
    float3 baseIor = ollin_film_ior(baseF0);
    float3 R23 = ollin_film_fresnel3(ollin_film_r0(baseIor, eta), cosT2);
    float3 phi23 = float3(baseIor.x < eta ? 3.14159265 : 0.0,
                          baseIor.y < eta ? 3.14159265 : 0.0,
                          baseIor.z < eta ? 3.14159265 : 0.0);

    // How much farther the second reflection traveled, and by how much the two faces
    // put it out of step.
    float opd = 2.0 * eta * thicknessNm * cosT2;
    float3 phi = phi21 + phi23;

    // The light that ends up coming back, summed over every trip it can make between
    // the two faces: a part that carries no color (the average over all wavelengths)
    // plus a pair of terms that do, one per round trip.
    float3 R123 = clamp(R12 * R23, 1e-5, 0.9999);
    float3 r123 = sqrt(R123);
    float3 Rs = (T121 * T121) * R23 / (1.0 - R123);
    float3 reflectance = R12 + Rs;
    float3 Cm = Rs - T121;
    for (int m = 1; m <= 2; m++) {
        Cm *= r123;
        reflectance += Cm * (2.0 * ollin_film_sensitivity(float(m) * opd, float(m) * phi));
    }
    // The sum can leave the colors a display can show; hold it at zero rather than
    // letting a negative channel travel into the shading.
    return max(reflectance, 0.0);
}

/// The reflectance `thinFilm` returns, turned back into the straight-on reflectance
/// that would produce it at this angle, so a film can also drive a term that expects
/// an F0 (an image-based or area-light lobe rather than a single ray).
static inline float3 thinFilmF0(float3 filmReflectance, float cosTheta) {
    float m = clamp(1.0 - cosTheta, 0.0, 1.0);
    float m2 = m * m;
    float m5 = clamp(m2 * m2 * m, 0.0, 0.9999);
    return max((filmReflectance - m5) / (1.0 - m5), 0.0);
}
// OLLIN_LIB_END color

// OLLIN_LIB_BEGIN sdf
// MARK: - SDF helpers
//
// The smooth-minimum that melts two signed-distance fields over a radius `k`
// (k -> 0 reduces to a hard min), followed by the 2D primitive distance functions
// (ellipse/box/segment/star/... the catalog the framework's own shapes use, shared
// with user shaders). Distances are in local units; a caller turns them into ~1px
// coverage with fwidth.
static inline float smin(float a, float b, float k) {
    float h = clamp(0.5 + 0.5 * (b - a) / k, 0.0, 1.0);
    return mix(b, a, h) - k * h * (1.0 - h);
}

// MARK: SDF primitives (from the published 2D distance functions, implemented
// from the technique). Distances are in local sketch units; the fragment turns
// them into ~1px anti-aliased coverage with fwidth.

// Approximate ellipse SDF — exact for a circle (ab.x == ab.y).
static float sdEllipse(float2 p, float2 ab) {
    ab = max(ab, float2(1e-4));
    float k1 = length(p / ab);
    float k2 = length(p / (ab * ab));
    return (k2 > 0.0) ? k1 * (k1 - 1.0) / k2 : -min(ab.x, ab.y);
}

// Rounded box of half-extent b and corner radius r.
static float sdRoundBox(float2 p, float2 b, float r) {
    float2 q = abs(p) - b + r;
    return min(max(q.x, q.y), 0.0) + length(max(q, 0.0)) - r;
}

// Rounded box of half-extent b with a radius per corner: r = (top-left,
// top-right, bottom-right, bottom-left) in y-down local space, so the quadrant
// p falls in picks its radius, and the box math is then sdRoundBox's exactly
// (four equal radii give the same distance to the bit).
static float sdRoundedBox(float2 p, float2 b, float4 r) {
    float top = (p.x > 0.0) ? r.y : r.x;
    float bottom = (p.x > 0.0) ? r.z : r.w;
    float rr = (p.y > 0.0) ? bottom : top;
    float2 q = abs(p) - b + rr;
    return min(max(q.x, q.y), 0.0) + length(max(q, 0.0)) - rr;
}

// Oriented box: the rectangle whose centerline runs from `a` to `b` with full
// width (thickness) `th`. `a`/`b` arrive relative to the shape center, so their
// midpoint is the origin. The plane is rotated into the box's own frame (x along
// the centerline, y across it), then it's an axis-aligned box. Exact signed
// distance, negative inside.
static float sdOrientedBox(float2 p, float2 a, float2 b, float th) {
    float2 ba = b - a;
    float l = length(ba);
    float2 d = ba / l;
    float2 q = p - (a + b) * 0.5;
    q = float2(dot(q, d), dot(q, float2(-d.y, d.x)));
    q = abs(q) - float2(l, th) * 0.5;
    return length(max(q, 0.0)) + min(max(q.x, q.y), 0.0);
}

// Distance to the segment a–b; a capsule of radius r is this minus r (round caps).
static float sdSegment(float2 p, float2 a, float2 b) {
    float2 pa = p - a, ba = b - a;
    float h = clamp(dot(pa, ba) / max(dot(ba, ba), 1e-12), 0.0, 1.0);
    return length(pa - ba * h);
}

// Pie (filled wedge) of radius r, symmetric about +Y, opening to a half-aperture
// whose (sin, cos) is `sc`. Negative inside the wedge.
static float sdPie(float2 p, float2 sc, float r) {
    p.x = abs(p.x);
    float l = length(p) - r;
    float m = length(p - sc * clamp(dot(p, sc), 0.0, r));
    return max(l, m * sign(sc.y * p.x - sc.x * p.y));
}

// Thick arc band: a slice of the circle of radius `ra`, half-thickness `rb`,
// symmetric about +Y over a half-aperture `sc` = (sin, cos), with round ends.
static float sdArc(float2 p, float2 sc, float ra, float rb) {
    p.x = abs(p.x);
    return ((sc.y * p.x > sc.x * p.y) ? length(p - sc * ra) : abs(length(p) - ra)) - rb;
}

// Isosceles triangle: apex at the origin, base of half-width q.x centered at
// y = q.y (it opens toward +Y). Symmetric about x = 0. Exact signed distance,
// negative inside. An equilateral triangle is the special case q = (r*√3/2, r*3/2).
static float sdTriangleIsosceles(float2 p, float2 q) {
    p.x = abs(p.x);
    float2 a = p - q * clamp(dot(p, q) / dot(q, q), 0.0, 1.0);
    float2 b = p - q * float2(clamp(p.x / q.x, 0.0, 1.0), 1.0);
    float k = sign(q.y);
    float d = min(dot(a, a), dot(b, b));
    float s = max(k * (p.x * q.y - p.y * q.x), k * (p.y - q.y));
    return sqrt(d) * sign(s);
}

// Regular polygon / star of circumradius `r` with one vertex along +Y. `acs` =
// (cos, sin) of the half-sector angle `an` (= π / point-count); `ecs` = (cos, sin)
// of the edge angle the inner radius sets (a star's "pointiness"; π/2 straightens
// the points into a regular polygon's edges); `an` is that half-sector angle.
// The plane folds into one half-sector, then it's the distance to the single
// tip→valley edge. Exact signed distance, negative inside. The Drawer encodes a
// regular n-gon as the star whose inner radius is the apothem.
static float sdStar(float2 p, float r, float2 acs, float2 ecs, float an) {
    // Fold into the half-sector. GLSL's mod returns 0..2*an; Metal's fmod truncates
    // toward zero, so spell out the floor form to get the same wrap.
    float a = atan2(p.x, p.y);
    float twoAn = 2.0 * an;
    float bn = (a - twoAn * floor(a / twoAn)) - an;
    p = length(p) * float2(cos(bn), abs(sin(bn)));
    p -= r * acs;
    p += ecs * clamp(-dot(p, ecs), 0.0, r * acs.y / ecs.y);
    return length(p) * sign(p.x);
}

static float ndot(float2 a, float2 b) { return a.x * b.x - a.y * b.y; }

// Rhombus (a diamond) with axis half-extents `b`: vertices at (±b.x, 0) and
// (0, ±b.y). Exact signed distance, negative inside.
static float sdRhombus(float2 p, float2 b) {
    p = abs(p);
    float h = clamp(ndot(b - 2.0 * p, b) / dot(b, b), -1.0, 1.0);
    float d = length(p - 0.5 * b * float2(1.0 - h, 1.0 + h));
    return d * sign(p.x * b.y + p.y * b.x - b.x * b.y);
}

// Plus sign (+): a cross of arm half-length `b.x` and arm half-width `b.y`
// (with b.x >= b.y), corner rounding `r`. Reaches ±b.x on both axes.
static float sdCross(float2 p, float2 b, float r) {
    p = abs(p);
    p = (p.y > p.x) ? p.yx : p.xy;
    float2 q = p - b;
    float k = max(q.y, q.x);
    float2 w = (k > 0.0) ? q : float2(b.y - p.x, -k);
    return sign(k) * length(max(w, 0.0)) + r;
}

// Vesica (a pointed lens): the two tips lie on the y-axis at (0, ±a) where
// a = sqrt(r*r - d*d), and the waist half-width is r - d. `r` is the radius of
// the two generating circles, centered at (±d, 0). Exact signed distance,
// negative inside.
static float sdVesica(float2 p, float r, float d) {
    p = abs(p);
    float b = sqrt(r * r - d * d);
    return ((p.y - b) * d > p.x * b)
        ? length(p - float2(0.0, b)) * sign(d)
        : length(p - float2(-d, 0.0)) - r;
}

// Oriented vesica: the pointed lens whose two tips are at `a` and `b`, bulging to
// a waist half-width `w` across the middle. `a`/`b` arrive relative to the shape
// center, so their midpoint is the origin. The plane is rotated into the lens's
// own frame, then it's the canonical vesica. Exact signed distance, negative
// inside.
static float sdOrientedVesica(float2 p, float2 a, float2 b, float w) {
    w = max(w, 1e-4);
    float r = 0.5 * length(b - a);
    float d = 0.5 * (r * r - w * w) / w;
    float2 v = (b - a) / r;
    float2 pc = p - (a + b) * 0.5;
    float2 q = 0.5 * abs(float2(v.y * pc.x - v.x * pc.y, v.x * pc.x + v.y * pc.y));
    float3 h = (r * q.x < d * (q.y - r)) ? float3(0.0, r, 0.0) : float3(-d, 0.0, d + w);
    return length(q - h.xy) - h.z;
}

// Crescent moon: the disk of radius `ra` at the origin with the disk of radius
// `rb` subtracted, the latter centered at (d, 0). Symmetric about the x-axis,
// opening toward +x. Exact signed distance, negative inside.
static float sdMoon(float2 p, float d, float ra, float rb) {
    p.y = abs(p.y);
    float a = (ra * ra - rb * rb + d * d) / (2.0 * d);
    float b = sqrt(max(ra * ra - a * a, 0.0));
    if (d * (p.x * b - p.y * a) > d * d * max(b - p.y, 0.0)) {
        return length(p - float2(a, b));
    }
    return max(length(p) - ra, -(length(p - float2(d, 0.0)) - rb));
}

static float dot2(float2 v) { return dot(v, v); }

// Isosceles trapezoid symmetric about the y-axis, spanning y in [-he, he], with
// half-width r1 at y = -he and r2 at y = +he. Exact signed distance, negative
// inside. r1 == r2 is a rectangle; r2 == 0 is a triangle.
static float sdTrapezoid(float2 p, float r1, float r2, float he) {
    float2 k1 = float2(r2, he);
    float2 k2 = float2(r2 - r1, 2.0 * he);
    p.x = abs(p.x);
    float2 ca = float2(p.x - min(p.x, (p.y < 0.0) ? r1 : r2), abs(p.y) - he);
    float2 cb = p - k1 + k2 * clamp(dot(k1 - p, k2) / dot2(k2), 0.0, 1.0);
    float s = (cb.x < 0.0 && ca.y < 0.0) ? -1.0 : 1.0;
    return s * sqrt(min(dot2(ca), dot2(cb)));
}

// Parallelogram: base half-width `wi`, half-height `he`, top edge sheared `sk`
// along x relative to the bottom. 180°-symmetric about the center. Exact signed
// distance, negative inside.
static float sdParallelogram(float2 p, float wi, float he, float sk) {
    float2 e = float2(sk, he);
    p = (p.y < 0.0) ? -p : p;
    float2 w = p - e; w.x -= clamp(w.x, -wi, wi);
    float2 d = float2(dot(w, w), -w.y);
    float s = p.x * e.y - p.y * e.x;
    p = (s < 0.0) ? -p : p;
    float2 v = p - float2(wi, 0.0);
    v -= e * clamp(dot(v, e) / dot2(e), -1.0, 1.0);
    d = min(d, float2(dot(v, v), wi * he - abs(s)));
    return sqrt(d.x) * sign(-d.y);
}

// Egg: a circle of radius `ra` at the origin tapering to a rounded tip of radius
// `rb` above it (ra >= rb). Native orientation points +y. Exact signed distance,
// negative inside.
static float sdEgg(float2 p, float ra, float rb) {
    const float k = 1.7320508;   // sqrt(3)
    p.x = abs(p.x);
    float r = ra - rb;
    return ((p.y < 0.0)           ? length(float2(p.x, p.y))           - r :
            (k * (p.x + r) < p.y) ? length(float2(p.x, p.y - k * r))       :
                                    length(float2(p.x + r, p.y))       - 2.0 * r) - rb;
}

// Heart fitting the unit box (width ~1.2036, height ~1.0985): the point sits near
// (0, 0), the two lobes peak near y = 1.1. Native orientation points +y (lobes
// up). Signed distance, negative inside (very close to exact near the boundary).
static float sdHeart(float2 p) {
    p.x = abs(p.x);
    if (p.y + p.x > 1.0) {
        return sqrt(dot2(p - float2(0.25, 0.75))) - 0.35355339;   // sqrt(2)/4
    }
    return sqrt(min(dot2(p - float2(0.0, 1.0)),
                    dot2(p - 0.5 * max(p.x + p.y, 0.0)))) * sign(p.x - p.y);
}

// Disk of radius `r` with a straight cut at y = h (-r < h < r): keeps the part
// with y <= h. Exact signed distance, negative inside.
static float sdCutDisk(float2 p, float r, float h) {
    float w = sqrt(r * r - h * h);
    p.x = abs(p.x);
    float s = max((h - r) * p.x * p.x + w * w * (h + r - 2.0 * p.y), h * p.x - w * p.y);
    return (s < 0.0) ? length(p) - r :
           (p.x < w) ? h - p.y :
                       length(p - float2(w, h));
}

// Uneven capsule: the convex hull of a circle of radius `r1` at the origin and a
// circle of radius `r2` at (0, h) — a tapered, round-capped bar along +y. Exact
// signed distance, negative inside. Needs h >= |r1 - r2|.
static float sdUnevenCapsule(float2 p, float r1, float r2, float h) {
    p.x = abs(p.x);
    float b = (r1 - r2) / h;
    float a = sqrt(1.0 - b * b);
    float k = dot(p, float2(-b, a));
    if (k < 0.0)   return length(p) - r1;
    if (k > a * h) return length(p - float2(0.0, h)) - r2;
    return dot(p, float2(a, b)) - r1;
}

// Horseshoe (a thick arc with a gap): a band at mid-radius `r`, half-thickness
// `w.y`, with end caps of tangential half-length `w.x`, opening downward. `c` is
// the (cos, sin) of the half-angle from straight up to where the band starts.
// Exact signed distance, negative inside.
static float sdHorseshoe(float2 p, float2 c, float r, float2 w) {
    p.x = abs(p.x);
    float l = length(p);
    p = float2x2(float2(-c.x, c.y), float2(c.y, c.x)) * p;
    p = float2((p.y > 0.0 || p.x > 0.0) ? p.x : l * sign(-c.x),
               (p.x > 0.0) ? p.y : l);
    p = float2(p.x, abs(p.y - r)) - w;
    return length(max(p, 0.0)) + min(0.0, max(p.x, p.y));
}

// Parabola segment: the region under the parabola through (±wi, 0) peaking at
// (0, he), measured to the curve (the open base is clipped by the caller). The
// sign is negative below the curve. Native orientation peaks toward +y.
static float sdParabolaSegment(float2 pos, float wi, float he) {
    pos.x = abs(pos.x);
    float ik = wi * wi / he;
    float p = ik * (he - pos.y - 0.5 * ik) / 3.0;
    float q = pos.x * ik * ik / 4.0;
    float h = q * q - p * p * p;
    float x;
    if (h > 0.0) { float r = pow(q + sqrt(h), 1.0 / 3.0); x = r + p / r; }
    else         { float r = sqrt(p); x = 2.0 * r * cos(acos(q / (p * r)) / 3.0); }
    x = min(x, wi);
    return length(pos - float2(x, he - x * x / ik)) * sign(ik * (pos.y - he) + pos.x * pos.x);
}

// Rounded X (saltire): two crossed bars of half-width `r` reaching `w` along the
// diagonal, with round ends. Exact signed distance, negative inside.
static float sdRoundedX(float2 p, float w, float r) {
    p = abs(p);
    return length(p - min(p.x + p.y, w) * 0.5) - r;
}

// Blobby cross: a four-armed cross with concave, inward-curving sides, `he`
// setting how pinched the waist is. The tips sit at 1 / (he * sqrt 2) - 1 along
// the axes, or at 1 once that passes 1 (the parabola's end). Signed distance,
// negative inside (very close to exact near the boundary; see the floor below).
static float sdBlobbyCross(float2 pos, float he) {
    float2 a = abs(pos);
    pos = float2(abs(a.x - a.y), 1.0 - a.x - a.y) / sqrt(2.0);
    float p = (he - pos.y - 0.25 / he) / (6.0 * he);
    float q = pos.x / (he * he * 16.0);
    float h = q * q - p * p * p;
    float x;
    if (h > 0.0) { float r = sqrt(h); x = pow(q + r, 1.0 / 3.0) - pow(abs(q - r), 1.0 / 3.0) * sign(r - q); }
    else         { float r = sqrt(p); x = 2.0 * r * cos(acos(q / (p * r)) / 3.0); }
    x = min(x, sqrt(2.0) / 2.0);
    float2 z = float2(x, he * (1.0 - 2.0 * x * x)) - pos;
    float d = length(z) * sign(z.y);
    // Past a tip the closest-point solve clamps to the parabola's end at the
    // diamond's corner (1, 0), so the distance it reports falls toward zero there
    // instead of growing from the tip, and the coverage ramp drew a faint spike from
    // every tip to the quad's edge. The diamond through the four tips holds the whole
    // shape (the sides curve inward), so the distance to it is a floor on the true
    // distance, exact in the wedge past each tip, and never above it inside.
    float tip = min(1.0 / (he * sqrt(2.0)) - 1.0, 1.0);
    return max(d, sdRhombus(a, float2(tip)));
}

// Tunnel / archway: vertical walls and a flat base under a semicircular top of
// radius `wh.x`, the walls `wh.y` tall. Native rounded top toward +y. Exact
// signed distance, negative inside.
static float sdTunnel(float2 p, float2 wh) {
    p.x = abs(p.x); p.y = -p.y;
    float2 q = p - wh;
    float d1 = dot2(float2(max(q.x, 0.0), q.y));
    q.x = (p.y > 0.0) ? q.x : length(p) - wh.x;
    float d2 = dot2(float2(q.x, max(q.y, 0.0)));
    float d = sqrt(min(d1, d2));
    return (max(q.x, q.y) < 0.0) ? -d : d;
}

// Staircase of `n` steps, each `wh.x` wide and `wh.y` tall, rising from the origin
// toward +x/+y. The filled region is the solid under the step profile. Exact
// signed distance, negative inside.
static float sdStairs(float2 p, float2 wh, float n) {
    float2 ba = wh * n;
    float d = min(dot2(p - float2(clamp(p.x, 0.0, ba.x), 0.0)),
                  dot2(p - float2(ba.x, clamp(p.y, 0.0, ba.y))));
    float s = sign(max(-p.y, p.x - ba.x));
    float dia = length(wh);
    p = float2x2(float2(wh.x, -wh.y), float2(wh.y, wh.x)) * p / dia;
    float id = clamp(round(p.x / dia), 0.0, n - 1.0);
    p.x = p.x - id * dia;
    p = float2x2(float2(wh.x, wh.y), float2(-wh.y, wh.x)) * p / dia;
    float hh = wh.y / 2.0;
    p.y -= hh;
    if (p.y > hh * sign(p.x)) s = 1.0;
    p = (id < 0.5 || p.x > 0.0) ? p : -p;
    d = min(d, dot2(p - float2(0.0, clamp(p.y, -hh, hh))));
    d = min(d, dot2(p - float2(clamp(p.x, 0.0, wh.x), hh)));
    return sqrt(d) * s;
}

// The iconic hand-drawn "S", fit to roughly the unit box (180°-symmetric). Signed
// distance, negative inside.
static float sdCoolS(float2 p) {
    float six = (p.y < 0.0) ? -p.x : p.x;
    p.x = abs(p.x);
    p.y = abs(p.y) - 0.2;
    float rex = p.x - min(round(p.x / 0.4), 0.4);
    float aby = abs(p.y - 0.2) - 0.6;
    float d = dot2(float2(six, -p.y) - clamp(0.5 * (six - p.y), 0.0, 0.2));
    d = min(d, dot2(float2(p.x, -aby) - clamp(0.5 * (p.x - aby), 0.0, 0.4)));
    d = min(d, dot2(float2(rex, p.y - clamp(p.y, 0.0, 0.4))));
    float s = 2.0 * p.x + aby + abs(aby + 0.4) - 0.4;
    return sqrt(d) * sign(s);
}

// General triangle through three arbitrary corners `a`, `b`, `c` (any winding).
// Exact signed distance, negative inside.
static float sdTriangle(float2 p, float2 a, float2 b, float2 c) {
    float2 e0 = b - a, e1 = c - b, e2 = a - c;
    float2 v0 = p - a, v1 = p - b, v2 = p - c;
    float2 pq0 = v0 - e0 * clamp(dot(v0, e0) / dot(e0, e0), 0.0, 1.0);
    float2 pq1 = v1 - e1 * clamp(dot(v1, e1) / dot(e1, e1), 0.0, 1.0);
    float2 pq2 = v2 - e2 * clamp(dot(v2, e2) / dot(e2, e2), 0.0, 1.0);
    float s = sign(e0.x * e2.y - e0.y * e2.x);
    float2 d = min(min(float2(dot(pq0, pq0), s * (v0.x * e0.y - v0.y * e0.x)),
                       float2(dot(pq1, pq1), s * (v1.x * e1.y - v1.y * e1.x))),
                       float2(dot(pq2, pq2), s * (v2.x * e2.y - v2.y * e2.x)));
    return -sqrt(d.x) * sign(d.y);
}

// Unsigned distance to the quadratic Bézier curve with control points A, B, C
// (B is the off-curve handle). The cubic that locates the nearest parameter has
// one or three real roots; both branches are handled. Stroked by thresholding
// this distance against the half-width (round caps fall out of the unsigned
// form). `outT` returns the curve parameter of the nearest point — the
// along-path coordinate a gradient stroke samples.
static float sdBezier(float2 pos, float2 A, float2 B, float2 C, thread float &outT) {
    float2 a = B - A;
    float2 b = A - 2.0 * B + C;
    float2 c = a * 2.0;
    float2 d = A - pos;
    // Collinear control points collapse `b` to zero (the curve is a straight
    // line); fall back to the segment A–C so 1/dot(b,b) can't blow up to NaN.
    if (dot(b, b) < 1e-4) {
        float2 pa = pos - A, ba = C - A;
        float h = clamp(dot(pa, ba) / max(dot(ba, ba), 1e-12), 0.0, 1.0);
        outT = h;
        return length(pa - ba * h);
    }
    float kk = 1.0 / dot(b, b);
    float kx = kk * dot(a, b);
    float ky = kk * (2.0 * dot(a, a) + dot(d, b)) / 3.0;
    float kz = kk * dot(d, a);
    float res = 0.0;
    float p = ky - kx * kx;
    float q = kx * (2.0 * kx * kx - 3.0 * ky) + kz;
    float h = q * q + 4.0 * p * p * p;
    if (h >= 0.0) {
        h = sqrt(h);
        float2 x = (float2(h, -h) - q) / 2.0;
        float2 uv = sign(x) * pow(abs(x), float2(1.0 / 3.0));
        float t = clamp(uv.x + uv.y - kx, 0.0, 1.0);
        res = dot2(d + (c + b * t) * t);
        outT = t;
    } else {
        float z = sqrt(-p);
        float v = acos(q / (p * z * 2.0)) / 3.0;
        float m = cos(v);
        float n = sin(v) * 1.7320508;
        float3 t = clamp(float3(m + m, -n - m, n - m) * z - kx, 0.0, 1.0);
        float resX = dot2(d + (c + b * t.x) * t.x);
        float resY = dot2(d + (c + b * t.y) * t.y);
        res = min(resX, resY);
        outT = (resX <= resY) ? t.x : t.y;
    }
    return sqrt(res);
}
// OLLIN_LIB_END sdf

// OLLIN_LIB_BEGIN domain
// MARK: - Domain operators
//
// Transforms of the point a field is evaluated at: rotation, repetition,
// mirroring, polar folding. The tiling ones return the cell/side index and mutate
// the point in place, so a shape evaluated at the transformed point repeats
// without re-evaluating per copy; rotation takes a point and hands back another.

// Rotate a 2D coordinate by `a` radians. A thin public name over `ollin_rot2`,
// which the always-spliced part keeps for itself.
static inline float2 rotate2D(float2 p, float a) { return ollin_rot2(p, a); }

// Repeat one axis with period `s`, centered cells. Returns the cell index.
static inline float pmod(thread float &p, float s) {
    float halfS = 0.5 * s;
    float c = floor((p + halfS) / s);
    p = fmod(p + halfS, s);
    if (p < 0.0) p += s;
    p -= halfS;
    return c;
}
// Repeat both axes with per-axis period `s`, centered cells. Returns the cell.
static inline float2 pmod2(thread float2 &p, float2 s) {
    float2 c = floor((p + 0.5 * s) / s);
    p = fmod(p + 0.5 * s, s);
    p = select(p, p + s, p < 0.0);
    p -= 0.5 * s;
    return c;
}
// Mirror across the plane at distance `d` from the origin along an axis.
// Returns the original side (+1 / -1).
static inline float mirror(thread float &p, float d) {
    float s = sign(p);
    p = abs(p) - d;
    return s;
}
// Fold space into `n` wedges around the origin (polar/radial repeat). Returns
// the wedge index.
static inline float pmodPolar(thread float2 &p, float n) {
    float angle = 6.28318530718 / n;
    float a = atan2(p.y, p.x) + angle * 0.5;
    float r = length(p);
    float c = floor(a / angle);
    a = fmod(a, angle);
    if (a < 0.0) a += angle;
    a -= angle * 0.5;
    p = float2(cos(a), sin(a)) * r;
    return c;
}
// OLLIN_LIB_END domain

// OLLIN_LIB_BEGIN complex
// MARK: - Complex numbers
//
// A float2 read as a complex number: x the real part, y the imaginary part, so
// a point of the plane is a number, and the arithmetic below is what a plain
// `*` cannot do (multiplying adds the angles). The names follow C's own complex
// library (cabs, carg, cexp, clog, cpow, csqrt, csin, ccos), with cmul and cdiv
// for the two operators C never had to name. Every multi-valued function takes
// the principal branch, the argument in (-pi, pi], so the seam along the
// negative real axis is real and shown. The transcendentals clamp their
// exponent so a far-out pixel saturates instead of returning an infinity that
// atan2 cannot take a direction from. Each mirrors the CPU `Complex` value of
// the same meaning, so a curve worked out in draw() lands on the pixels a
// shader paints.

static inline float2 cmul(float2 a, float2 b) {
    return float2(a.x * b.x - a.y * b.y, a.x * b.y + a.y * b.x);
}
static inline float2 cdiv(float2 a, float2 b) {
    float d = max(dot(b, b), 1e-24);
    return float2(a.x * b.x + a.y * b.y, a.y * b.x - a.x * b.y) / d;
}
static inline float2 conj(float2 z) { return float2(z.x, -z.y); }
static inline float2 cinv(float2 z) { return conj(z) / max(dot(z, z), 1e-24); }
static inline float cabs(float2 z) { return length(z); }
static inline float carg(float2 z) { return atan2(z.y, z.x); }
// The number at distance r from the origin, turned `angle` radians.
static inline float2 cpolar(float r, float angle) { return r * float2(cos(angle), sin(angle)); }
static inline float2 cexp(float2 z) {
    return exp(clamp(z.x, -60.0, 60.0)) * float2(cos(z.y), sin(z.y));
}
static inline float2 clog(float2 z) {
    return float2(log(max(length(z), 1e-24)), atan2(z.y, z.x));
}
// z^n by polar form: a whole n winds cleanly, a fraction shows the seam.
static inline float2 cpow(float2 z, float n) {
    float r = length(z);
    if (r < 1e-24) { return float2(0.0); }
    float a = atan2(z.y, z.x);
    return pow(r, n) * float2(cos(n * a), sin(n * a));
}
// z^w as exp(w log z); zero to any power is zero.
static inline float2 cpow(float2 z, float2 w) {
    if (dot(z, z) < 1e-48) { return float2(0.0); }
    return cexp(cmul(w, clog(z)));
}
static inline float2 csqrt(float2 z) { return cpow(z, 0.5); }
static inline float2 csin(float2 z) {
    float y = clamp(z.y, -60.0, 60.0);
    return float2(sin(z.x) * cosh(y), cos(z.x) * sinh(y));
}
static inline float2 ccos(float2 z) {
    float y = clamp(z.y, -60.0, 60.0);
    return float2(cos(z.x) * cosh(y), -sin(z.x) * sinh(y));
}
static inline float2 ctan(float2 z) { return cdiv(csin(z), ccos(z)); }
static inline float2 csinh(float2 z) {
    float x = clamp(z.x, -60.0, 60.0);
    return float2(sinh(x) * cos(z.y), cosh(x) * sin(z.y));
}
static inline float2 ccosh(float2 z) {
    float x = clamp(z.x, -60.0, 60.0);
    return float2(cosh(x) * cos(z.y), sinh(x) * sin(z.y));
}
static inline float2 ctanh(float2 z) { return cdiv(csinh(z), ccosh(z)); }

// The plane under a shader's uv: `center` in the middle, `span` units across
// the shorter side, the imaginary axis UP. A uv's y runs down the canvas, so it
// is negated once here, and everything downstream (a zero you place, a circle
// you draw over the layer from draw()) reads as mathematics writes it. The
// built-in complex-plane generators (escape time, the orbit trap, domain
// coloring, Newton's basins) frame their plane the same way, with span =
// 3 / zoom, and ComplexPlane is the same framing as a value on the CPU.
static inline float2 complexPlane(float2 uv, float2 resolution, float2 center, float span) {
    float aspect = resolution.x / max(resolution.y, 1.0);
    float2 q = (uv - 0.5) * float2(aspect, 1.0) / min(aspect, 1.0) * span;
    return float2(q.x, -q.y) + center;
}

// Domain coloring of a value: the direction it points picks a hue off a
// perceptual wheel (OKLCH at one lightness, so no hue reads brighter than
// another), and `shading` adds what a hue cannot say. 0 is the plain phase
// portrait; 1 rules the size, a band from dark to light between one doubling
// of |f| and the next; 2 rules the direction as well, twelve sectors to the
// turn, so away from the zeros and poles the two rulings cross in the little
// squares that make "conformal" visible. `strength` (0...1) is how dark the
// rulings go. Returns straight sRGB, ready to return from shade().
static inline float3 domainColor(float2 f, int shading, float strength) {
    float turn = atan2(f.y, f.x) * 0.15915494;      // arg / 2 pi, in turns
    float3 lab = oklchToOklab(float3(0.74, 0.16, turn * 6.28318530718));
    float3 color = clamp(oklabToLinear(lab), 0.0, 1.0);
    if (shading > 0) {
        float ruling = 0.55 + 0.45 * fract(log2(max(length(f), 1e-24)));
        if (shading > 1) { ruling *= 0.6 + 0.4 * fract(turn * 12.0); }
        color *= mix(1.0, ruling, clamp(strength, 0.0, 1.0));
    }
    return linearToSrgb(color);
}
static inline float3 domainColor(float2 f) { return domainColor(f, 0, 0.0); }
// OLLIN_LIB_END complex

// OLLIN_LIB_BEGIN visual
// MARK: - Visual-chain operations
//
// The per-pixel sources, coordinate warps, color adjustments, and two-input
// blends behind the fluent `Visual` chains, callable from any shader. Colors
// are straight (non-premultiplied) sRGB, matching the user-shader contract.
// Ops that would distort on a non-square canvas take an `aspect`
// (width / height) and correct around it, so shapes stay round, rotation stays
// angle-true, and pattern cells stay square at any canvas size.

// One channel from a float3 seed, in [0, 1).
static inline float ollin_vis_hash13(float3 p3) {
    p3 = fract(p3 * 0.1031);
    p3 += dot(p3, p3.zyx + 31.32);
    return fract((p3.x + p3.y) * p3.z);
}

// 3D value noise (trilinear hash interpolation), for fields that evolve in time.
static inline float ollin_vis_vnoise3(float3 p) {
    float3 i = floor(p), f = fract(p);
    float3 u = f * f * (3.0 - 2.0 * f);
    float n000 = ollin_vis_hash13(i);
    float n100 = ollin_vis_hash13(i + float3(1, 0, 0));
    float n010 = ollin_vis_hash13(i + float3(0, 1, 0));
    float n110 = ollin_vis_hash13(i + float3(1, 1, 0));
    float n001 = ollin_vis_hash13(i + float3(0, 0, 1));
    float n101 = ollin_vis_hash13(i + float3(1, 0, 1));
    float n011 = ollin_vis_hash13(i + float3(0, 1, 1));
    float n111 = ollin_vis_hash13(i + float3(1, 1, 1));
    float x00 = mix(n000, n100, u.x), x10 = mix(n010, n110, u.x);
    float x01 = mix(n001, n101, u.x), x11 = mix(n011, n111, u.x);
    return mix(mix(x00, x10, u.y), mix(x01, x11, u.y), u.z);
}

// RGB <-> HSV, the standard hexcone conversions (all components 0…1, hue wraps).
static inline float3 ollin_vis_rgb2hsv(float3 c) {
    float mx = max(c.r, max(c.g, c.b));
    float mn = min(c.r, min(c.g, c.b));
    float d = mx - mn;
    float h = 0.0;
    if (d > 1e-6) {
        if (mx == c.r)      h = (c.g - c.b) / d + (c.g < c.b ? 6.0 : 0.0);
        else if (mx == c.g) h = (c.b - c.r) / d + 2.0;
        else                h = (c.r - c.g) / d + 4.0;
        h *= 1.0 / 6.0;
    }
    float s = mx > 1e-6 ? d / mx : 0.0;
    return float3(h, s, mx);
}
static inline float3 ollin_vis_hsv2rgb(float3 c) {
    float h = fract(c.x) * 6.0;
    float i = floor(h);
    float f = h - i;
    float p = c.z * (1.0 - c.y);
    float q = c.z * (1.0 - c.y * f);
    float t = c.z * (1.0 - c.y * (1.0 - f));
    if (i < 1.0) return float3(c.z, t, p);
    if (i < 2.0) return float3(q, c.z, p);
    if (i < 3.0) return float3(p, c.z, t);
    if (i < 4.0) return float3(p, q, c.z);
    if (i < 5.0) return float3(t, p, c.z);
    return float3(c.z, p, q);
}

// MARK: Visual sources

// Sine-band oscillator: `frequency` waves across the field, drifting with time
// at `speed` (in wave-phases per second); `colorShift` phase-offsets the green
// and blue channels for a chromatic fringe.
static inline float4 ollin_vis_osc(float2 st, float frequency, float speed,
                                   float colorShift, float time, float aspect) {
    float phase = st.x * aspect * frequency + time * speed;
    float r = 0.5 + 0.5 * sin(phase);
    float g = 0.5 + 0.5 * sin(phase + colorShift * 2.0);
    float b = 0.5 + 0.5 * sin(phase + colorShift * 4.0);
    return float4(r, g, b, 1.0);
}

// Evolving value-noise field, `scale` features across the field, drifting
// through a third noise axis at `speed`. Signed (-1…1 per channel), so a
// displacement driven by it wobbles about zero instead of drifting one way.
static inline float4 ollin_vis_noise(float2 st, float scale, float speed,
                                     float time, float aspect) {
    float v = ollin_vis_vnoise3(float3(float2(st.x * aspect, st.y) * scale, time * speed));
    v = v * 2.0 - 1.0;
    return float4(v, v, v, 1.0);
}

// Animated cellular shading: jittered lattice points wander in time; brightness
// is each cell's hash id, darkened toward the cell border by `blending`.
static inline float4 ollin_vis_voronoi(float2 st, float scale, float speed,
                                       float blending, float time, float aspect) {
    float2 p = float2(st.x * aspect, st.y) * scale;
    float2 i = floor(p), f = fract(p);
    float best = 8.0;
    float id = 0.0;
    for (int y = -1; y <= 1; ++y) {
        for (int x = -1; x <= 1; ++x) {
            float2 g = float2(x, y);
            float2 o = hash22(i + g);
            o = 0.5 + 0.4 * sin(time * speed * 6.2831853 + o * 6.2831853);
            float2 d = g + o - f;
            float dist = dot(d, d);
            if (dist < best) { best = dist; id = hash12(i + g); }
        }
    }
    float v = id * max(1.0 - blending * sqrt(best), 0.0);
    return float4(v, v, v, 1.0);
}

// A soft-edged regular polygon, centered in the field, one vertex up: the polar
// distance to an n-gon edge against `radius`, with a `smoothing`-wide edge.
// White inside, transparent outside (alpha carries the shape).
static inline float4 ollin_vis_shape(float2 st, float sides, float radius,
                                     float smoothing, float aspect) {
    float2 p = st - 0.5;
    p.x *= aspect;
    float a = atan2(p.x, -p.y);   // 0 at the up axis, so a vertex points up
    float seg = 6.2831853 / max(sides, 2.0);
    float d = cos(floor(0.5 + a / seg) * seg - a) * length(p);
    float v = 1.0 - smoothstep(radius - smoothing, radius + smoothing, d);
    return float4(v, v, v, v);
}

// The unit-coordinate gradient: red = x, green = y, blue breathes with time.
static inline float4 ollin_vis_gradient(float2 st, float speed, float time) {
    return float4(st.x, st.y, 0.5 + 0.5 * sin(time * speed), 1.0);
}

// MARK: Visual coordinate warps (each rewrites the sampling coordinate)

// Rotate the field about `center`, aspect-true (a rotated image doesn't shear).
static inline float2 ollin_vis_rotate(float2 st, float2 center, float angle, float aspect) {
    float2 p = st - center;
    p.x *= aspect;
    p = ollin_rot2(p, angle);
    p.x /= aspect;
    return p + center;
}

// Zoom the field about `center` by `amount` (bigger = closer in), with per-axis
// multipliers. A zero axis is nudged off zero rather than dividing by it.
static inline float2 ollin_vis_scale(float2 st, float2 center, float amount, float2 axis) {
    float2 s = amount * axis;
    s = select(s, float2(1e-4), abs(s) < float2(1e-4));
    return (st - center) / s + center;
}

// Snap the field to an `x` by `y` grid of cells, sampling cell centers.
static inline float2 ollin_vis_pixelate(float2 st, float2 cells) {
    cells = max(cells, 1.0);
    return (floor(st * cells) + 0.5) / cells;
}

// Tile the field `reps` times per axis; `offset` shifts alternate rows/columns
// by that fraction of a tile (a brick stagger).
static inline float2 ollin_vis_repeat(float2 st, float2 reps, float2 offset) {
    float2 p = st * max(reps, float2(1e-4));
    float2 cell = floor(p);
    p.x += fmod(abs(cell.y), 2.0) * offset.x;
    p.y += fmod(abs(cell.x), 2.0) * offset.y;
    return fract(p);
}

// Fold the field into `sides` mirrored wedges about the center (kaleidoscope),
// optionally pushing the radius by `radiusShift`.
static inline float2 ollin_vis_kaleid(float2 st, float2 center, float sides,
                                      float radiusShift, float aspect) {
    float2 p = st - center;
    p.x *= aspect;
    float r = max(length(p) + radiusShift, 0.0);
    float seg = 6.2831853 / max(sides, 1.0);
    float a = atan2(p.y, p.x);
    a = fmod(a, seg);
    if (a < 0.0) a += seg;
    a = abs(a - seg * 0.5);
    p = float2(cos(a), sin(a)) * r;
    p.x /= aspect;
    return p + center;
}

// Scroll (translate) the field by `offset`, drifting at `speed` per second,
// wrapping at the edges.
static inline float2 ollin_vis_scroll(float2 st, float2 offset, float2 speed, float time) {
    return fract(st + offset + speed * time);
}

// MARK: Visual color adjustments

static inline float4 ollin_vis_brightness(float4 c, float amount) {
    return float4(c.rgb + amount, c.a);
}
static inline float4 ollin_vis_contrast(float4 c, float amount) {
    return float4((c.rgb - 0.5) * amount + 0.5, c.a);
}
static inline float4 ollin_vis_saturate(float4 c, float amount) {
    return float4(mix(float3(ollin_luma(c.rgb)), c.rgb, amount), c.a);
}
static inline float4 ollin_vis_invert(float4 c, float amount) {
    return float4(mix(c.rgb, 1.0 - c.rgb, amount), c.a);
}
// Quantize into `bins` levels in a gamma-lifted space (gamma < 1 biases the
// levels toward the darks).
static inline float4 ollin_vis_posterize(float4 c, float bins, float gamma) {
    float3 g = pow(max(c.rgb, 0.0), float3(max(gamma, 1e-4)));
    g = floor(g * max(bins, 1.0)) / max(bins, 1.0);
    return float4(pow(g, float3(1.0 / max(gamma, 1e-4))), c.a);
}
// Grayscale hard split about `threshold`, with a `tolerance`-wide soft edge.
static inline float4 ollin_vis_threshold(float4 c, float threshold, float tolerance) {
    float v = smoothstep(threshold - tolerance, threshold + tolerance, ollin_luma(c.rgb));
    return float4(v, v, v, c.a);
}
// Luma key: keep brightness above `threshold` (soft edge `tolerance`), keying
// rgb *and* alpha so the dark side turns transparent.
static inline float4 ollin_vis_luma(float4 c, float threshold, float tolerance) {
    float k = smoothstep(threshold - tolerance, threshold + tolerance, ollin_luma(c.rgb));
    return float4(c.rgb * k, c.a * k);
}
// Rotate the hue by `amount` (a fraction of the wheel, so 0.5 is opposite).
static inline float4 ollin_vis_hueShift(float4 c, float amount) {
    float3 hsv = ollin_vis_rgb2hsv(c.rgb);
    hsv.x = fract(hsv.x + amount);
    return float4(ollin_vis_hsv2rgb(hsv), c.a);
}
// Cycle hue, saturation, and value together by `amount`, wrapping: feed it a
// growing input (time) for the endless color crawl.
static inline float4 ollin_vis_colorCycle(float4 c, float amount) {
    float3 hsv = fract(ollin_vis_rgb2hsv(c.rgb) + amount);
    return float4(ollin_vis_hsv2rgb(hsv), c.a);
}
static inline float4 ollin_vis_tint(float4 c, float4 tint) {
    return float4(c.rgb * tint.rgb, c.a * tint.a);
}
// Broadcast one channel as grayscale: `sel` 0 = r, 1 = g, 2 = b, 3 = a,
// 4 = luminance. The adapter that turns a color into a modulation signal.
static inline float4 ollin_vis_channel(float4 c, int sel, float scale, float offset) {
    float v = sel == 0 ? c.r : sel == 1 ? c.g : sel == 2 ? c.b
            : sel == 3 ? c.a : ollin_luma(c.rgb);
    v = v * scale + offset;
    return float4(v, v, v, 1.0);
}

// MARK: Visual blends (two inputs, straight sRGB)

// Alpha-over: `b` over `a` by b's alpha.
static inline float4 ollin_vis_over(float4 a, float4 b) {
    return float4(mix(a.rgb, b.rgb, b.a), clamp(a.a + b.a * (1.0 - a.a), 0.0, 1.0));
}
// Combine by a blend selector (0 over, 1 add, 2 subtract, 3 multiply, 4 screen,
// 5 lightest, 6 darkest), then mix the result against the base by `amount`.
static inline float4 ollin_vis_blend(float4 a, float4 b, int mode, float amount) {
    float4 r = a;
    switch (mode) {
        case 0: r = ollin_vis_over(a, b); break;
        case 1: r = float4(a.rgb + b.rgb, max(a.a, b.a)); break;
        case 2: r = float4(a.rgb - b.rgb, max(a.a, b.a)); break;
        case 3: r = float4(a.rgb * b.rgb, a.a * b.a); break;
        case 4: r = float4(1.0 - (1.0 - a.rgb) * (1.0 - b.rgb), max(a.a, b.a)); break;
        case 5: r = float4(max(a.rgb, b.rgb), max(a.a, b.a)); break;
        case 6: r = float4(min(a.rgb, b.rgb), max(a.a, b.a)); break;
    }
    return mix(a, r, amount);
}
static inline float4 ollin_vis_difference(float4 a, float4 b) {
    return float4(abs(a.rgb - b.rgb), max(a.a, b.a));
}
// Keep the base where `b` reads bright and opaque, fading it out elsewhere.
static inline float4 ollin_vis_mask(float4 a, float4 b) {
    float k = ollin_luma(b.rgb) * b.a;
    return float4(a.rgb * k, a.a * k);
}
// OLLIN_LIB_END visual

// MARK: - The sketch's camera (compute-only)
//
// Project a world point through a `Camera3D` a sketch packed into its params
// (`ComputeParams.append(camera:aspect:)`, which writes an `OllinCameraMatrices`).
// Returns the canvas position in points (top-left origin, y down) in xy, the
// view-space depth along the camera's axis in z (positive in front of the camera,
// the distance a focal plane is measured against), and in w the clip-space w, so a
// point behind the camera or on its plane reads w <= 0 and should be skipped.
// `resolution` is the canvas size in points (`u.resolution`). Unmarked (outside
// any `OLLIN_LIB_BEGIN` module) so it always splices into a compute kernel.
static inline float4 ollin_project(constant OllinCameraMatrices &camera, float3 world,
                                   float2 resolution) {
    float4 eye = camera.view * float4(world, 1.0);
    float4 clip = camera.projection * eye;
    if (clip.w <= 0.0) { return float4(0.0, 0.0, -eye.z, clip.w); }
    float2 ndc = clip.xy / clip.w;
    return float4((ndc.x + 1.0) * 0.5 * resolution.x,
                  (1.0 - ndc.y) * 0.5 * resolution.y,
                  -eye.z, clip.w);
}

// The same projection from a camera-space point (one already taken through
// `camera.view`, moved there by a lens's scatter, say): canvas xy, depth, clip w.
static inline float4 ollin_project_eye(constant OllinCameraMatrices &camera, float3 eye,
                                       float2 resolution) {
    float4 clip = camera.projection * float4(eye, 1.0);
    if (clip.w <= 0.0) { return float4(0.0, 0.0, -eye.z, clip.w); }
    float2 ndc = clip.xy / clip.w;
    return float4((ndc.x + 1.0) * 0.5 * resolution.x,
                  (1.0 - ndc.y) * 0.5 * resolution.y,
                  -eye.z, clip.w);
}

// MARK: - Spatial-hash neighbor search (compute-only)
//
// The GPU uniform-grid fixed-radius neighbor search built by `SpatialHash` and
// queried by the particle-interaction sims. These are unmarked (outside any
// `OLLIN_LIB_BEGIN` module) so they always splice into a compute kernel and never
// bloat a user fragment shader's requested subset. The domain is toroidal and the
// cell edge equals the query radius, so a position's neighbors within the radius
// all live in its cell's wrapped 3x3 block. `OllinSpatialGrid` is defined in the
// spliced shared header.

// Wrapped integer cell coordinate of a world position (positive modulo, so any
// position maps in range and the grid's edges join).
static inline int2 ollin_grid_coord(float2 pos, OllinSpatialGrid g) {
    int cx = int(floor((pos.x - g.origin.x) / g.cell.x));
    int cy = int(floor((pos.y - g.origin.y) / g.cell.y));
    cx = ((cx % int(g.gridW)) + int(g.gridW)) % int(g.gridW);
    cy = ((cy % int(g.gridH)) + int(g.gridH)) % int(g.gridH);
    return int2(cx, cy);
}

// Flat cell index (row-major) of a world position: the counting-sort bin.
static inline uint ollin_grid_cell(float2 pos, OllinSpatialGrid g) {
    int2 c = ollin_grid_coord(pos, g);
    return uint(c.y) * g.gridW + uint(c.x);
}

// Minimum-image displacement on the torus: the shortest `to - from` accounting for
// the wrap, so distances near the edges are correct.
static inline float2 ollin_torus_delta(float2 from, float2 to, float2 worldSize) {
    float2 d = to - from;
    return d - worldSize * round(d / worldSize);
}

// Iterate the neighbors of `POS` (the counting-sort's 3x3 wrapped cell block).
// Pairs with OLLIN_END_NEIGHBORS; inside, `J` is each neighbor particle's index.
// GRID is an `OllinSpatialGrid`; SORTED/START/COUNT are the `device const uint*`
// the build produced (sorted indices, per-cell start offset, per-cell count).
#define OLLIN_FOR_NEIGHBORS(POS, GRID, SORTED, START, COUNT, J) \
    { int2 _oc = ollin_grid_coord((POS), (GRID)); \
      for (int _dy = -1; _dy <= 1; ++_dy) { \
        int _cy = (((_oc.y + _dy) % int((GRID).gridH)) + int((GRID).gridH)) % int((GRID).gridH); \
        for (int _dx = -1; _dx <= 1; ++_dx) { \
          int _cx = (((_oc.x + _dx) % int((GRID).gridW)) + int((GRID).gridW)) % int((GRID).gridW); \
          uint _cell = uint(_cy) * (GRID).gridW + uint(_cx); \
          uint _beg = (START)[_cell]; uint _end = _beg + (COUNT)[_cell]; \
          for (uint _k = _beg; _k < _end; ++_k) { \
            uint J = (SORTED)[_k];
#define OLLIN_END_NEIGHBORS }}}}

// MARK: - Chaotic systems (compute-only)
//
// The classic strange attractors as velocity fields, and the classic iterated maps
// as rules, implemented from their published equations (the same ones the CPU
// `StrangeAttractor` / `ChaoticMap` integrate, so the two sides agree step for
// step). Unmarked (outside any `OLLIN_LIB_BEGIN` module) like the neighbor search
// above, so they always splice into a compute kernel.
//
// A *flow* returns the derivative (dx, dy, dz)/dt at a phase-space point; advance
// it with `OLLIN_RK4_STEP`. A *map* returns the next point outright, so there is
// nothing to integrate: iterate it.

// Lorenz: two lobes the orbit weaves between, the butterfly.
static inline float3 ollin_lorenz(float3 p, float sigma, float rho, float beta) {
    return float3(sigma * (p.y - p.x),
                  p.x * (rho - p.z) - p.y,
                  p.x * p.y - beta * p.z);
}

// Rossler: one spiral stretching outward on a sheet, then folding back.
static inline float3 ollin_rossler(float3 p, float a, float b, float c) {
    return float3(-(p.y + p.z),
                  p.x + a * p.y,
                  b + p.z * (p.x - c));
}

// Aizawa: an orbit wrapping a torus while drilling through its axis.
static inline float3 ollin_aizawa(float3 p, float a, float b, float c, float d, float e, float f) {
    float x = p.x, y = p.y, z = p.z;
    return float3((z - b) * x - d * y,
                  d * x + (z - b) * y,
                  c + a * z - (z * z * z) / 3.0 - (x * x + y * y) * (1.0 + e * z) + f * z * x * x * x);
}

// Thomas: a looping, almost knotted lattice walk, symmetric across all three axes.
static inline float3 ollin_thomas(float3 p, float b) {
    return float3(sin(p.y) - b * p.x,
                  sin(p.z) - b * p.y,
                  sin(p.x) - b * p.z);
}

// Halvorsen: three intertwined scrolls, cyclically symmetric.
static inline float3 ollin_halvorsen(float3 p, float a) {
    float x = p.x, y = p.y, z = p.z;
    return float3(-a * x - 4.0 * y - 4.0 * z - y * y,
                  -a * y - 4.0 * z - 4.0 * x - z * z,
                  -a * z - 4.0 * x - 4.0 * y - x * x);
}

// Dadras: a four-winged shape with a central twist.
static inline float3 ollin_dadras(float3 p, float a, float b, float c, float d, float e) {
    return float3(p.y - a * p.x + b * p.y * p.z,
                  c * p.y - p.x * p.z + p.z,
                  d * p.x * p.y - e * p.z);
}

// Chen: a double scroll, a more tightly wound relative of Lorenz.
static inline float3 ollin_chen(float3 p, float alpha, float beta, float delta) {
    return float3(alpha * p.x - p.y * p.z,
                  beta * p.y + p.x * p.z,
                  delta * p.z + p.x * p.y / 3.0);
}

// Wang-Sun: four lobes meeting at the center.
static inline float3 ollin_four_wing(float3 p, float a, float b, float c) {
    return float3(a * p.x + p.y * p.z,
                  b * p.x + c * p.y - p.x * p.z,
                  -p.z - p.x * p.y);
}

// Clifford's map: trigonometric filigree, staying within roughly [-2, 2].
static inline float2 ollin_clifford(float2 p, float a, float b, float c, float d) {
    return float2(sin(a * p.y) + c * cos(a * p.x),
                  sin(b * p.x) + d * cos(b * p.y));
}

// The Peter de Jong map: the same family, a different web.
static inline float2 ollin_de_jong(float2 p, float a, float b, float c, float d) {
    return float2(sin(a * p.y) - cos(b * p.x),
                  sin(c * p.x) - cos(d * p.y));
}

// The Henon map: a thin, folded boomerang curve.
static inline float2 ollin_henon(float2 p, float a, float b) {
    return float2(1.0 - a * p.x * p.x + p.y, b * p.x);
}

// The Gumowski-Mira map: particle-beam filigree. `mu` reshapes it; `a`/`b` add
// a whisper of damping, so the picture is the long wandering orbit.
static inline float2 ollin_gumowski_mira(float2 p, float mu, float a, float b) {
    float s1 = 1.0 + p.x * p.x;
    float gx = mu * p.x + 2.0 * (1.0 - mu) * p.x * p.x / (s1 * s1);
    float x = p.y + a * (1.0 - b * p.y * p.y) * p.y + gx;
    float s2 = 1.0 + x * x;
    float gx2 = mu * x + 2.0 * (1.0 - mu) * x * x / (s2 * s2);
    return float2(x, gx2 - p.x);
}

// The Ikeda map: a distance-falloff spin folds the orbit into a swirl.
static inline float2 ollin_ikeda(float2 p, float u) {
    float t = 0.4 - 6.0 / (1.0 + dot(p, p));
    return float2(1.0 + u * (p.x * cos(t) - p.y * sin(t)),
                  u * (p.x * sin(t) + p.y * cos(t)));
}

// The hopalong map: square-root hops that fill nested, widening rings.
static inline float2 ollin_hopalong(float2 p, float a, float b, float c) {
    return float2(p.y - sign(p.x) * sqrt(fabs(b * p.x - c)), a - p.x);
}

// Advance `STATE` (a `float3`) one fixed step `H` of fourth-order Runge-Kutta: the
// standard weighted average of four slope samples across the step, the same one the
// CPU side takes. `DERIV` is an expression giving the derivative at the sample point
// `_p`, so a system's parameters come from the surrounding scope rather than through
// a callback (Metal has no function pointers here, the reason this is a macro like
// the neighbor iteration above):
//
//     OLLIN_RK4_STEP(state, 0.01, ollin_lorenz(_p, 10.0, 28.0, 8.0 / 3.0));
//
// A step much larger than the system's own scale integrates a *different* system, so
// keep it near the published one and take several small steps rather than one big one.
#define OLLIN_RK4_STEP(STATE, H, DERIV) { \
    float _h = (H); \
    float3 _p = (STATE);                        float3 _k1 = (DERIV); \
    _p = (STATE) + (0.5 * _h) * _k1;            float3 _k2 = (DERIV); \
    _p = (STATE) + (0.5 * _h) * _k2;            float3 _k3 = (DERIV); \
    _p = (STATE) + _h * _k3;                    float3 _k4 = (DERIV); \
    (STATE) += (_h / 6.0) * (_k1 + 2.0 * _k2 + 2.0 * _k3 + _k4); }

// MARK: - The hidden layer's peel
//
// The canvas depth of field draws the 3D scene a second time keeping only what lies
// behind the first layer, so its gather can read what a blurred foreground hides
// instead of guessing it from what shows beside the foreground. A pipeline built
// with the constant set takes the first layer's resolved depth at fragment texture
// 29 and the rule at fragment buffer 10, and a fragment that fails the test is
// discarded before it shades. Left unset (every ordinary pipeline), the constant
// reads false and the arguments and the test are not there at all.
constant bool kOllinPeelSet [[function_constant(15)]];
constant bool kOllinPeel = is_function_constant_defined(kOllinPeelSet) && kOllinPeelSet;

// MARK: - A pipeline that traces nothing
//
// A GPU that traces rays in software has the traversal compiled into every
// fragment that can trace, and a fragment carrying it pays on every pixel, traced
// or not: a marched field that traces nothing drew in 8.7 ms without the
// traversal and 170.8 ms with it, and at twice the field that one draw ran long
// enough for the GPU to report a hang. So a lit pipeline for a pass with no
// structure to trace against is built with this constant set to false: every
// traced path folds away when the pipeline is compiled, and what is left is the
// fragment a device without ray tracing runs. Left unset (the pipelines of a
// pass that does trace), it reads true and nothing changes. Only the lit
// fragments and the helpers reached from them alone may name it, since a
// function that names a function constant can only be built through the
// specializing call (see `MetalRenderer.fragmentFunction`).
constant bool kOllinTracesSet [[function_constant(16)]];
constant bool kOllinTraces = !is_function_constant_defined(kOllinTracesSet) || kOllinTracesSet;

// MARK: - A pipeline that traces its shadows and nothing else
//
// Most of what the traversal costs a fragment is the traced reflection and
// refraction paths, and they cost it whether a reflection is asked for or not:
// a frame whose one traced thing is a point light's shadow drew in 153.5 ms on
// an M2 with them compiled in and in 11.2 ms without them (four rays a pixel,
// 1080 by 1080), the same picture. So a lit pipeline for a pass that has a
// structure to cast shadows against, and no traced reflections, is built with
// this constant set to false: the reflection and refraction paths fold away,
// and the shadow rays and the thickness walk stay. Left unset (a pass that
// traces reflections), it reads true and nothing changes. The same rule as the
// constant above holds for who may name it.
constant bool kOllinReflectsSet [[function_constant(18)]];
constant bool kOllinReflects = !is_function_constant_defined(kOllinReflectsSet) || kOllinReflectsSet;

// MARK: - What a fragment hands the blend
//
// A fixed-function blend sees one color from the fragment and one from the
// surface, and under most modes it cannot weight the fragment's color by its
// coverage itself: multiply, screen, and the lighter and darker of two all
// need the color already weighted, or a half-covered pixel takes the whole
// effect (a multiply at half alpha brightens what it should darken, and a
// shape's soft edge draws a bright or a black ring). So a pipeline built for
// one of those modes sets this constant, and every fragment a blend mode
// reaches passes its color through `ollin_blend_ready` on the way out:
//
//   0, or left unset: the color as the fragment wrote it. The ordinary over
//      blend and the additive one weight a straight color by its alpha in
//      their own factors, so those pipelines build the fragment as written.
//   1: weighted by coverage (premultiplied). Nothing drawn is no light, which
//      is the color that leaves a multiply, a screen, and a subtraction alone.
//   2: weighted by coverage, for the lighter of two, which so compares the
//      shape as it lies over black.
//   3: the shape as it lies over white, for the darker of two. The minimum
//      cannot be weighted at all, so the uncovered part of a pixel is given
//      the color that loses to any ground up to white. Past white it does not
//      lose: at a soft edge, light brighter than white is cut to white under
//      this mode (and light below black is raised to black under form 2).
//
// Under 2 and 3 a fragment that covers nothing hands over a color no ground
// can lose to, so the surface is left as it was without a discard: a fragment
// that claims its samples or writes its depth under the ordinary blend still
// does under these.
//
// `MetalRenderer.fragmentFunction` sets it from `BlendMode.fragmentForm`, and
// a function that names a function constant can only be built through that
// call, which every blended pipeline already goes through.
constant int kOllinBlendFormSet [[function_constant(17)]];
constant int kOllinBlendForm = is_function_constant_defined(kOllinBlendFormSet) ? kOllinBlendFormSet : 0;

// Farther from any color a surface holds than a half float reaches.
constant float kOllinBlendFar = 60000.0;

// A fragment's color, straight (not yet weighted by its alpha), in the form
// the pipeline's blend mode wants.
static inline float4 ollin_blend_ready(float4 c) {
    if (kOllinBlendForm == 0) { return c; }
    if (kOllinBlendForm == 1) { return float4(c.rgb * c.a, c.a); }
    if (kOllinBlendForm == 2) {
        return c.a > 0.0 ? float4(c.rgb * c.a, c.a) : float4(float3(-kOllinBlendFar), 0.0);
    }
    float cover = saturate(c.a);
    return cover > 0.0 ? float4(c.rgb * cover + (1.0 - cover), c.a) : float4(float3(kOllinBlendFar), 0.0);
}

// The same for a fragment whose color is already weighted by its alpha (a
// picture, a layer drawn back).
static inline float4 ollin_blend_ready_premultiplied(float4 c) {
    if (kOllinBlendForm == 0 || kOllinBlendForm == 1) { return c; }
    // Light with no coverage (a layer or a live texture can hold it) is light all
    // the same, and lies over black as any other does.
    if (kOllinBlendForm == 2) { return any(c != 0.0) ? c : float4(float3(-kOllinBlendFar), 0.0); }
    float cover = saturate(c.a);
    return cover > 0.0 ? float4(c.rgb + (1.0 - cover), c.a) : float4(float3(kOllinBlendFar), 0.0);
}

// The light of a texel that covers nothing. A glow can be light over no coverage, and
// is drawn as the light it is. A mode that darkens leaves something else there in a
// layer it covered nothing of: the color it took away, below zero, which is nothing
// and takes nothing from what the layer is drawn over. The two are told apart by
// brightness, not channel by channel, since a color outside sRGB has a channel below
// zero of its own, and taken away it leaves the others above.
static inline float3 ollin_bare_light(float3 c) {
    return dot(c, float3(0.2126, 0.7152, 0.0722)) > 0.0 ? max(c, 0.0) : float3(0.0);
}

// Whether a picture's draw writes its depth: a flat one under `depth(at:)`, and one
// on a surface in any pass that keeps depth. A texel with no coverage is then
// thrown away, since a clear part of a picture hides nothing behind it. Everywhere
// else nothing is: a clear texel leaves the
// surface as it was under every blend mode, and light with no coverage adds its
// light. `PipelineKey.placesDepth` sets it.
constant bool kOllinPlacesDepthSet [[function_constant(20)]];
constant bool kOllinPlacesDepth = is_function_constant_defined(kOllinPlacesDepthSet) && kOllinPlacesDepthSet;

// Reading a camera's depth buffer, which runs from OLLIN_DEPTH_NEAR down to
// OLLIN_DEPTH_FAR: whether a value is the backdrop's (nothing 3D was drawn there), and
// how far along the view axis it stands under a perspective.
static inline bool ollin_depth_is_backdrop(float z) { return z <= OLLIN_DEPTH_FAR; }
static inline float ollin_depth_distance(float z, float near, float far) {
    return near * far / max(near + z * (far - near), 1e-30);
}

// Whether a fragment at `pixel` writing `depthValue` (its depth-buffer value) stays
// out of the hidden layer. It stays out when it is the first layer's own surface: no
// farther behind the first layer's distance than a relative tolerance, plus how far
// its own slope carries its depth across `rule.x` pixels, since a surface seen nearly
// edge-on changes depth by many pixels' worth inside one pixel and the first layer's
// nearest sample sits anywhere in the pixel, so the surface's own fragments read
// behind it by that much. `facing` is the cosine between the surface normal and the
// direction to the eye, or 1 where the surface has none; a face turned away is a
// closed shape's inside, which a lens looking past the shape never sees, and stays
// out when `rule.y` says so.
static inline bool ollin_peel_rejects(float2 pixel, float depthValue, float facing,
                                      depth2d<float> first, constant OllinPeel &peel) {
    if (peel.rule.y > 0.5 && facing <= 0.0) return true;
    float z = first.read(uint2(pixel));
    float near = peel.lens.x, far = peel.lens.y;
    float dFirst = ollin_depth_distance(z, near, far);
    float dHere = ollin_depth_distance(depthValue, near, far);
    float f = clamp(abs(facing), 0.05, 1.0);
    float slope = sqrt(max(0.0, 1.0 - f * f)) / f;           // depth per pixel, in pixels
    float tolerance = dFirst * peel.lens.w + peel.rule.x * (dHere / peel.lens.z) * slope;
    return dHere <= dFirst + tolerance;
}
