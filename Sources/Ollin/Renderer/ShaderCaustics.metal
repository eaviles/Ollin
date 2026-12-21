// Caustics (`caustics()`): adaptive anisotropic photon scattering.
//
// Light that reaches a rough surface *through* a specular route (refracted by
// glass, mirrored by polished metal) is invisible to the direct lighting model,
// which asks "can the surface see the light" and stops at the first occluder.
// This chain renders that missing light as photons: emit rays from the caster
// light through the specular geometry, follow each one through its reflections
// and refractions while tracking how the bundle of neighboring rays converges
// or spreads (photon differentials), and where a ray finally lands on a rough
// opaque surface, draw an elliptical footprint whose shape IS that convergence,
// additively into a screen-space caustics layer the lit mesh fragments then add
// by screen position. A focused path draws small and bright, a spread path wide
// and dim, with the same total energy, so the patterns come out sharp without
// noise at photon counts a frame can afford.
//
// Emission is adaptive (the negative-feedback loop): a light-space density map
// says how many rays each emission texel deserves, a quadtree over it hands
// every GPU thread its texel in O(log n), and each frame the deposited photons
// report back their projected screen area and the pattern's temporal variance,
// which raise density where footprints run large or the pattern still flickers
// and lower it where the pattern is smooth. Implemented from the published
// technique (adaptive photon scattering over photon differentials; see
// ATTRIBUTION.md, Techniques), written for Ollin's renderer.
//
// Segment order: after Shader3D (the `ollin_rt_query` / `ollin_rt_fetch_surface`
// trace helpers) and after ShaderEffects (`PresentOut` for the temporal resolve).
// The whole chain is RT-gated: every entry point that traces sits inside
// `#if OLLIN_RT_SHADOWS`, and a non-tracing device never requests these
// pipelines (`caustics()` is a no-op there).

// What this segment builds on. The resolver reads each one in ahead of this file
// and only once, so the segment list itself carries no order (see ShaderIncludes).
#include "Shader3D.metal"
#include "ShaderEffects.metal"

// MARK: - Quadtree layout
//
// Levels 0 (the root) through depth-1, each level l a 2^l x 2^l grid of uint4
// nodes stored breadth-first in one buffer: node (x, y) of level l lives at
// (4^l - 1) / 3 + y * 2^l + x. A node's uint4 holds the *cumulative* ray counts
// of its four children in traversal order (r = child (0,0), g = r + (1,0),
// b = g + (0,1), w = b + (1,1) = the node's own total), so a thread walks from
// the root comparing its task index against the running sums, exactly one leaf
// texel owning each index. The leaf level itself is the plain `leafCounts`
// buffer (one uint per emission texel, always a perfect square so the texel's
// rays land on a k x k subgrid).

static inline uint ollin_caustics_level_offset(uint level) {
    // (4^level - 1) / 3, iteratively (level is at most ~10).
    uint off = 0, sz = 1;
    for (uint l = 0; l < level; l++) { off += sz; sz *= 4; }
    return off;
}

// MARK: - Density update (live frames)
//
// Eq. "suggested density" of the technique: d' = d * (a / a_t) + v * g, where a
// is the texel's average projected footprint area last frame, a_t the target
// area, v the average temporal variance its photons saw, and g the variance
// gain. The result is blended with the 3x3 neighborhood of the *current*
// density (temporal weight wt) so small features move smoothly, bounded above
// and below as shares of the uniform plan (a texel at zero density could never
// discover a caustic appearing there, and one whose target is out of reach
// would otherwise take the whole budget), and summed (fixed-point atomic) so
// the leaf-count pass can normalize the whole map to the frame's ray budget.
// This kernel also clears the feedback slots it consumed.

kernel void ollin_caustics_density(device float *density [[buffer(0)]],
                                   device atomic_uint *feedback [[buffer(1)]],
                                   device atomic_uint *totals [[buffer(2)]],
                                   constant OllinCausticsUniforms &cu [[buffer(3)]],
                                   uint2 gid [[thread_position_in_grid]]) {
    uint edge = cu.counts.x;
    if (gid.x >= edge || gid.y >= edge) return;
    uint i = gid.y * edge + gid.x;
    float d0 = float(cu.counts.z) / float(edge * edge);   // the uniform seed density
    // Every bound here is a multiple of the uniform share, because the leaf pass
    // normalizes the whole map to the ray budget: an absolute floor stops meaning
    // anything as the map's total grows, and a texel holding "one ray" can end up
    // emitting nothing at all. A texel whose photons landed keeps half the
    // uniform share, one that landed nothing keeps a probe share, and no texel
    // may hold more than `dmax`.
    //
    // The ceiling is the windup guard, and it is what keeps the plan honest: the
    // update is a proportional controller driving the footprint area to a target,
    // and some texels can never reach that target however many rays they get
    // (a photon landing at a grazing angle draws a large footprint because of the
    // surface it lands on, not because the rays were spread). Unbounded, those
    // texels multiply by up to 4 every frame until they hold the whole budget,
    // and every other texel then plans for a fraction of a ray and emits nothing:
    // the sharpest caustic in the scene goes out first and never comes back,
    // because its own footprints are small, which the same rule reads as
    // over-sampling. Measured without the guard: a lens's focused spot fell to
    // nothing within 30 frames while a few hundred grazing texels held the whole
    // budget. The guard is ours, not the published technique's.
    float dlive = d0 * 0.5;
    float didle = d0 * 0.05;
    float dmax = d0 * 32.0;
    float dmin = didle;
    float suggested;
    if (cu.counts2.z != 0) {
        // Uniform mode (first frame / export): every texel gets the seed density.
        suggested = d0;
    } else {
        uint areaFx = atomic_load_explicit(&feedback[i * 4 + 0], memory_order_relaxed);
        uint varFx  = atomic_load_explicit(&feedback[i * 4 + 1], memory_order_relaxed);
        uint count  = atomic_load_explicit(&feedback[i * 4 + 2], memory_order_relaxed);
        float d = density[i];
        if (d <= 0.0) d = d0;
        if (count > 0) {
            float aAvg = (float(areaFx) * 0.25) / float(count);        // area is x4 fixed-point
            float vAvg = (float(varFx) / 1024.0) / float(count);       // variance is x1024
            suggested = d * clamp(aAvg / max(cu.feedback.x, 1.0), 0.25, 4.0)
                      + vAvg * cu.feedback.y * d0;
            dmin = dlive;
        } else {
            // No photon from this texel landed anywhere useful: decay toward the
            // probe floor, freeing budget for the texels that do cast.
            suggested = max(d * 0.8, didle);
        }
        // Blend with the neighborhood's current density so a small bright
        // feature ramps instead of popping (the technique's spatial filter).
        float wt = clamp(cu.feedback.z, 0.0, 1.0);
        float nsum = 0.0; float nw = 0.0;
        for (int dy = -1; dy <= 1; dy++) {
            for (int dx = -1; dx <= 1; dx++) {
                int2 p = int2(gid) + int2(dx, dy);
                if (p.x < 0 || p.y < 0 || p.x >= int(edge) || p.y >= int(edge)) continue;
                float dn = density[uint(p.y) * edge + uint(p.x)];
                nsum += (dn <= 0.0) ? d0 : dn;
                nw += 1.0;
            }
        }
        suggested = wt * suggested + (1.0 - wt) * (nsum / max(nw, 1.0));
    }
    suggested = clamp(suggested, dmin, dmax);
    density[i] = suggested;
    // Reset the feedback slots for this frame's accumulation.
    atomic_store_explicit(&feedback[i * 4 + 0], 0u, memory_order_relaxed);
    atomic_store_explicit(&feedback[i * 4 + 1], 0u, memory_order_relaxed);
    atomic_store_explicit(&feedback[i * 4 + 2], 0u, memory_order_relaxed);
    // Fixed-point running total for the budget normalization. The scale is x256
    // and the add rounds, because this sum is a divisor: a coarser scale that
    // truncates counts every texel holding less than one step as zero, and since
    // most of the map sits near the probe floor, the map then under-reports its
    // own total and every texel's plan comes out too big (x16 inflated it by a
    // sixth, which is enough to overrun the budget on its own).
    atomic_fetch_add_explicit(&totals[0], uint(suggested * 256.0 + 0.5),
                              memory_order_relaxed);
}

// Leaf ray counts from the density map: normalize the map's total to the ray
// budget, then round each texel down to a perfect square (its rays sample a
// k x k subgrid, which is what gives the initial footprint its size and keeps
// the sub-distribution uniform). `totals[0]` was accumulated by the density
// kernel this frame; uniform mode bypasses the map entirely.
kernel void ollin_caustics_leafcounts(const device float *density [[buffer(0)]],
                                      device uint *leafCounts [[buffer(1)]],
                                      const device atomic_uint *totals [[buffer(2)]],
                                      constant OllinCausticsUniforms &cu [[buffer(3)]],
                                      device float *leafWeights [[buffer(4)]],
                                      uint2 gid [[thread_position_in_grid]]) {
    uint edge = cu.counts.x;
    if (gid.x >= edge || gid.y >= edge) return;
    uint i = gid.y * edge + gid.x;
    float want;
    uint k;
    // The flux scale a texel's photons carry: 1 wherever the texel emits for
    // certain, since its k * k sub-cells then tile it whatever k came out.
    float weight = 1.0;
    if (cu.counts2.z != 0) {
        want = float(cu.counts.z) / float(edge * edge);
        k = uint(floor(sqrt(max(want, 0.0))));
    } else {
        float total = float(atomic_load_explicit(&totals[0], memory_order_relaxed)) / 256.0;
        want = density[i] * (float(cu.counts.z) / max(total, 1.0));
        // Floor alone zeroes every texel wanting less than one ray, and at the
        // seed density that is the WHOLE map (want sits at 1.0 minus float
        // dust), so the plan collapses on its first adaptive frame. Stochastic
        // rounding keeps the expectation instead: promote by the fractional
        // part, hashed per texel per frame so no texel is structurally starved.
        // The uniform branch above keeps the exact floor, so an export's plan
        // is untouched and stays a pure function of the frame.
        //
        // Promote in RAYS, never in k. A texel emits k * k rays, so promoting by
        // the fractional part of k asks for more rays than it was given: at
        // want = 3.2 the k-side coin lands on 4 rays 79% of the time, for 3.6
        // rays on average. Every texel doing that overshoots the whole plan (the
        // budget is what the trace dispatches, so a plan of 118k rays against a
        // 65k budget simply loses the rays past it), and the loss is not spread:
        // the quadtree hands out tasks in traversal order, so what falls off the
        // end is always the same corner of the map, and whatever caustic sits
        // there goes out. Solving for the promotion that keeps E[k * k] == want
        // costs one divide and plans the budget it was given.
        float s = sqrt(max(want, 0.0));
        k = uint(floor(s));
        float lo = float(k * k);
        float hi = float((k + 1) * (k + 1));
        float fi = float(cu.counts2.y % 4096u);
        float2 hp = float2(gid) + float2(fi * 17.0, fi * 41.0);
        if (hash12(hp) < (want - lo) / max(hi - lo, 1.0)) k += 1;
        // Below one ray the coin decides whether the texel emits at all, and a
        // texel that emits on a fraction `want` of frames would deliver that
        // fraction of its light on average: its one photon carries the whole
        // cell, so it carries 1 / want of it, and every frame's caustic is the
        // light the uniform plan would land, in expectation (measured before:
        // a frame fell 17% short while the map settled). The floor on the map
        // bounds the scale.
        if (want < 1.0) weight = 1.0 / max(want, 1e-3);
    }
    k = min(k, 64u);                       // cap: 4096 rays per texel
    leafCounts[i] = k * k;
    leafWeights[i] = weight;
}

// Build one quadtree level from the level below (or, for the deepest level,
// from the leaf counts): each node packs its four children's totals as running
// sums. Dispatched once per level, deepest first; Metal's hazard tracking
// orders the dispatches.
kernel void ollin_caustics_quadtree(device uint4 *tree [[buffer(0)]],
                                    const device uint *leafCounts [[buffer(1)]],
                                    constant OllinCausticsUniforms &cu [[buffer(2)]],
                                    constant uint &level [[buffer(4)]],
                                    uint2 gid [[thread_position_in_grid]]) {
    uint levelEdge = 1u << level;
    if (gid.x >= levelEdge || gid.y >= levelEdge) return;
    uint depth = cu.counts.y;              // leaf grid is 2^depth
    uint2 c = gid * 2;                     // the children's coordinates
    uint4 counts;
    if (level + 1 == depth) {
        uint childEdge = levelEdge * 2;
        counts = uint4(leafCounts[c.y * childEdge + c.x],
                       leafCounts[c.y * childEdge + c.x + 1],
                       leafCounts[(c.y + 1) * childEdge + c.x],
                       leafCounts[(c.y + 1) * childEdge + c.x + 1]);
    } else {
        uint childOff = ollin_caustics_level_offset(level + 1);
        uint childEdge = levelEdge * 2;
        counts = uint4(tree[childOff + c.y * childEdge + c.x].w,
                       tree[childOff + c.y * childEdge + c.x + 1].w,
                       tree[childOff + (c.y + 1) * childEdge + c.x].w,
                       tree[childOff + (c.y + 1) * childEdge + c.x + 1].w);
    }
    // Running sums in traversal order: r = (0,0), then (1,0), (0,1), (1,1).
    uint r = counts.x;
    uint g = r + counts.y;
    uint b = g + counts.z;
    uint w = b + counts.w;
    tree[ollin_caustics_level_offset(level) + gid.y * levelEdge + gid.x] = uint4(r, g, b, w);
}

// Reset the splat pass's indirect-draw arguments (vertexCount 4, instanceCount 0
// until the photon count is set after the trace) GPU-side, so no CPU-written
// buffer needs a per-frame ring.
kernel void ollin_caustics_reset_args(device uint *args [[buffer(0)]],
                                      device uint *totals [[buffer(2)]],
                                      uint gid [[thread_position_in_grid]]) {
    if (gid > 0) return;
    args[0] = 4;    // vertexCount (a triangle-strip quad)
    args[1] = 0;    // instanceCount (every photon slot, set after the trace)
    args[2] = 0;    // vertexStart
    args[3] = 0;    // baseInstance
    // The density sum is a per-frame quantity: the leaf-count pass divides the
    // ray budget by it, so a total left accumulating splits the budget over
    // every frame ever rendered and the whole map starves within a second
    // (measured: rays per frame 65536 -> 427 -> 3 while it grew unreset).
    totals[0] = 0; totals[1] = 0; totals[2] = 0; totals[3] = 0;
}

// The splat draws every photon slot, one per trace thread, in thread order. An
// append cursor would be cheaper to draw but hands out slots in whatever order
// the threads arrive, and the splat's additive blend rounds differently in each
// order, so the same frame would come out a level or two apart from run to run. A slot
// the trace left empty carries zero power and the splat culls it.
kernel void ollin_caustics_clamp_args(device uint *args [[buffer(0)]],
                                      constant OllinCausticsUniforms &cu [[buffer(3)]],
                                      uint gid [[thread_position_in_grid]]) {
    if (gid > 0) return;
    args[1] = cu.counts2.x;
}

// MARK: - Caustics G-buffer
//
// The reflection G-buffer's recipe (single-sample re-encode of the canvas's
// solid meshes: world normal + baked metal/rough + own depth) plus the baked
// vertex color, which the splat pass shades its footprints with. Its depth
// doubles as the splat pass's depth attachment, clipping every footprint to
// the geometry it lit.

struct CausticGBufOut {
    float4 position [[position]];
    float3 worldNormal;
    float metalness;
    float roughness;
    float4 color;
};

struct CausticGBufFragOut {
    float4 normal [[color(0)]];     // world-space normal; alpha 1 = surface present
    float4 material [[color(1)]];   // x = metalness, y = roughness, z = 1 physically based,
                                    // w = the dielectric's normal-incidence reflectance
    float4 albedo [[color(2)]];     // the baked vertex color (straight sRGB, like the fragment)
};

vertex CausticGBufOut ollin_caustics_gbuffer_vertex(uint vid [[vertex_id]],
                                                    const device OllinMeshVertex *verts [[buffer(0)]],
                                                    constant Uniforms3D &u [[buffer(2)]]) {
    OllinMeshVertex v = verts[vid];
    CausticGBufOut out;
    out.position = u.projection * (u.view * float4(v.position.xyz, 1.0));
    out.worldNormal = v.normal.xyz;
    out.metalness = v.normal.w;
    out.roughness = v.position.w;
    out.color = v.color;
    return out;
}

// `receiver` is the batch's finish as the splat needs it: x = 1 for the
// physically based model, whose direct light is Lambert over pi plus the
// microfacet lobe, and 0 for the others, whose direct light is the albedo times
// the light with no pi and no lobe; y = its normal-incidence reflectance (from
// its index). The splat shades a footprint the way the receiver shades its own
// lights, so a caustic and the shadow it fills agree.
fragment CausticGBufFragOut ollin_caustics_gbuffer_fragment(CausticGBufOut in [[stage_in]],
                                                            constant float2 &receiver [[buffer(0)]]) {
    CausticGBufFragOut out;
    out.normal = float4(normalize(in.worldNormal), 1.0);
    out.material = float4(clamp(in.metalness, 0.0, 1.0), clamp(in.roughness, 0.0, 1.0),
                          receiver.x, receiver.y);
    out.albedo = float4(in.color.rgb, 1.0);
    return out;
}

#if OLLIN_RT_SHADOWS

// MARK: - Photon trace
//
// One thread per ray. The thread finds its emission texel through the quadtree,
// builds the light ray and its two differential neighbors (the u and v
// perturbations, one emission sub-cell apart), and walks the scene: a
// transmissive hit refracts (Fresnel-weighted, Beer-Lambert-tinted through a
// solid's interior), a polished metal reflects (F0-tinted), and the first rough
// opaque hit deposits the photon. The differentials update by the chain rule at
// every event (transfer to the hit plane, then the reflected/refracted
// direction's derivative, including the interpolated normal's own variation
// across the triangle), so the deposited footprint is the true image of the
// emission cell through the whole optical path.

// The barycentric gradients of a triangle (for the normal's spatial derivative):
// given the edge vectors, returns the world-space vectors gB, gC with
// beta(P) = dot(gB, P - p0), gamma(P) = dot(gC, P - p0).
static inline void ollin_caustics_bary_gradients(float3 e1, float3 e2,
                                                 thread float3 &gB, thread float3 &gC) {
    float a = dot(e1, e1), b = dot(e1, e2), c = dot(e2, e2);
    float det = a * c - b * b;
    float inv = (fabs(det) > 1e-12) ? 1.0 / det : 0.0;
    gB = (e1 * c - e2 * b) * inv;
    gC = (e2 * a - e1 * b) * inv;
}

// One differential's update through a refraction (Igehy's ray-differential
// refraction, per perturbation axis): eta = eta_in / eta_out, D the incident
// direction, n the surface normal (toward the incident side), ci = -dot(D, n),
// ct = sqrt(1 - eta^2 (1 - ci^2)), Dp = the refracted direction.
static inline float3 ollin_caustics_refract_dD(float3 D, float3 n, float3 dD, float3 dn,
                                               float eta, float ci, float ct) {
    float dci = -(dot(dD, n) + dot(D, dn));
    float dct = (ct > 1e-5) ? (eta * eta * ci / ct) * dci : 0.0;
    return eta * dD + (eta * dci - dct) * n + (eta * ci - ct) * dn;
}

kernel void ollin_caustics_trace(constant OllinCausticsUniforms &cu [[buffer(0)]],
                                 const device uint4 *tree [[buffer(1)]],
                                 const device uint *leafCounts [[buffer(2)]],
                                 device OllinPhoton *photons [[buffer(3)]],
                                 device atomic_uint *args [[buffer(4)]],
                                 device atomic_uint *feedback [[buffer(5)]],
                                 const device OllinMeshVertex *verts [[buffer(6)]],
                                 const device uint *geoOffsets [[buffer(7)]],
                                 instance_acceleration_structure accel [[buffer(8)]],
                                 const device OllinCausticGeo *geoMats [[buffer(9)]],
                                 const device float *leafWeights [[buffer(10)]],
                                 texture2d<float> prevCaustics [[texture(0)]],
                                 uint tid [[thread_position_in_grid]]) {
    // Every thread owns photon slot `tid` and empties it first, so a thread that
    // deposits nothing (no task, a miss, too little flux) leaves a slot the
    // splat skips rather than last frame's photon.
    if (tid < cu.counts2.x) {
        photons[tid].power = float4(0.0);
    }
    // 1. The task: walk the quadtree to this thread's emission texel.
    uint4 value = tree[0];
    if (tid >= value.w) return;                      // no task for this thread
    uint depth = cu.counts.y;
    uint sampleIdx = tid;
    uint2 texel = uint2(0);
    for (uint mip = 1; mip <= depth; mip++) {
        texel <<= 1;
        if (sampleIdx >= value.z) { texel += uint2(1, 1); sampleIdx -= value.z; }
        else if (sampleIdx >= value.y) { texel += uint2(0, 1); sampleIdx -= value.y; }
        else if (sampleIdx >= value.x) { texel += uint2(1, 0); sampleIdx -= value.x; }
        if (mip < depth) {
            value = tree[ollin_caustics_level_offset(mip) + texel.y * (1u << mip) + texel.x];
        }
    }
    uint edge = cu.counts.x;
    uint count = leafCounts[texel.y * edge + texel.x];
    float emitWeight = leafWeights[texel.y * edge + texel.x];
    uint k = max(1u, uint(round(sqrt(float(count)))));
    uint2 sub = uint2(sampleIdx % k, sampleIdx / k);
    // The sample's uv in the emission square, jittered inside its own sub-cell
    // (a pure function of ids + the jitter seed, which is the frame index live
    // and 0 in an export, so an export reproduces and holds still).
    float2 seedP = float2(float(texel.x * 64u + sub.x), float(texel.y * 64u + sub.y));
    float fi = float(cu.counts2.y % 4096u);
    const float2 R2 = float2(0.7548776662, 0.5698402910);
    float2 jitter = fract(fi * R2 + float2(hash12(seedP), hash12(seedP + 17.31)));
    float2 uv = (float2(texel) + (float2(sub) + jitter) / float(k)) / float(edge);
    float2 dUV = 1.0 / (float(edge) * float(k));     // one sub-cell, per axis

    // 2. The ray and its differentials from the emission frame.
    int lightKind = int(cu.emitOrigin.w);
    float3 P, D, dPu, dPv, dDu, dDv;
    float spotAtten = 1.0;
    if (lightKind == 0) {
        // Directional: a fitted patch of parallel rays; the perturbations are
        // positional (one sub-cell of the patch), the direction never varies.
        P = cu.emitOrigin.xyz + cu.emitRight.xyz * (uv.x * cu.emitRight.w)
                              + cu.emitUp.xyz * (uv.y * cu.emitUp.w);
        D = cu.emitDir.xyz;
        dPu = cu.emitRight.xyz * (dUV.x * cu.emitRight.w);
        dPv = cu.emitUp.xyz * (dUV.y * cu.emitUp.w);
        dDu = float3(0.0); dDv = float3(0.0);
    } else {
        // Point / spot: rays leave one position over a cone of directions around
        // the axis; the map is equal-solid-angle (cos(theta) linear in v), so
        // every sample carries the same solid angle and the perturbations are
        // directional.
        float halfAngle = cu.emitDir.w;
        float cosMax = cos(halfAngle);
        float phi = uv.x * 2.0 * M_PI_F;
        float ct = 1.0 - uv.y * (1.0 - cosMax);
        float st = sqrt(max(0.0, 1.0 - ct * ct));
        float3 R = cu.emitRight.xyz, U = cu.emitUp.xyz, A = cu.emitDir.xyz;
        P = cu.emitOrigin.xyz;
        D = normalize(A * ct + (R * cos(phi) + U * sin(phi)) * st);
        // Analytic direction derivatives of the mapping above.
        float dctv = -(1.0 - cosMax);
        float dstv = (st > 1e-5) ? (-ct / st) * dctv : 0.0;
        dDu = (U * cos(phi) - R * sin(phi)) * (st * 2.0 * M_PI_F) * dUV.x;
        dDv = (A * dctv + (R * cos(phi) + U * sin(phi)) * dstv) * dUV.y;
        dPu = float3(0.0); dPv = float3(0.0);
        if (lightKind == 2) {
            spotAtten = smoothstep(cu.lightParams.x, cu.lightColor.w, dot(D, A));
            if (spotAtten <= 0.0) return;
        }
    }

    // 3. Dispersion: perturb the refraction index per photon and tint so the
    // ensemble sums back to white (energy-preserving continuous split).
    float dispersion = cu.params.y;
    float iorScale = 1.0;
    float3 tint = float3(1.0);
    if (dispersion > 0.0) {
        float di = 2.0 * fract(hash12(seedP + 39.7) + fi * 0.61803398875) - 1.0;
        iorScale = 1.0 + 0.03 * dispersion * di;
        float3 cf = 4.0 * float3(saturate(-di), 0.5 * (1.0 - fabs(di)), saturate(di));
        tint = mix(float3(1.0), cf, dispersion);
    }

    // 4. Walk the scene.
    float eps = cu.lightParams.y;
    float firstHitArea = 0.0;
    float firstDistance = 0.0;                        // the light to the first hit
    float pathLength = 0.0;                           // the light to here, every segment
    uint maxBounces = cu.counts.w;
    bool inside = false;
    float interiorStart = 0.0;
    float3 interiorEntry = float3(0.0);
    float attDist = 0.0; float3 attColor = float3(1.0);
    for (uint bounce = 0; bounce <= maxBounces; bounce++) {
        ray r;
        r.origin = P;
        r.direction = D;
        r.min_distance = eps * 0.05;   // the origin lift is the real self-hit guard
        r.max_distance = INFINITY;
        intersection_query<triangle_data, instancing> q;
        if (!ollin_rt_query(q, r, accel)) return;    // left the scene: no deposit
        bool backface = false;
        OllinRTSurface s = ollin_rt_fetch_surface(q, verts, geoOffsets, P, D, backface);
        float t = q.get_committed_distance();
        uint geoId = q.get_committed_geometry_id();
        // A copy of an instanced draw carries no caustic material of its own (the
        // per-geometry table describes the plain meshes), so a photon treats one as
        // the plain opaque surface it deposits on.
        OllinRTHit chit = ollin_rt_hit_lookup(geoOffsets, q.get_committed_instance_id(), geoId);

        // Transfer the differentials to the hit plane (Igehy): the positional
        // differential at the hit is the neighbor ray's intersection with it.
        float3 n = s.N;                              // already faces the ray
        float DdotN = dot(D, n);
        if (fabs(DdotN) < 1e-6) return;
        float3 Tu = dPu + t * dDu;
        float3 Tv = dPv + t * dDv;
        float3 hitPu = Tu - (dot(Tu, n) / DdotN) * D;
        float3 hitPv = Tv - (dot(Tv, n) / DdotN) * D;
        float3 hitP = P + D * t;
        pathLength += t;

        if (bounce == 0) {
            // The photon's share of the light is the *beam cross-section* through
            // its emission cell: the first hit's surface footprint times the
            // incidence cosine. Without the cosine a grazing silhouette ray reads
            // its stretched surface patch as extra energy and the caustic grows a
            // skirt of over-bright spikes. A texel the plan let emit on only
            // some frames scales its share by the inverse of that chance.
            firstHitArea = length(cross(hitPu, hitPv)) * fabs(DdotN) * emitWeight;
            firstDistance = t;
            if (firstHitArea <= 0.0) return;
        }

        // The interpolated normal's own variation across the triangle, projected
        // through the positional differentials (what makes a curved surface focus).
        uint base = chit.base + q.get_committed_primitive_id() * 3u;
        float3 p0 = verts[base + 0u].position.xyz;
        float3 n0 = verts[base + 0u].normal.xyz;
        float3 n1 = verts[base + 1u].normal.xyz;
        float3 n2 = verts[base + 2u].normal.xyz;
        float3 gB, gC;
        ollin_caustics_bary_gradients(verts[base + 1u].position.xyz - p0,
                                      verts[base + 2u].position.xyz - p0, gB, gC);
        float flip = backface ? -1.0 : 1.0;
        float3 dnu = flip * ((n1 - n0) * dot(gB, hitPu) + (n2 - n0) * dot(gC, hitPu));
        float3 dnv = flip * ((n1 - n0) * dot(gB, hitPv) + (n2 - n0) * dot(gC, hitPv));
        // Keep only the variation transverse to the normal (the normalized
        // interpolant's derivative to first order).
        dnu -= n * dot(n, dnu);
        dnv -= n * dot(n, dnv);

        OllinCausticGeo gm = {};
        if (!chit.copied) gm = geoMats[geoId];
        bool isGlass = gm.refractive.x > 0.0;
        bool isMirror = !isGlass && s.metal > 0.5 && s.rough < 0.25;

        if (isGlass && bounce < maxBounces) {
            float3 albedo = s.albedo;
            if (gm.refractive.z > 0.5) {
                // Thin-walled glass: the ray passes straight through, tinted by
                // the pane's own color and the double interface's transmission.
                float ci = fabs(DdotN);
                float f0 = pow((gm.refractive.y - 1.0) / (gm.refractive.y + 1.0), 2.0);
                float F = f0 + (1.0 - f0) * pow(1.0 - ci, 5.0);
                tint *= albedo * gm.refractive.x * (1.0 - F) * (1.0 - F);
                P = hitP + D * (eps * 2.0);
                dPu = hitPu; dPv = hitPv;            // direction unchanged
                if (max(tint.x, max(tint.y, tint.z)) < cu.params.w) return;
                continue;
            }
            float ior = max(1.001, gm.refractive.y * iorScale);
            float eta = inside ? ior : (1.0 / ior);
            float ci = -DdotN;                       // n faces the ray, so ci > 0
            float ct2 = 1.0 - eta * eta * (1.0 - ci * ci);
            if (ct2 <= 0.0) {
                // Total internal reflection: bounce inside the solid.
                float3 Dp = D + 2.0 * ci * n;
                dDu = dDu + 2.0 * ((dot(dDu, n) + dot(D, dnu)) * n + DdotN * dnu);
                dDv = dDv + 2.0 * ((dot(dDv, n) + dot(D, dnv)) * n + DdotN * dnv);
                D = normalize(Dp);
                P = hitP + D * eps;
                dPu = hitPu; dPv = hitPv;
                continue;
            }
            float ct = sqrt(ct2);
            float3 Dp = eta * D + (eta * ci - ct) * n;
            dDu = ollin_caustics_refract_dD(D, n, dDu, dnu, eta, ci, ct);
            dDv = ollin_caustics_refract_dD(D, n, dDv, dnv, eta, ci, ct);
            // Fresnel transmission at this interface (Schlick on the CPU-packed
            // convention: f0 from the index ratio). Schlick's curve is written for
            // the angle on the side of the lower index, which is the incident one
            // on the way in and the refracted one on the way out: read at the
            // inside angle, the exit reflects too little, and a glass ball handed
            // on 0.878 of the light it caught where the full Fresnel equations
            // pass 0.836 (0.848 with the outside angle at both interfaces).
            float f0 = pow((eta - 1.0) / (eta + 1.0), 2.0);
            float F = f0 + (1.0 - f0) * pow(1.0 - (inside ? ct : ci), 5.0);
            tint *= gm.refractive.x * (1.0 - F);
            if (inside) {
                // Leaving the solid: apply the interior's Beer-Lambert tint.
                if (attDist > 0.0) {
                    float span = length(hitP - interiorEntry);
                    tint *= pow(max(attColor, 1e-4), float3(span / attDist));
                }
                inside = false;
            } else {
                tint *= s.albedo;                     // a colored glass tints on entry
                inside = true;
                interiorEntry = hitP;
                attDist = gm.attenuation.w;
                attColor = gm.attenuation.xyz;
            }
            D = normalize(Dp);
            P = hitP + D * eps;
            dPu = hitPu; dPv = hitPv;
            if (max(tint.x, max(tint.y, tint.z)) < cu.params.w) return;
            continue;
        }
        if (isMirror && bounce < maxBounces) {
            float3 Dp = D - 2.0 * DdotN * n;
            dDu = dDu - 2.0 * ((dot(dDu, n) + dot(D, dnu)) * n + DdotN * dnu);
            dDv = dDv - 2.0 * ((dot(dDv, n) + dot(D, dnv)) * n + DdotN * dnv);
            tint *= s.albedo;                         // the metal's F0 color
            D = normalize(Dp);
            P = hitP + D * eps;
            dPu = hitPu; dPv = hitPv;
            if (max(tint.x, max(tint.y, tint.z)) < cu.params.w) return;
            continue;
        }

        // A rough opaque surface: deposit, but only if the path routed through
        // at least one specular event (a straight light-to-surface path is the
        // direct lighting the scene already shades).
        if (bounce == 0) return;
        if (inside) return;                           // stuck inside a solid: drop it
        float area = length(cross(hitPu, hitPv));
        if (area <= 0.0) return;
        // Project the footprint to the screen for the feedback loop (and cull
        // footprints so large they'd cost full-screen fill for negligible light).
        float4 clip = cu.viewProjection * float4(hitP, 1.0);
        float pxArea = 0.0;
        bool onScreen = clip.w > 0.0;
        float2 spx = float2(0.0);
        if (onScreen) {
            float2 ndc = clip.xy / clip.w;
            onScreen = all(fabs(ndc) <= 1.2);
            spx = float2((ndc.x * 0.5 + 0.5) * cu.screen.x,
                         (0.5 - ndc.y * 0.5) * cu.screen.y);
            float4 cu4 = cu.viewProjection * float4(hitP + hitPu, 1.0);
            float4 cv4 = cu.viewProjection * float4(hitP + hitPv, 1.0);
            if (cu4.w > 0.0 && cv4.w > 0.0) {
                float2 au = (cu4.xy / cu4.w - ndc) * cu.screen.xy * 0.5;
                float2 av = (cv4.xy / cv4.w - ndc) * cu.screen.xy * 0.5;
                pxArea = fabs(au.x * av.y - au.y * av.x) * 4.0;   // full extent, px^2
                // A footprint stretched past the cap carries its energy spread
                // meters thin; the splat pass culls it, so don't record it.
                if (max(length(au), length(av)) > cu.lightParams.z) return;
            }
        }
        float3 flux = cu.lightColor.xyz * spotAtten * firstHitArea * tint * cu.params.x;
        if (lightKind != 0) {
            // A point or spot light has no distance falloff: it lights every surface
            // with its full intensity, so the light inside a cone of directions grows
            // with the square of the distance it has gone, and the beam's cross-section
            // at the first hit undercounts what the cone carries to a receiver farther
            // on. A photon carries its cone's light at the length of the path it took
            // (the distance to a mirror's virtual source), which is what the direct
            // light would have laid on the same footprint unobstructed; without it a
            // lamp's ball returned 0.35 of the light its shadow took. A light with a
            // reach thins inside it the way its direct light does, at that distance.
            float grow = pathLength / max(firstDistance, 1e-4);
            flux *= grow * grow * ollin_light_reach(pathLength, cu.params.z);
        }
        if (max(flux.x, max(flux.y, flux.z)) < cu.params.w * firstHitArea) return;
        if (tid < cu.counts2.x) {
            OllinPhoton ph;
            ph.position = float4(hitP, 0.0);
            ph.power = float4(flux, 0.0);
            ph.incident = float4(D, 0.0);
            ph.dPdu = float4(hitPu, 0.0);
            ph.dPdv = float4(hitPv, 0.0);
            photons[tid] = ph;
        }
        // Feedback (light space): the emitting texel learns its photons' screen
        // area and the pattern's temporal variance where they landed.
        if (onScreen) {
            uint fi2 = (texel.y * edge + texel.x) * 4;
            atomic_fetch_add_explicit(&feedback[fi2 + 0],
                uint(clamp(pxArea * 4.0, 0.0, 65535.0)), memory_order_relaxed);
            constexpr sampler vs(filter::linear, address::clamp_to_edge);
            float v = prevCaustics.sample(vs, spx * cu.screen.zw).a;
            atomic_fetch_add_explicit(&feedback[fi2 + 1],
                uint(clamp(v * 1024.0, 0.0, 65535.0)), memory_order_relaxed);
            atomic_fetch_add_explicit(&feedback[fi2 + 2], 1u, memory_order_relaxed);
        }
        return;
    }
}

// MARK: - Photon scattering (the splat pass)
//
// One instanced quad per photon, stretched along the footprint's world-space
// half-axes (the differentials), depth-tested against the caustics G-buffer's
// own depth so a splat clips to the geometry it lit, shaded with the receiving
// pixel's G-buffer attributes: Lambert diffuse plus a GGX specular lobe toward
// the camera, in the same units the direct lights use. Energy conserving: the
// kernel integrates to the photon's flux over the footprint, however large or
// small the clamp made it.

struct CausticSplatOut {
    float4 position [[position]];
    float2 local;                 // ellipse coordinates, -1…1 across the footprint
    float3 power [[flat]];
    float3 incident [[flat]];
    float3 worldCenter [[flat]];  // the photon's world position (for the view vector)
    float invArea [[flat]];       // 1 / (world footprint area), after any min-size clamp
};

vertex CausticSplatOut ollin_caustics_splat_vertex(uint vid [[vertex_id]],
                                                   uint iid [[instance_id]],
                                                   const device OllinPhoton *photons [[buffer(0)]],
                                                   constant OllinCausticsUniforms &cu [[buffer(1)]]) {
    OllinPhoton ph = photons[iid];
    // An empty slot (the trace deposited nothing from that thread) draws nothing.
    if (all(ph.power.xyz == float3(0.0))) {
        CausticSplatOut cull;
        cull.position = float4(0.0, 0.0, 2.0, 1.0);   // clipped: no fragments
        cull.local = float2(2.0);
        cull.power = float3(0.0); cull.incident = float3(0.0);
        cull.worldCenter = float3(0.0); cull.invArea = 0.0;
        return cull;
    }
    float2 corner = float2((vid & 1u) ? 1.0 : -1.0, (vid & 2u) ? 1.0 : -1.0);
    float3 a = ph.dPdu.xyz;
    float3 b = ph.dPdv.xyz;
    // Keep the footprint at least a pixel wide on screen (a sub-pixel splat
    // otherwise flickers): grow the short axis and let the area normalization
    // dim it by exactly the growth, the area-conserving coverage rule. And CULL
    // a footprint stretched past the maximum extent: a near-degenerate ellipse
    // (a grazing or silhouette path) carries its energy spread meters thin, but
    // the min-width clamp would widen it into a visible hairline streak combing
    // the whole floor, so past the cap the photon contributes nothing instead
    // (the technique's own max-footprint cull).
    float4 clipC = cu.viewProjection * float4(ph.position.xyz, 1.0);
    if (clipC.w > 0.0) {
        float2 ndcC = clipC.xy / clipC.w;
        float4 ca = cu.viewProjection * float4(ph.position.xyz + a, 1.0);
        float4 cb = cu.viewProjection * float4(ph.position.xyz + b, 1.0);
        if (ca.w > 0.0 && cb.w > 0.0) {
            float2 pa = (ca.xy / ca.w - ndcC) * cu.screen.xy * 0.5;
            float2 pb = (cb.xy / cb.w - ndcC) * cu.screen.xy * 0.5;
            float la = length(pa), lb = length(pb);
            float minPx = cu.lightParams.w;
            if (max(la, lb) > cu.lightParams.z) {
                CausticSplatOut cull;
                cull.position = float4(0.0, 0.0, 2.0, 1.0);   // clipped: no fragments
                cull.local = float2(2.0);
                cull.power = float3(0.0); cull.incident = float3(0.0);
                cull.worldCenter = float3(0.0); cull.invArea = 0.0;
                return cull;
            }
            if (la > 1e-6 && la < minPx) a *= minPx / la;
            if (lb > 1e-6 && lb < minPx) b *= minPx / lb;
        }
    }
    float area = length(cross(a, b));
    CausticSplatOut out;
    out.position = cu.viewProjection * float4(ph.position.xyz + corner.x * a + corner.y * b, 1.0);
    out.local = corner;
    out.power = ph.power.xyz;
    out.incident = ph.incident.xyz;
    out.worldCenter = ph.position.xyz;
    out.invArea = (area > 1e-12) ? 1.0 / area : 0.0;
    return out;
}

fragment float4 ollin_caustics_splat_fragment(CausticSplatOut in [[stage_in]],
                                              texture2d<float> normalTex [[texture(0)]],
                                              texture2d<float> materialTex [[texture(1)]],
                                              texture2d<float> albedoTex [[texture(2)]],
                                              depth2d<float> depthTex [[texture(3)]],
                                              texture2d<float> brdfLUT [[texture(4)]],
                                              constant OllinCausticsUniforms &cu [[buffer(1)]],
                                              constant OllinLighting &light [[buffer(2)]]) {
    float r2 = dot(in.local, in.local);
    if (r2 >= 1.0 || in.invArea <= 0.0) discard_fragment();
    uint2 px = uint2(in.position.xy);
    float4 nrm = normalTex.read(px);
    if (nrm.a < 0.5) discard_fragment();              // no mesh surface here
    // The manual depth test: the footprint lies in its receiver's tangent plane,
    // so where the G-buffer shows a different surface (an occluder in front, the
    // background past a silhouette) the depths disagree and the splat clips.
    // Slope-adaptive tolerance: steep surfaces spread more depth per pixel. What is
    // left on a surface facing the camera is a hundredth of its distance at most,
    // since a depth is worth less distance the farther out it is. A flat camera's is
    // worth the same everywhere, and there it is a hundredth of the frame's height: the
    // matrix's third row is depth for a unit of distance, its second is half frames.
    constexpr sampler dsamp(filter::nearest);
    float gz = depthTex.sample(dsamp, in.position.xy * cu.screen.zw);
    float4x4 m = cu.viewProjection;
    bool flat = m[0].w == 0.0 && m[1].w == 0.0 && m[2].w == 0.0;
    float hundredth = flat
        ? 0.02 * length(float3(m[0].z, m[1].z, m[2].z)) / length(float3(m[0].y, m[1].y, m[2].y))
        : 0.01 * in.position.z;
    float tol = fwidth(in.position.z) * 4.0 + min(2e-4, hundredth);
    if (fabs(in.position.z - gz) > tol) discard_fragment();
    float3 n = normalize(nrm.xyz);
    float3 L = -in.incident;                          // toward where the light came from
    float ndl = dot(n, L);
    if (ndl <= 0.0) discard_fragment();
    // The kernel (1 - r^2) integrates to area * pi/2 over the ellipse, so this
    // weight makes the whole splat deliver exactly the photon's flux. The
    // footprint lies on the receiving surface, so flux over its area is the
    // irradiance the surface receives, the incidence cosine already in it: a
    // direct light's `color * NdotL`, never to be multiplied by NdotL again.
    float w = (1.0 - r2) * (2.0 / M_PI_F) * in.invArea;
    float3 E = in.power * w;                          // irradiance at this pixel
    float4 mat = materialTex.read(px);
    float3 albedo = srgbToLinear(albedoTex.read(px).rgb);
    if (mat.z < 0.5) {
        // A receiver of the other shading models takes its lights as the albedo
        // times the light, with no pi and no lobe, and so takes its caustic.
        return float4(albedo * E, 0.0);
    }
    // The physically based receiver shades its caustic as it shades a direct
    // light, through the same terms: Lambert over pi kept by what the lobe does
    // not reflect toward the camera and faded by metalness, plus the microfacet
    // lobe toward the camera with its multiple-scattering compensation, so a
    // glossy receiver streaks its caustic the way it streaks its lights.
    float metal = mat.x;
    float rough = clamp(mat.y, 0.045, 1.0);
    float3 V = normalize(light.cameraPosition.xyz - in.worldCenter);
    float3 H = normalize(L + V);
    float ndv = max(dot(n, V), 1e-4);
    float ndh = max(dot(n, H), 0.0);
    float vdh = max(dot(V, H), 0.0);
    float3 F0 = mix(float3(mat.w), albedo, metal);
    float3 F = ollin_pbr_F_Schlick(vdh, F0);
    float3 spec = ollin_pbr_D_GGX(ndh, rough) * ollin_pbr_V_SmithGGX(ndv, ndl, rough) * F
                * ollin_pbr_energy_comp(F0, ollin_pbr_ess(brdfLUT, ndv, rough));
    float3 diffuse = (float3(1.0) - ollin_pbr_lobe_albedo(brdfLUT, F0, ndv, rough))
                   * (1.0 - metal) * albedo * (1.0 / M_PI_F);
    float3 color = (diffuse + spec) * E;
    return float4(color, 0.0);
}

#endif  // OLLIN_RT_SHADOWS

// MARK: - Temporal resolve (live)
//
// The reflection temporal's scheme on the caustics layer: reproject last frame's
// resolved caustics through the previous view-projection, clamp to the current
// 3x3 neighborhood, blend as an EMA. The alpha channel carries the *variance*
// (how far the clamped history sat from the current frame), which is what the
// photons sample back into the feedback loop, closing it.
// params[0] = (texel.xy, alpha, hasHistory); params[4..7] = inverse
// view-projection columns; params[8..11] = previous view-projection columns.
fragment float4 ollin_caustics_temporal(PresentOut in [[stage_in]],
                                        texture2d<float> current [[texture(0)]],
                                        depth2d<float> depthTex [[texture(1)]],
                                        texture2d<float> history [[texture(2)]],
                                        sampler samp [[sampler(0)]],
                                        constant float4 *params [[buffer(0)]]) {
    float2 texel = params[0].xy;
    float alpha = params[0].z;
    bool hasHistory = params[0].w > 0.5;
    float3 cur = current.sample(samp, in.uv).rgb;
    if (!hasHistory || alpha <= 0.0) return float4(cur, 1.0);
    constexpr sampler dsamp(filter::nearest);
    float d = depthTex.sample(dsamp, in.uv);
    if (ollin_depth_is_backdrop(d)) return float4(cur, 0.0);
    float2 ndc = float2(in.uv.x * 2.0 - 1.0, 1.0 - in.uv.y * 2.0);
    float4x4 invVP = float4x4(params[4], params[5], params[6], params[7]);
    float4x4 prevVP = float4x4(params[8], params[9], params[10], params[11]);
    float4 wp = invVP * float4(ndc, d, 1.0);
    float4 clip = prevVP * float4(wp.xyz / wp.w, 1.0);
    if (clip.w <= 0.0) return float4(cur, 1.0);
    float2 pndc = clip.xy / clip.w;
    float2 prevUV = float2(pndc.x * 0.5 + 0.5, 0.5 - pndc.y * 0.5);
    if (any(prevUV < 0.0) || any(prevUV > 1.0)) return float4(cur, 1.0);
    // Variance clipping (the moment-based box, never a min/max clamp): the
    // splat layer is sparse, most pixels catching a photon only some frames,
    // so a min/max box of the current neighborhood collapses to a point
    // wherever this frame landed nothing and crushes the history there every
    // frame; the pattern then flickers at its raw single-frame churn forever.
    // The mean-and-sigma box scales itself: wide where the splats are noisy so
    // the average can build, tight where the layer is smooth. 5x5, the sparse-
    // energy window rule (a 3x3 that catches no splat reads sigma 0 and
    // collapses the box to a point).
    float3 m1 = float3(0.0), m2 = float3(0.0);
    for (int y = -2; y <= 2; y++) {
        for (int x = -2; x <= 2; x++) {
            float3 s = current.sample(samp, in.uv + float2(float(x), float(y)) * texel).rgb;
            m1 += s; m2 += s * s;
        }
    }
    float3 mu = m1 / 25.0;
    float3 sigma = sqrt(max(m2 / 25.0 - mu * mu, 0.0));
    // A still pixel earns a wide box and a longer memory; a moving one falls
    // back to a tight box and the base blend. The 0.75-texel dead band keeps
    // sub-pixel jitter from reading as motion.
    float motion = length((in.uv - prevUV) / texel);
    float still = 1.0 - saturate((motion - 0.75) / 1.5);
    float gamma = mix(1.0, 6.0, still);
    float3 boxLo = mu - gamma * sigma;
    float3 boxHi = mu + gamma * sigma;
    float3 rawHist = history.sample(samp, prevUV).rgb;
    // Clip toward the box center rather than clamp per component (a clamp
    // collects rejected history in the box corners and tints it).
    float3 center = 0.5 * (boxHi + boxLo);
    float3 extent = 0.5 * (boxHi - boxLo) + 1e-5;
    float3 off = rawHist - center;
    float3 unit = fabs(off / extent);
    float ma = max(max(unit.x, unit.y), unit.z);
    float3 hist = (ma > 1.0) ? center + off / ma : rawHist;
    float alphaEff = 1.0 - (1.0 - alpha) * mix(1.0, 0.25, still);
    float3 resolved = mix(cur, hist, alphaEff);
    // Variance for the feedback loop: luminance distance between the frames,
    // normalized softly so a bright flicker saturates instead of exploding.
    float lc = dot(cur, float3(0.2126, 0.7152, 0.0722));
    float lh = dot(rawHist, float3(0.2126, 0.7152, 0.0722));
    float v = fabs(lc - lh) / (0.25 + max(lc, lh));
    return float4(resolved, saturate(v));
}
