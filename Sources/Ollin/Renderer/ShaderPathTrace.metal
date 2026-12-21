// The offline path-traced export (`--path-traced`): a compute kernel that integrates
// each pixel by tracing full light paths through the frame's mesh scene (physically
// soft shadows from the area lights, color bleeding between surfaces, mirror-in-mirror
// reflections at any depth, and a thin-lens depth of field), accumulating deterministic
// samples into a float sum the composite fragment then draws into the geometry pass in
// place of the raster mesh batches. Headless only (the export paths); the live window
// keeps the raster pipeline untouched. The scene arrives exactly as the reflection/GI/
// caustics traces read it: the per-frame acceleration structure over the solid mesh
// batches, the flat world-space vertex buffer, the per-geometry base-vertex offsets,
// plus a parallel per-geometry `OllinMaterial` table (the accel build breaks its
// coalesced runs where the batch finish changes, so a hit resolves its full material).
//
// Conventions, chosen so the traced frame reads as the same scene the raster path
// draws (same units, same lights, same environment exposure):
// - A punctual light's `color` is intensity-premultiplied with no distance falloff
//   (the raster rule). The physically-based finish shades it through the same
//   D·Vis·F microfacet terms the lit fragment uses; the legacy finishes (standard/
//   toon/gooch) shade it as the raster's un-normalized Lambert (albedo · color · N·L),
//   so a default-material scene keeps its brightness.
// - An area light's `color` is the emitting surface's radiance and falls off
//   physically; next-event samples of the panel's own surface produce the soft
//   shadow the raster's LTC shading implies.
// - The environment is sampled through the same equirect at the same
//   normalization-times-intensity scale the skybox and IBL use; with no environment,
//   a ray that leaves the scene picks up the flat ambient, so the ambient term
//   becomes a physical sky. A *primary* miss contributes nothing: the backdrop the
//   frame draws behind the composite (skybox or clear color) is what shows there.
// - Sampling is a pure function of (pixel, sample index, bounce): the same export
//   command produces byte-identical frames, the house determinism rule.
//
// Implemented from the published techniques: the GGX distribution of visible normals
// for specular sampling, the balance of lobe probabilities for the combined estimator,
// Russian roulette for unbiased termination, a counter-based integer hash for the
// sample stream, and a ray cone carried along the path for the footprint the
// environment is read at (see ATTRIBUTION.md's Techniques list).

// What this segment builds on. The resolver reads each one in ahead of this file
// and only once, so the segment list itself carries no order (see ShaderIncludes).
#include "Shader3D.metal"
#include "ShaderEffects.metal"
#include "ShaderIBL.metal"

#if OLLIN_RT_SHADOWS

// MARK: - Sample stream

// Counter-based 4D integer hash: mixes (pixel x, pixel y, sample, dimension) into
// four decorrelated 32-bit words. Pure, stateless, deterministic.
static inline uint4 ollin_pt_hash4(uint4 v) {
    v = v * 1664525u + 1013904223u;
    v.x += v.y * v.w; v.y += v.z * v.x; v.z += v.x * v.y; v.w += v.y * v.z;
    v ^= v >> 16;
    v.x += v.y * v.w; v.y += v.z * v.x; v.z += v.x * v.y; v.w += v.y * v.z;
    return v;
}

// The brightness weights every pixel statistic here reads (the grain filter's and the
// adaptive stop's), so the two measure the same quantity.
constant float3 ollin_pt_luma = float3(0.2126, 0.7152, 0.0722);

// Add one contribution to a sample's radiance. With `bound` set, the light is held
// to `limit` in its brightest channel, scaled down whole so its color holds, and the
// luma taken off is counted in `dropped`, which the kernel sums per pixel so the
// frame can say what share of its light the bound took. The host sets the bound
// (`PathTracing.maxBounceLight`, `--pt-clamp`) and the sites apply it to light that
// has scattered at least twice on its way to the eye: an emitter or the environment
// met two or more scatters out, and a light strategy run at a vertex past the first
// scatter (a thin pane crossed straight is no scatter, so it moves nothing into the
// bound). What one scattering shows, a lamp in a mirror, a window on a
// glossy floor, is direct light and keeps its value; measured on a scene of two
// thousand polished beads mirroring a lit studio, bounding that too took half the
// frame's light for under a decibel. A hot source caught two bounces out every few
// hundred samples is what a pixel's grain is made of on such a scene, and no count
// brings it down; bounded, the sample's spread falls to what the stop can read and
// the grain filter can smooth, at the cost of the light the bound takes, which is a
// bias and is reported.
static inline void ollin_pt_add(thread float3 &radiance, thread float &dropped,
                                float3 L, bool bound, float limit) {
    if (bound) {
        float peak = max(L.x, max(L.y, L.z));
        if (peak > limit) {
            float3 kept = L * (limit / peak);
            dropped += dot(L - kept, ollin_pt_luma);
            L = kept;
        }
    }
    radiance += L;
}

// Four uniform floats in [0,1) for one (pixel, sample, dimension) tuple.
static inline float4 ollin_pt_rand4(uint2 gid, uint sampleIndex, uint dim) {
    uint4 h = ollin_pt_hash4(uint4(gid.x, gid.y, sampleIndex, dim));
    // The top 24 bits, which a float holds exactly: a whole word times 2^-32
    // rounds to 1 for its top 128 values.
    return float4(h >> 8u) * (1.0 / 16777216.0);
}

// An orthonormal basis around `n` (the branchless frame-from-vector form).
static inline void ollin_pt_basis(float3 n, thread float3 &t, thread float3 &b) {
    float s = n.z >= 0.0 ? 1.0 : -1.0;
    float a = -1.0 / (s + n.z);
    float c = n.x * n.y * a;
    t = float3(1.0 + s * n.x * n.x * a, s * c, -s * n.x);
    b = float3(c, s + n.y * n.y * a, -n.y);
}

// Cosine-weighted hemisphere direction about `n` (pdf = cosθ/π).
static inline float3 ollin_pt_cosine_dir(float3 n, float2 u) {
    float3 t, b;
    ollin_pt_basis(n, t, b);
    float r = sqrt(u.x);
    float phi = 6.28318530718 * u.y;
    float3 d = float3(r * cos(phi), r * sin(phi), sqrt(max(0.0, 1.0 - u.x)));
    return normalize(t * d.x + b * d.y + n * d.z);
}

// Sample the GGX distribution of visible normals: `wo` is the outgoing direction in
// the local (tangent, bitangent, normal) frame, `a` the linear roughness α. Returns a
// half-vector in the same frame whose induced full-lobe pdf is G1(wo)·D / (4·|wo·n|).
static inline float3 ollin_pt_sample_vndf(float3 wo, float a, float2 u) {
    float3 vh = normalize(float3(a * wo.x, a * wo.y, wo.z));
    float lensq = vh.x * vh.x + vh.y * vh.y;
    float3 T1 = lensq > 0.0 ? float3(-vh.y, vh.x, 0.0) * rsqrt(lensq) : float3(1.0, 0.0, 0.0);
    float3 T2 = cross(vh, T1);
    float r = sqrt(u.x);
    float phi = 6.28318530718 * u.y;
    float t1 = r * cos(phi);
    float t2 = r * sin(phi);
    float s = 0.5 * (1.0 + vh.z);
    t2 = (1.0 - s) * sqrt(max(0.0, 1.0 - t1 * t1)) + s * t2;
    float3 nh = t1 * T1 + t2 * T2 + sqrt(max(0.0, 1.0 - t1 * t1 - t2 * t2)) * vh;
    return normalize(float3(a * nh.x, a * nh.y, max(0.0, nh.z)));
}

// Smith masking for one direction (the G1 the visible-normal pdf carries).
static inline float ollin_pt_smith_g1(float NoV, float a) {
    float a2 = a * a;
    return 2.0 * NoV / max(NoV + sqrt(a2 + (1.0 - a2) * NoV * NoV), 1e-6);
}

// Exact (unpolarized) dielectric Fresnel reflectance for one interface. `cosI` is
// the incident cosine against the microfacet normal (>= 0), `eta` the relative
// index n_incident / n_transmitted along the ray (entering glass from air: 1/ior;
// leaving: ior). Returns 1 past the critical angle (total internal reflection).
static inline float ollin_pt_fresnel_dielectric(float cosI, float eta) {
    float sin2T = eta * eta * max(0.0, 1.0 - cosI * cosI);
    if (sin2T >= 1.0) return 1.0;
    float cosT = sqrt(1.0 - sin2T);
    float rPerp = (eta * cosI - cosT) / max(eta * cosI + cosT, 1e-6);
    float rParl = (cosI - eta * cosT) / max(cosI + eta * cosT, 1e-6);
    return 0.5 * (rPerp * rPerp + rParl * rParl);
}

// MARK: - Scene radiance

// The environment's radiance along `dir`, in display-linear units: the equirect at
// the frame's rotation times the normalization-times-intensity scale (the skybox /
// IBL exposure), or the flat ambient when no environment is bound.
// Both strategies of the pair read the tracer's filtered copy at the level the
// cone reaches along the direction read (`ollin_pt_env_lod`, 0 for a flat mirror
// seen pinhole-sharp): the continuation at its miss, and the environment's draw at
// the level the continuation would take along the drawn direction. The backdrop
// reads the original at the table's level.
static inline float3 ollin_pt_env(float3 dir, constant OllinLighting &light,
                                  constant OllinPathTraceUniforms &pt,
                                  texture2d<float> equirect, float lod) {
    if (light.iblEnabled == 0) return pt.miss.rgb;
    constexpr sampler s(filter::linear, mip_filter::linear,
                        s_address::repeat, t_address::clamp_to_edge);
    float cs = cos(light.iblRotation), sn = sin(light.iblRotation);
    float3x3 rot = float3x3(float3(cs, 0.0, -sn), float3(0.0, 1.0, 0.0), float3(sn, 0.0, cs));
    return equirect.sample(s, ollin_ibl_equirect_uv(rot * dir), level(lod)).rgb
         * light.iblIntensity;
}

// MARK: - Environment importance sampling
//
// A bright environment feature (a sun, a studio window) sampled only through the
// surface's own lobe is the classic firefly source: most directions miss it, the
// rare one that hits carries enormous radiance. The standard cure is to also sample
// the environment *by its own brightness* (a two-level table over the equirect's
// luminance, latitude-weighted) and combine the two strategies with the power
// heuristic, so each direction is credited to whichever strategy finds it reliably.
// The tables share one float buffer: [H] row-marginal CDF, [H·W] per-row conditional
// CDFs, [H·W] the resulting solid-angle pdf per cell. Built once per environment.

// Reduce the equirect to the table grid's latitude-weighted luminance (the CPU
// builds the CDFs from this; the sin weight is the equirect's area element).
kernel void ollin_pt_env_reduce(uint2 gid [[thread_position_in_grid]],
                                constant uint4 &dims [[buffer(0)]],
                                device float *lum [[buffer(1)]],
                                texture2d<float> equirect [[texture(0)]]) {
    if (gid.x >= dims.x || gid.y >= dims.y) return;
    constexpr sampler s(filter::linear, mip_filter::linear,
                        s_address::repeat, t_address::clamp_to_edge);
    float2 uv = (float2(gid.x, gid.y) + 0.5) / float2(dims.x, dims.y);
    float lod = max(0.0, log2(float(equirect.get_width()) / float(dims.x)));
    float3 c = equirect.sample(s, uv, level(lod)).rgb;
    float sinT = sin(3.14159265 * uv.y);
    lum[gid.y * dims.x + gid.x] =
        max(dot(c, float3(0.2126, 0.7152, 0.0722)), 0.0) * sinT + 1e-6;
}

// The tracer's own copy of the environment, its mip chain weighted by latitude:
// the equirect's plain box chain averages texels by uv area, so a coarse level
// weighs the poles as if they were as wide as the equator, and a read at the top
// levels, which is what a wide footprint asks for (a defocused polished bead, a
// surface seen at its rim), came out 6% dark on the bundled interior (exact to a
// tenth of a percent through level 6, measured). Each level here averages its four
// source texels by the sine of their own latitude, so every level's mean over
// directions is the base level's. One dispatch per level, `dims` the destination
// level's size (xy) and the source level's (zw, which clamps the read where a
// 2:1 chain's last levels are a single row); the base level is a plain copy.
kernel void ollin_pt_env_mip(uint2 gid [[thread_position_in_grid]],
                             constant uint4 &dims [[buffer(0)]],
                             texture2d<float, access::read> source [[texture(0)]],
                             texture2d<float, access::write> level [[texture(1)]]) {
    if (gid.x >= dims.x || gid.y >= dims.y) return;
    uint2 s0 = min(uint2(gid.x * 2u, gid.y * 2u), uint2(dims.z - 1u, dims.w - 1u));
    uint2 s1 = min(s0 + 1u, uint2(dims.z - 1u, dims.w - 1u));
    float w0 = sin(3.14159265 * (float(s0.y) + 0.5) / float(dims.w));
    float w1 = sin(3.14159265 * (float(s1.y) + 0.5) / float(dims.w));
    float4 sum = (source.read(s0) + source.read(uint2(s1.x, s0.y))) * w0
               + (source.read(uint2(s0.x, s1.y)) + source.read(s1)) * w1;
    level.write(sum / max(2.0 * (w0 + w1), 1e-6), gid);
}

// Draw one direction from the environment's own distribution: binary-search the row
// marginal, then the row's conditional, remap the residuals inside the cell (free
// stratification), and return the equirect-space direction plus its solid-angle pdf.
static inline float3 ollin_pt_env_sample(float2 u, uint W, uint H,
                                         const device float *tables,
                                         thread float &pdf) {
    uint lo = 0, hi = H - 1;
    while (lo < hi) { uint mid = (lo + hi) >> 1; if (tables[mid] < u.x) lo = mid + 1; else hi = mid; }
    uint row = lo;
    const device float *cond = tables + H + row * W;
    uint clo = 0, chi = W - 1;
    while (clo < chi) { uint mid = (clo + chi) >> 1; if (cond[mid] < u.y) clo = mid + 1; else chi = mid; }
    uint col = clo;
    float m0 = row > 0 ? tables[row - 1] : 0.0;
    float fv = (u.x - m0) / max(tables[row] - m0, 1e-9);
    float c0 = col > 0 ? cond[col - 1] : 0.0;
    float fu = (u.y - c0) / max(cond[col] - c0, 1e-9);
    float2 uv = float2((float(col) + clamp(fu, 0.0, 1.0)) / float(W),
                       (float(row) + clamp(fv, 0.0, 1.0)) / float(H));
    pdf = tables[H + H * W + row * W + col];
    return ollin_ibl_equirect_dir(uv);
}

// The environment strategy's pdf for an arbitrary world direction (the other half
// of the power heuristic). `rot` is the same rotation the radiance sample applies.
static inline float ollin_pt_env_pdf(float3 worldDir, float3x3 rot, uint W, uint H,
                                     const device float *tables) {
    float2 uv = ollin_ibl_equirect_uv(rot * worldDir);
    uint col = min(uint(uv.x * float(W)), W - 1);
    uint row = min(uint(uv.y * float(H)), H - 1);
    return tables[H + H * W + row * W + col];
}

// MARK: - The ray cone
//
// A pixel is a bundle of rays, not one, and the environment a bounced ray brings back
// is what that bundle sees: on a curved polished surface a pixel's footprint spans a
// range of normals, so its reflections fan out over a cone of directions wider than
// the pixel itself, by twice the normal's turn across the footprint. One sample reads
// one direction of that cone, and where the environment holds a small lamp the
// samples that land on it are the fireflies a count never settles: two thousand
// polished beads fourteen pixels wide, each mirroring a lit studio, read 21 dB from
// their own thousand-sample render at 128, every strategy's weight already right.
// The cure is to read the environment at the footprint the pixel integrates, the
// same prefiltering the surface maps already get: a cone (a width and a spread
// angle) travels with the ray, widens by the pixel's own angle per unit of travel,
// and at each reflection by the surface's curvature under the footprint; the
// environment is then read at the mip whose texel matches the cone's solid angle
// beside the sampled lobe's own. A flat mirror seen pinhole-sharp keeps a cone under
// a texel and reads the base level, byte for byte what it read before.
//
// The curvature is the mean of the three edge curvatures the triangle's vertex
// normals imply, which is exact on a sphere (the signed radius of the circle through
// two vertices with their normals); the cone's spread grows by twice the curvature
// times the footprint, foreshortened by the arrival angle. A thin lens starts the
// cone at the opening's full width, converging to the pixel's footprint at the focus
// distance and spreading past it (the width goes through zero at the focus, so its
// magnitude is the circle of confusion), and the opening's angular size from the
// focus plane joins the spread in quadrature at the read, which is the blur an
// in-focus flat mirror shows of the far scene behind it. Signed throughout: a
// concave surface narrows the cone. The footprint is an underestimate where the
// bundle is anisotropic (the three curvatures are averaged, never bounded), which is
// the side a Monte Carlo tracer wants, since the samples still average what the
// filter leaves. Only the environment reads use the cone's curvature; the surface
// maps keep their footprint of pixel width plus spread times distance.

// The mean edge curvature of the hit triangle, in world units, signed so a convex
// surface (normals fanning apart) is positive. `base` is the triangle's first vertex
// in the flat buffer; a copy's vertices are in its mesh's own space and take the
// copy's placement (positions by the object-to-world transform, normals by its
// inverse transpose, which is the world-to-object transform's transpose, as the hit
// fetch applies it). The viewed side decides the sign: a back face is concave.
static inline float ollin_pt_curvature(thread intersection_query<triangle_data, instancing> &q,
                                       const device OllinMeshVertex *verts,
                                       uint base, bool copied, bool backface) {
    float3 P0 = verts[base].position.xyz;
    float3 P1 = verts[base + 1u].position.xyz;
    float3 P2 = verts[base + 2u].position.xyz;
    float3 N0 = verts[base].normal.xyz;
    float3 N1 = verts[base + 1u].normal.xyz;
    float3 N2 = verts[base + 2u].normal.xyz;
    if (copied) {
        float4x3 o2w = q.get_committed_object_to_world_transform();
        float4x3 w2o = q.get_committed_world_to_object_transform();
        P0 = o2w * float4(P0, 1.0);
        P1 = o2w * float4(P1, 1.0);
        P2 = o2w * float4(P2, 1.0);
        N0 = normalize(float3(dot(w2o[0], N0), dot(w2o[1], N0), dot(w2o[2], N0)));
        N1 = normalize(float3(dot(w2o[0], N1), dot(w2o[1], N1), dot(w2o[2], N1)));
        N2 = normalize(float3(dot(w2o[0], N2), dot(w2o[1], N2), dot(w2o[2], N2)));
    }
    float3 e01 = P1 - P0, e12 = P2 - P1, e20 = P0 - P2;
    float k = (dot(N1 - N0, e01) / max(dot(e01, e01), 1e-12)
             + dot(N2 - N1, e12) / max(dot(e12, e12), 1e-12)
             + dot(N0 - N2, e20) / max(dot(e20, e20), 1e-12)) * (1.0 / 3.0);
    return backface ? -k : k;
}

// The cone widened by a lobe a direction was drawn from: the sample stands for the
// solid angle one over its pdf (filtered importance sampling's footprint), folded
// into the spread in quadrature as the full angle of a disc of that solid angle,
// the sign kept. A delta lobe adds nothing; a cosine lobe opens the cone to the
// hemisphere. Carried in the cone rather than read once, the footprint also reaches
// the next curved surface, where its width is what the curvature fans out.
static inline float ollin_pt_widen(float spread, float pdf) {
    float lobe = 2.0 * sqrt(1.0 / (3.14159265 * max(pdf, 1e-12)));
    float s = sqrt(spread * spread + lobe * lobe);
    return spread < 0.0 ? -s : s;
}

// The mip an environment read takes: the cone's solid angle (its spread with the
// lens opening's angle in quadrature, as a cone's, so a spread past a hemisphere
// saturates at the sphere) plus `omegaExtra`, a footprint not yet folded into the
// cone, over the equirect's mean texel, halved in log2 for a level. The read goes
// no coarser than the level whose cell is a sixteenth of the turn (22.5 degrees,
// level 6 of a 1024-wide chain): past that the sample no longer stands for its own
// direction, since the lobe's Fresnel and cosine vary across the cell while the
// read averages the room before they weigh it, and a bead field under a lens read
// 9 percent bright between its beads at the chain's top against 2 at this cell,
// for 2 percent more spread (measured).
static inline float ollin_pt_env_lod(float coneSpread, float lensSpread, float omegaExtra,
                                     texture2d<float> equirect) {
    float texels = float(equirect.get_width()) * float(equirect.get_height());
    float omegaTexel = 2.0 * 3.14159265 * 3.14159265 / max(texels, 1.0);
    float spread = sqrt(coneSpread * coneSpread + lensSpread * lensSpread);
    float omega = 2.0 * 3.14159265 * (1.0 - cos(min(0.5 * spread, 3.14159265))) + omegaExtra;
    float top = min(float(equirect.get_num_mip_levels()) - 1.0,
                    log2(max(float(equirect.get_width()) / 16.0, 1.0)));
    return clamp(0.5 * log2(omega / omegaTexel), 0.0, max(top, 0.0));
}

// The power heuristic (exponent 2): credits a direction to whichever sampling
// strategy finds it with the higher probability, keeping the sum of both
// estimators unbiased while killing each one's weak-case variance.
static inline float ollin_pt_mis(float pdfThis, float pdfOther) {
    float a = pdfThis * pdfThis;
    return a / max(a + pdfOther * pdfOther, 1e-12);
}

// One surface interaction: the fetched hit plus its resolved per-geometry material.
struct OllinPTHit {
    OllinRTSurface s;      // world position, shading normal, albedo, metal, rough
    OllinMaterial mat;     // the batch finish (emissive, f0, shading model, …)
    bool physical;         // shading model 3: microfacet lobes; else Lambert only
    float3 Ng;             // the geometric (pre-map-bend) normal, ray-facing: the
                           // ray machinery (epsilon offsets, the below-horizon
                           // check) keeps it while shading uses the bent `s.N`,
                           // the raster's own detail-vs-position split
    bool copied;           // a copy of an instanced draw, so it is outside the
                           // mesh-light table and its glow takes full weight
    float3 energyComp;     // multiple-scattering energy compensation for the
                           // specular lobe (`ollin_pbr_energy_comp`), priced once
                           // per hit since the view side is fixed there; 1 for a
                           // legacy finish, so it multiplies as a no-op
    float3 bodyKeep;       // the share the matte body keeps, one minus the lobe's
                           // directional albedo at the same fixed view
                           // (`ollin_pbr_lobe_albedo`), priced with it; 1 for a
                           // legacy finish
};

// Next-event visibility with glass in the scene: walk the shadow segment hit by
// hit, passing through transmissive geometry with its tint (the surface color and
// transmitted fraction at a crossing into a solid or through a thin pane, plus the
// Beer-Lambert interior loss while inside one) and stopping dead at the first
// opaque surface. The pass-through is a straight line: a shadow ray cannot refract
// (the bent path to the light is the caustics domain), so this is the standard
// shadow-ray approximation that turns a glass object's shadow from an opaque
// silhouette into tinted light. With no transmissive geometry in the frame the
// cheap any-hit ray answers instead (the `anyTransmission` gate).
static inline float3 ollin_pt_transmittance(float3 origin, float3 target, float eps,
                                            instance_acceleration_structure accel,
                                            const device OllinMeshVertex *verts,
                                            const device uint *geoOffsets,
                                            const device OllinMaterial *geoMats,
                                            bool anyTransmission) {
    if (!anyTransmission) {
        intersection_params p = ollin_rt_params(true);
        return float3(traceShadowRay(origin, target, eps, accel, p));
    }
    float3 tint = float3(1.0);
    float3 span = target - origin;
    float total = length(span);
    float3 dir = span / max(total, 1e-5);
    float3 o = origin;
    float remaining = total - eps;
    float4 medium = float4(0.0);   // rgb = the entered solid's attenuation color,
                                   // w = its attenuation distance (0 = not inside)
    for (int i = 0; i < 8; i++) {
        ray r;
        r.origin = o;
        r.direction = dir;
        r.min_distance = eps;
        r.max_distance = remaining;
        intersection_query<triangle_data, instancing> q;
        if (!ollin_rt_query(q, r, accel)) break;
        OllinMaterial m = geoMats[ollin_rt_hit_lookup(geoOffsets,
                                                      q.get_committed_instance_id(),
                                                      q.get_committed_geometry_id()).mat];
        if (m.shadingModel != 3 || m.transmission <= 0.0) return float3(0.0);
        bool backface = false;
        OllinRTSurface s = ollin_rt_fetch_surface(q, verts, geoOffsets, o, dir, backface);
        float d = q.get_committed_distance();
        if (medium.w > 0.0)
            tint *= pow(max(medium.rgb, float3(1e-4)), d / medium.w);
        if (m.thickness > 0.0) {
            // A solid's boundary: the crossing into it carries the tint (the exit
            // does not, or a slab would tint twice), and the interior segment
            // between the two is what the Beer term above just priced.
            if (!backface) {
                tint *= s.albedo * m.transmission;
                medium = m.attenuation;
            } else {
                medium = float4(0.0);
            }
        } else {
            // A thin pane, one sheet: what its face does not reflect passes, at the
            // index the continuation crosses it with, so a light seen through it
            // here and the same light a path finds past it come out the same.
            float F = ollin_pt_fresnel_dielectric(max(abs(dot(dir, s.N)), 1e-4),
                                                  1.0 / max(m.ior, 1e-3));
            tint *= s.albedo * (m.transmission * (1.0 - F));
        }
        o = o + dir * (d + eps);
        remaining -= d + eps;
        if (remaining <= eps) break;
    }
    return tint;
}

// The bindless per-geometry surface-map set (the CPU writes the textures' GPU
// resource IDs at the same per-slot 8-byte stride; Metal reads the struct as an
// argument buffer, which is the one form a texture may take in device memory).
// Unbound slots carry the white stand-in: the base slot's sample is then the
// multiply identity, and every other slot is read only behind its gate in the
// geometry's `OllinMaterial` (`normalScale`, `mrGate`, `occlusionStrength`,
// `emissive.w`), so a stand-in never reaches a term it would bend.
struct OllinPTTexEntry {
    texture2d<float> base;        // base color (sRGB view)
    texture2d<float> normalMap;   // tangent-space normal map (data view)
    texture2d<float> mr;          // metallic-roughness (data; roughness g, metallic b)
    texture2d<float> occlusion;   // occlusion (data; r channel)
    texture2d<float> emissive;    // emissive (sRGB view)
};

// What the surface-map resolve hands back beside the mutated hit: the surface's
// own glow (the emissive factor times its map) and the occlusion ramp that dims
// the hit's environment share.
struct OllinPTMapped {
    float3 emissive;
    float3 selfEmissive;   // the surface's own color times `emissiveIntensity`
    float ao;
    float4 tangent;        // the interpolated vertex tangent (w = the bitangent's
                           // handedness) where the mesh draws through a pipeline that
                           // carries one in the raster, a surface-mapped mesh; zero
                           // elsewhere, which is what tells the hologram's grating to
                           // take the same world-derived frame the lit fragment takes
};

// The per-map mip level: the shared ray-cone footprint (`lodBias`, texel-density
// free) plus each texture's own resolution term, so maps of different sizes read
// the footprint-matched level of their own chain.
static inline float ollin_pt_map_lod(float lodBias, texture2d<float> tex) {
    return max(lodBias + 0.5 * log2(float(tex.get_width()) * float(tex.get_height())), 0.0);
}

// The hit's surface-map resolve, the raster surface-mapped fragment's reads at a
// traced hit: fetch the triangle's uvs (and tangent frame) from the flat mesh
// buffer and sample the geometry's bound maps, composing exactly as the raster
// does: the base color multiplies the baked vertex tint, a normal map bends the
// shading normal through the interpolated tangent frame (the bitangent rebuilt
// as sign · cross(N, T), one normalize at the end), a metallic-roughness map's
// g/b channels multiply the composed finish factors, an occlusion map builds the
// 1 + strength·(ao − 1) ramp, and an emissive map multiplies the factor. A
// triplanar geometry projects its base color and normal map by world position
// instead (the same function the raster fragment runs; its lod-less reads land
// on the base level, which is where a mipless image texture reads in the raster
// too). The mip elsewhere follows the ray cone: the footprint a pixel's cone has
// grown to at this distance, over the triangle's own texel density, the standard
// texture-LOD scheme for a ray that has no screen-space derivatives.
//
// A surface map read at a traced hit, through the material's own address mode
// (`OllinMaterial.uvWrap`: 0 clamp, 1 repeat, 2 mirrored repeat), at the ray
// cone's mip. Samplers are compile-time objects, so the mode is a select between
// three of them; clamp is the zero, so a material that says nothing reads exactly
// as it did. Raster parity: the live view picks the same three modes.
static inline float4 ollin_pt_sample_map(texture2d<float> tex, float2 uv,
                                         float lod, float wrap) {
    constexpr sampler sClamp(filter::linear, mip_filter::linear, address::clamp_to_edge);
    constexpr sampler sTile(filter::linear, mip_filter::linear, address::repeat);
    constexpr sampler sMirror(filter::linear, mip_filter::linear, address::mirrored_repeat);
    if (wrap >= 1.5) { return tex.sample(sMirror, uv, level(lod)); }
    if (wrap >= 0.5) { return tex.sample(sTile, uv, level(lod)); }
    return tex.sample(sClamp, uv, level(lod));
}

// Mutates the hit's albedo, shading normal, and metal/rough in place; `h.Ng`
// keeps the geometric (pre-bend) normal for the ray machinery, the raster's own
// split (a map is surface *detail*, not surface *position*). The bend runs on
// the raw interpolated frame and flips to the viewed side after, so a back face
// shows the same relief mirrored to its side.
static inline OllinPTMapped ollin_pt_apply_maps(thread OllinPTHit &h,
                                                thread intersection_query<triangle_data, instancing> &q,
                                                const device OllinMeshVertex *verts,
                                                const device uint *geoOffsets,
                                                const device OllinPTTexEntry *geoTextures,
                                                float3 rayDir, bool backface,
                                                float coneWidth, float3 worldOrigin) {
    OllinPTMapped out;
    out.emissive = h.mat.emissive.rgb;
    out.selfEmissive = float3(0.0);
    out.ao = 1.0;
    out.tangent = float4(0.0);
    // One lookup for both halves: which material slot the hit uses (its own
    // geometry's for a plain mesh, its run's for a copy), and where its triangle
    // begins. A copy's slot carries the map gates down, so the reads below are
    // the ones its raster draw makes: none.
    OllinRTHit hit = ollin_rt_hit_lookup(geoOffsets, q.get_committed_instance_id(),
                                         q.get_committed_geometry_id());
    OllinPTTexEntry maps = geoTextures[hit.mat];
    if (h.mat.triplanar > 0.0) {
        // The raster's cut applies here too: a triplanar mesh projects its base
        // color and normal map only, so the uv-mapped reads below never run.
        float3 raw = backface ? -h.s.N : h.s.N;
        TriplanarSurface tri = ollin_triplanar_surface(h.s.P, h.mat.triplanarPhase.xyz, raw,
                                                       h.mat.triplanar, h.mat.normalScale,
                                                       maps.base, maps.normalMap);
        h.s.albedo *= tri.color.rgb;
        if (h.mat.normalScale > 0.0) h.s.N = backface ? -tri.normal : tri.normal;
        return out;
    }
    uint base = hit.base + q.get_committed_primitive_id() * 3u;
    OllinMeshVertex a = verts[base + 0u];
    OllinMeshVertex b = verts[base + 1u];
    OllinMeshVertex c = verts[base + 2u];
    float2 bc = q.get_committed_triangle_barycentric_coord();
    float3 w = float3(1.0 - bc.x - bc.y, bc.x, bc.y);
    float2 uv = a.uv * w.x + b.uv * w.y + c.uv * w.z;
    float twoWorld = length(cross(b.position.xyz - a.position.xyz,
                                  c.position.xyz - a.position.xyz));
    float2 e1 = b.uv - a.uv, e2 = c.uv - a.uv;
    float uvTwoArea = abs(e1.x * e2.y - e1.y * e2.x);
    float lodBias = -1000.0;    // no uv density (a degenerate mapping): base level
    if (twoWorld > 1e-9 && uvTwoArea > 0.0) {
        lodBias = 0.5 * log2(uvTwoArea / twoWorld)
                + log2(max(coneWidth, 1e-6) / max(abs(dot(h.s.N, rayDir)), 1e-3));
    }
    float wrap = h.mat.uvWrap;
    h.s.albedo *= ollin_pt_sample_map(maps.base, uv,
                                      ollin_pt_map_lod(lodBias, maps.base), wrap).rgb;
    if (h.mat.normalScale > 0.0 || h.mat.mrGate > 0.0 || h.mat.occlusionStrength > 0.0
        || h.mat.emissive.w > 0.0) {
        out.tangent = float4(a.tangent) * w.x + float4(b.tangent) * w.y
                    + float4(c.tangent) * w.z;
    }
    if (h.mat.normalScale > 0.0) {
        float3 gn = a.normal.xyz * w.x + b.normal.xyz * w.y + c.normal.xyz * w.z;
        float4 tangent = float4(a.tangent) * w.x + float4(b.tangent) * w.y
                       + float4(c.tangent) * w.z;
        float3 t = tangent.xyz;
        float3 bt = cross(gn, t) * tangent.w;
        float3 nmS = ollin_pt_sample_map(maps.normalMap, uv,
            ollin_pt_map_lod(lodBias, maps.normalMap), wrap).xyz * 2.0 - 1.0;
        nmS.xy *= h.mat.normalScale;
        float3 bent = t * nmS.x + bt * nmS.y + gn * nmS.z;
        float bentLen = length(bent);
        if (bentLen > 1e-6) h.s.N = (backface ? -1.0 : 1.0) * (bent / bentLen);
    }
    if (h.mat.mrGate > 0.0) {
        // The composed finish factors times the sampled channels (the finish
        // table carries the drawing-state × mesh-material product for a gated
        // geometry, which is what the raster's per-pixel resolve multiplies).
        float4 mr = ollin_pt_sample_map(maps.mr, uv,
                                        ollin_pt_map_lod(lodBias, maps.mr), wrap);
        h.s.rough = clamp(h.mat.roughness * mr.g, 0.045, 1.0);
        h.s.metal = clamp(h.mat.metallic * mr.b, 0.0, 1.0);
    }
    if (h.mat.occlusionStrength > 0.0) {
        float occ = ollin_pt_sample_map(maps.occlusion, uv,
            ollin_pt_map_lod(lodBias, maps.occlusion), wrap).r;
        out.ao = 1.0 + h.mat.occlusionStrength * (occ - 1.0);
    }
    if (h.mat.emissive.w > 0.0) {
        out.emissive *= ollin_pt_sample_map(maps.emissive, uv,
            ollin_pt_map_lod(lodBias, maps.emissive), wrap).rgb;
    }
    // The surface glowing in its own color, priced on the albedo after the base
    // map has multiplied it, so a traced hit glows in the same color the raster
    // fragment does. Kept apart from the factor: the mesh-light table weighs
    // only the factor, so this share is never sampled as a light and is
    // credited whole where a path finds it (unbiased, the copy rule).
    if (h.mat.emissiveIntensity > 0.0) {
        out.selfEmissive = h.mat.emissiveIntensity * h.s.albedo;
    }
    return out;
}

// The share of the light the matte body under a physically based lobe keeps: one minus
// the lobe's directional albedo at the hit's view, the film's reflectance standing in
// for the bare one where a film colors the lobe (the raster's rule). Priced wherever the
// hit's energy compensation is, at the roughness the lobe shades with.
static inline float3 ollin_pt_body_keep(OllinPTHit h, texture2d<float> brdfLUT, float3 F0,
                                        float NoV) {
    if (h.mat.thinFilm > 0.0) {
        F0 = ollin_pbr_film_f0(F0, NoV, h.mat.thinFilm, h.mat.thinFilmThickness,
                               h.mat.thinFilmIor);
    }
    return float3(1.0) - ollin_pbr_lobe_albedo(brdfLUT, F0, NoV, h.s.rough);
}

// Evaluate the surface's reflectance for light arriving from `wi` seen from `wo`
// (both away from the surface), *without* the raster parity fold: the physically-
// based finish returns the microfacet BRDF value, a legacy finish returns albedo/π.
static inline float3 ollin_pt_bsdf(OllinPTHit h, float3 wo, float3 wi) {
    float NoL = dot(h.s.N, wi);
    float NoV = dot(h.s.N, wo);
    if (NoL <= 0.0 || NoV <= 0.0) return float3(0.0);
    if (!h.physical) return h.s.albedo * (1.0 / 3.14159265);
    float3 hv = normalize(wo + wi);
    float NoH = max(dot(h.s.N, hv), 0.0);
    float VoH = max(dot(wo, hv), 0.0);
    float3 F0 = mix(float3(h.mat.f0), h.s.albedo, h.s.metal);
    float D = ollin_pbr_D_GGX(NoH, h.s.rough);
    float Vis = ollin_pbr_V_SmithGGX(max(NoV, 1e-4), NoL, h.s.rough);
    float3 F = ollin_pbr_F_Schlick(VoH, F0);
    // A thin film colors what this surface reflects, here as in the raster path, so a
    // filmed material carries its color into an offline frame too. Inert at strength 0.
    if (h.mat.thinFilm > 0.0) {
        F = ollin_pbr_film_F(F, F0, NoV, h.mat.thinFilm,
                             h.mat.thinFilmThickness, h.mat.thinFilmIor);
    }
    float3 spec = D * Vis * F * h.energyComp;
    float3 diff = h.bodyKeep * (1.0 - h.s.metal) * h.s.albedo * (1.0 / 3.14159265);
    return diff + spec;
}

// The probability of picking the specular lobe when continuing a path off this
// surface. One definition shared by the sampler and the pdf, or the estimator biases.
static inline float ollin_pt_spec_prob(OllinPTHit h) {
    if (!h.physical) return 0.0;
    float3 F0 = mix(float3(h.mat.f0), h.s.albedo, h.s.metal);
    return clamp(h.s.metal + (1.0 - h.s.metal) * (F0.x + F0.y + F0.z) * (2.0 / 3.0),
                 0.05, 1.0);
}

// The lobe strategy's solid-angle pdf for an arbitrary direction: the probability-
// weighted mix of the visible-normal and cosine pdfs (a legacy finish is cosine
// only). The continuation sampler and both power-heuristic sides all read this one
// function, which is what keeps the combined estimator unbiased.
static inline float ollin_pt_bsdf_pdf(OllinPTHit h, float3 wo, float3 wi) {
    float NoL = dot(h.s.N, wi);
    if (NoL <= 0.0) return 0.0;
    float pdfDiff = NoL * (1.0 / 3.14159265);
    if (!h.physical) return pdfDiff;
    float NoV = max(dot(h.s.N, wo), 1e-4);
    float a = h.s.rough * h.s.rough;
    float3 hv = normalize(wo + wi);
    float NoH = max(dot(h.s.N, hv), 0.0);
    float pdfSpec = ollin_pt_smith_g1(NoV, a) * ollin_pbr_D_GGX(NoH, h.s.rough)
                  / (4.0 * NoV);
    float p = ollin_pt_spec_prob(h);
    return p * pdfSpec + (1.0 - p) * pdfDiff;
}

// Next-event estimation over the frame's emissive *meshes*: draw one triangle from
// the power CDF, one uniform point on it, and add its glow through the surface's
// reflectance, priced by the area-to-solid-angle pdf and credited against the lobe
// strategy with the power heuristic (a continuation ray can land on the same
// surface, so the two strategies split the light the way the environment pair
// does). Emission is two-sided, matching the constant term a direct hit adds.
static inline float3 ollin_pt_mesh_light(OllinPTHit h, float3 wo, float eps,
                                         instance_acceleration_structure accel,
                                         const device OllinMeshVertex *verts,
                                         const device uint *geoOffsets,
                                         const device OllinMaterial *geoMats,
                                         const device OllinPTEmissiveTri *emTris,
                                         const device OllinPTTexEntry *geoTextures,
                                         constant OllinPathTraceUniforms &pt,
                                         float4 u) {
    uint n = uint(pt.meshLights.x);
    uint lo = 0, hi = n - 1;
    while (lo < hi) { uint mid = (lo + hi) >> 1; if (emTris[mid].cdf < u.x) lo = mid + 1; else hi = mid; }
    OllinPTEmissiveTri e = emTris[lo];
    OllinMeshVertex A = verts[e.tri];
    OllinMeshVertex B = verts[e.tri + 1u];
    OllinMeshVertex C = verts[e.tri + 2u];
    float su = sqrt(u.y);
    float b1 = (1.0 - u.z) * su, b2 = u.z * su;   // uniform over the triangle
    float3 p = A.position.xyz * (1.0 - su) + B.position.xyz * b1 + C.position.xyz * b2;
    float3 ng = cross(B.position.xyz - A.position.xyz, C.position.xyz - A.position.xyz);
    float twoArea = length(ng);
    if (twoArea <= 1e-9) return float3(0.0);
    ng /= twoArea;
    float3 toL = p - h.s.P;
    float dist2 = dot(toL, toL);
    if (dist2 <= eps * eps) return float3(0.0);
    float3 wi = toL * rsqrt(dist2);
    float NoL = dot(h.s.N, wi);
    if (NoL <= 0.0) return float3(0.0);
    float cosL = abs(dot(ng, wi));                // two-sided emitter
    if (cosL <= 1e-4) return float3(0.0);
    float3 Le = geoMats[e.geo].emissive.rgb;
    // The selection ran by the *factor's* power, so the pdf stays the factor's
    // (which is what keeps the reverse weight at a BSDF-found hit computable
    // with no lookup); an emissive map only modulates what the sample carries,
    // and its texels never exceed 1, so the pdf's support covers the glow.
    float lum = dot(Le, float3(0.2126, 0.7152, 0.0722));
    if (lum <= 0.0) return float3(0.0);
    if (geoMats[e.geo].emissive.w > 0.0) {
        float2 uvL = A.uv * (1.0 - su) + B.uv * b1 + C.uv * b2;
        Le *= ollin_pt_sample_map(geoTextures[e.geo].emissive, uvL, 0.0,
                                  geoMats[e.geo].uvWrap).rgb;
    }
    float areaPdf = lum / pt.meshLights.y;        // uniform-in-power: luminance / total
    float pdfSA = areaPdf * dist2 / cosL;
    float3 vis = ollin_pt_transmittance(h.s.P + h.Ng * eps, p, eps, accel,
                                        verts, geoOffsets, geoMats,
                                        pt.meshLights.z > 0.5);
    if (all(vis <= float3(0.0))) return float3(0.0);
    float3 f = ollin_pt_bsdf(h, wo, wi);
    float w = ollin_pt_mis(pdfSA, ollin_pt_bsdf_pdf(h, wo, wi));
    return f * Le * vis * (NoL * cosL / (dist2 * areaPdf)) * w;
}

// MARK: - The look layer
//
// A finish's look is a picture of the light, not a transport of it. The lit fragment
// paints cel bands, a warm-cool ramp, a highlight, a rainbow sheen, flakes, a glow
// through the body, a rim, and a grating's rainbow over a surface by formulas of its
// own, and a sketch is tuned on that picture. So the trace draws the same formulas
// wherever the camera sees the surface: head on, through glass, and in a reflection,
// which is every vertex a path reaches before it has scattered off a matte lobe (a
// *look vertex*). The light terms in them take the traced visibility in place of a
// shadow map, so a highlight is shadowed, tinted through glass, and blurred by the
// lens like the body under it. Past a matte scatter the surface is its plain body
// again: light that bounces off a toon ball onto the floor carries the ball's color
// and nothing of its bands, its rim, or its sheen, which is what keeps a room of
// stylized surfaces from feeding itself (a rim and a rainbow add light of their
// own in the lit fragment, and here they add it to the picture alone).
//
// Whether a finish has any look to draw. A finish with none (the default material,
// a physically-based one with no grating and no layer) never enters the branches
// below, and takes the plain sum alone.
static inline bool ollin_pt_has_look(OllinMaterial m) {
    return m.shadingModel == 1 || m.shadingModel == 2
        || (m.shadingModel != 3 && m.specular > 0.0)
        || (m.shadingModel == 3 && m.grating.x > 0.0)
        || m.iridescence > 0.0 || m.sparkleColor.a > 0.0
        || m.rimColor.a > 0.0 || m.subsurfaceColor.a > 0.0;
}

// How much of a light behind a surface reaches it through the body the surface
// belongs to: the glow of a wax or jade form is that light, and a shadow ray from the
// lit side would be stopped by the form itself in every frame. The walk starts just
// under the surface and runs toward the light. Nothing in the way (a leaf, a sheet)
// passes it whole; a back face is the body's own far side, and from there on the
// ordinary shadow walk decides, so another object between the body and the light
// still shadows the glow; a front face first is something standing inside the body.
static inline float3 ollin_pt_through(float3 P, float3 Ng, float3 target, float eps,
                                      instance_acceleration_structure accel,
                                      const device OllinMeshVertex *verts,
                                      const device uint *geoOffsets,
                                      const device OllinMaterial *geoMats,
                                      bool anyTransmission) {
    float3 o = P - Ng * eps;
    float3 span = target - o;
    float total = length(span);
    float3 dir = span / max(total, 1e-5);
    ray r;
    r.origin = o;
    r.direction = dir;
    r.min_distance = eps * 0.05;
    r.max_distance = max(total - eps, eps);
    intersection_query<triangle_data, instancing> q;
    if (!ollin_rt_query(q, r, accel)) return float3(1.0);
    bool backface = false;
    OllinRTSurface s = ollin_rt_fetch_surface(q, verts, geoOffsets, o, dir, backface);
    if (!backface) return float3(0.0);
    return ollin_pt_transmittance(s.P, target, eps, accel, verts, geoOffsets, geoMats,
                                  anyTransmission);
}

// The layers of a look that no one light owns, added once at a look vertex after the
// light list has run: the warm-cool ramp, the glow through the body, the rainbow
// sheen (the plain view-angle one and the drifting film), the flakes, and the rim.
// `incoming` is the light the list found reaching the surface (the flat ambient plus
// each light's shadowed share), which the sheen and the flakes scale by, and
// `sssAccum` the light the list found coming through the body. KEPT IN STEP BY HAND
// with the tail of `meshLitColor`: these are its formulas, and the table in
// `TracedLookTests` holds each traced finish to its raster twin.
static inline float3 ollin_pt_look_layers(OllinPTHit h, float3 wo,
                                          constant OllinLighting &light,
                                          float3 incoming, float3 sssAccum,
                                          float3 keyToLight) {
    OllinMaterial m = h.mat;
    float3 n = h.s.N;
    float3 add = float3(0.0);
    if (m.shadingModel == 2) {
        float t = dot(n, keyToLight) * 0.5 + 0.5;
        add += mix(m.goochCool.rgb, m.goochWarm.rgb, t) * h.s.albedo;
    }
    if (m.subsurfaceColor.a > 0.0) {
        add += m.subsurfaceColor.a * m.subsurfaceColor.rgb * h.s.albedo * sssAccum;
    }
    float NoV = clamp(dot(n, wo), 0.0, 1.0);
    if (m.iridescence > 0.0) {
        float fres = pow(1.0 - NoV, 3.0);
        float irrad = dot(incoming, float3(0.299, 0.587, 0.114));
        if (m.iridescenceFlow > 0.0) {
            float cell = m.flowDrift.w;
            float3 q = h.s.P / cell + m.flowDrift.xyz;
            float t = m.iridescencePhase;
            float3 d1 = float3(0.12 * t, -0.30 * t, 0.0);
            float3 d2 = float3(-0.22 * t, -0.50 * t, 0.09 * t);
            // The swirl repeats every 1,280 cells, which its drift is started over by:
            // 1.2 and 2.3 times that are whole periods of the noise.
            float wa = ollin_tiled_fbm(q * 1.2 + d1, 128.0) * 2.0 - 1.0;
            float wb = ollin_tiled_fbm(q * 1.2 + d1 + float3(4.7, 9.1, 2.3), 128.0) * 2.0 - 1.0;
            float wm = ollin_tiled_fbm(q * 2.3 + d2 + float3(wa, wb, 0.5 * (wa - wb)) * 3.2, 128.0) * 2.0 - 1.0;
            float head = 0.5 - 0.5 * clamp(n.y, -1.0, 1.0);
            float d = m.iridescenceScale
                    * max(0.18 + 1.1 * head * head
                              + m.iridescenceFlow * (0.35 * wa + 0.55 * wm), 0.0);
            float3 rate = float3(1.0, 1.2146, 1.4513);
            float3 wave = 0.5 - 0.5 * cos(6.2831853 * d * rate);
            float coh = exp(-0.18 * d);
            float3 filmC = mix(float3(0.5), wave, coh);
            float body = mix(0.35, 1.0, fres);
            add += m.iridescence * body * filmC * (0.15 + 0.85 * irrad);
        } else {
            float phase = fres * m.iridescenceScale;
            float3 rainbow = 0.5 + 0.5 * cos(6.2831853 * (phase + float3(0.0, 0.3333, 0.6667)));
            add += m.iridescence * fres * rainbow * (0.15 + 0.85 * irrad);
        }
    }
    if (m.sparkleColor.a > 0.0) {
        float cell = m.sparkleCells.w;
        float3 q = h.s.P / cell + m.sparklePart.xyz;
        float3 rnd = hash33(ollin_wrapped_cell(floor(q) + m.sparkleCells.xyz, 1048576.0));
        float soft = max(0.05, 0.26 / m.sparkleSize);
        float mask = smoothstep(0.5, 0.5 - soft, length(fract(q) - 0.5));
        float3 flakeN = normalize(n + (rnd * 2.0 - 1.0) * 0.7);
        float align = clamp(dot(flakeN, wo), 0.0, 1.0);
        float flash = pow(align, m.sparkleSharpness)
                    + 0.18 * pow(align, m.sparkleSharpness * 0.12);
        float irrad = dot(incoming, float3(0.299, 0.587, 0.114));
        add += m.sparkleColor.a * 1.6 * flash * mask * m.sparkleColor.rgb
             * (0.15 + 0.85 * irrad);
    }
    if (m.rimColor.a > 0.0) {
        add += m.rimColor.a * pow(1.0 - NoV, m.rimSharpness) * m.rimColor.rgb;
    }
    return add;
}

// Next-event estimation over the frame's light list: for each light, pick the point
// the surface would see, trace one visibility ray, and add the light's contribution
// through the surface's reflectance. A light that declines to throw a shadow
// (`Light.castsShadow == false`, packed in `shaping.w`) skips that ray and lights
// the surface through every occluder, which is what the raster does with it: a fill
// exists to open the shadow side, and the export must show the picture the sketch
// composed. Punctual kinds keep the raster conventions
// (intensity-premultiplied color, no distance falloff, the spot cone, IES/cookie
// shaping); area kinds sample their real surface, which is where the physically
// soft shadows come from. Visibility runs through the transparent walk, so glass
// between a surface and a light passes tinted light instead of an opaque shadow.
static inline float3 ollin_pt_direct(OllinPTHit h, float3 wo, float eps,
                                     instance_acceleration_structure accel,
                                     constant OllinLighting &light,
                                     uint2 gid, uint sampleIndex, uint dim,
                                     texture2d_array<float> iesProfiles,
                                     texture2d_array<float> cookies,
                                     const device OllinMeshVertex *verts,
                                     const device uint *geoOffsets,
                                     const device OllinMaterial *geoMats,
                                     bool anyTransmission,
                                     // A look vertex of a finish that has a look (see
                                     // *The look layer* above). False runs the plain sum
                                     // below and none of the look's branches.
                                     bool look,
                                     // The hit's own roughness, before the light list's
                                     // widening: the width of the grating's lobe.
                                     float lookRough,
                                     // The surface's tangent where its raster draw
                                     // carries one, else zero (the grating's frame).
                                     float4 tangent,
                                     // The area lights' two tables: a cel band and a
                                     // highlight under a panel are the panel's whole
                                     // integrals, as the lit fragment reads them.
                                     texture2d<float> ltcMat, texture2d<float> ltcAmp) {
    float3 direct = float3(0.0);
    if (light.lightCount <= 0 && !look) return direct;
    float3 origin = h.s.P + h.Ng * eps;
    int model = h.mat.shadingModel;
    // The stylized body and its highlight belong to the three older shading models;
    // the physically-based one keeps its lobes and only gains the grating.
    bool styled = look && model != 3;
    float specStrength = styled ? h.mat.specular : 0.0;
    float sharpness = max(h.mat.specularSharpness, 1.0);
    float bands = max(h.mat.toonBands, 1.0);
    bool wantsSSS = look && h.mat.subsurfaceColor.a > 0.0;
    bool wantsIncoming = look && (h.mat.iridescence > 0.0 || h.mat.sparkleColor.a > 0.0);
    float grating = (look && model == 3) ? h.mat.grating.x : 0.0;
    float3 gratingT = float3(0.0);
    float gratingSigma = 0.0;
    if (grating > 0.0) {
        float3 gratingB;
        ollin_surface_frame(h.s.N, tangent, h.mat.grating.z, h.mat.grating.w,
                            gratingT, gratingB);
        gratingSigma = 0.02 + 0.25 * lookRough * lookRough;
    }
    // The highlight under a panel: the lit fragment maps the exponent onto the
    // microfacet lobe of the same width and scales that lobe's integral over the
    // panel by the strength.
    float roughEq = clamp(sqrt(sqrt(2.0 / (sharpness + 2.0))), 0.045, 1.0);
    float3 incoming = light.ambient.rgb;
    float3 sssAccum = float3(0.0);
    float3 keyToLight = float3(0.0, 1.0, 0.0);
    bool haveKey = false;
    for (int i = 0; i < light.lightCount; i++) {
        OllinLight L = light.lights[i];
        // The warm-cool ramp turns on the first light that reaches the surface,
        // whichever way the surface faces it.
        if (look && model == 2 && !haveKey) {
            bool reaches = L.kind == 0 || L.position.w <= 0.0
                || ollin_light_reach(length(L.position.xyz - h.s.P), L.position.w) > 0.0;
            if (reaches) {
                keyToLight = (L.kind == 0) ? L.direction.xyz
                                           : normalize(L.position.xyz - h.s.P);
                haveKey = true;
            }
        }
        if (L.kind <= 2) {
            // Punctual: one ray to the light (or along a directional's axis).
            float3 toLight = (L.kind == 0) ? L.direction.xyz
                                           : normalize(L.position.xyz - h.s.P);
            float NoL = dot(h.s.N, toLight);
            // A light behind the surface matters to the glow through the body alone.
            bool front = NoL > 0.0;
            if (!front && !wantsSSS) continue;
            float atten = 1.0;
            if (L.kind == 2) {
                atten = smoothstep(L.cosOuter, L.cosInner, dot(-toLight, L.direction.xyz));
                if (atten <= 0.0) continue;
            }
            // Outside its own reach a light gives nothing, in the trace as in the raster.
            if (L.kind != 0 && L.position.w > 0.0) {
                atten *= ollin_light_reach(length(L.position.xyz - h.s.P), L.position.w);
                if (atten <= 0.0) continue;
            }
            ollin_apply_light_shaping(L, light, toLight, h.s.P, iesProfiles, cookies);
            float3 target = (L.kind == 0) ? h.s.P + toLight * 1e6 : L.position.xyz;
            float3 vis = float3(1.0);
            if (L.shaping.w < 0.5) {                 // this light throws
                if (front) {
                    vis = ollin_pt_transmittance(origin, target, eps, accel,
                                                 verts, geoOffsets, geoMats,
                                                 anyTransmission);
                } else {
                    vis = ollin_pt_through(h.s.P, h.Ng, target, eps, accel,
                                           verts, geoOffsets, geoMats, anyTransmission);
                }
                if (all(vis <= float3(0.0))) continue;
            }
            if (front && !styled) {
                // Raster parity: the physically-based finish shades the premultiplied
                // color through the microfacet BRDF; a legacy finish keeps the raster's
                // un-normalized Lambert (albedo · color · N·L, no 1/π).
                float3 f = h.physical ? ollin_pt_bsdf(h, wo, toLight)
                                      : h.s.albedo;
                direct += f * L.color.rgb * vis * (NoL * atten);
                if (grating > 0.0) {
                    // The grating's rainbow: the half-vector sum's component along the
                    // grooves picks the wavelength each order sends this way, reflected
                    // by the surface's own Fresnel and faded in at the terminator.
                    float3 hv = normalize(toLight + wo);
                    float3 F0 = mix(float3(h.mat.f0), h.s.albedo, h.s.metal);
                    float3 F = ollin_pbr_F_Schlick(max(dot(wo, hv), 0.0), F0);
                    if (h.mat.thinFilm > 0.0) {
                        F = ollin_pbr_film_F(F, F0, saturate(dot(h.s.N, wo)), h.mat.thinFilm,
                                             h.mat.thinFilmThickness, h.mat.thinFilmIor);
                    }
                    float gu = abs(dot(toLight + wo, gratingT));
                    float3 rainbow = ollin_grating_color(gu, h.mat.grating.y, gratingSigma, light);
                    direct += rainbow * F * L.color.rgb * vis
                            * (0.5 * grating * atten * smoothstep(0.0, 0.15, NoL));
                }
            } else if (front) {
                // The stylized body, by the lit fragment's own formulas: cel bands on
                // the diffuse and the highlight snapped to a blob, or the highlight
                // alone over a warm-cool ramp, or Lambert with the highlight beside it.
                float3 hv = normalize(toLight + wo);
                float specRaw = pow(max(dot(h.s.N, hv), 0.0), sharpness);
                if (model == 1) {
                    float d = ceil(NoL * bands) / bands;
                    float spec = (specRaw > 0.5) ? specStrength : 0.0;
                    direct += vis * (atten * (L.color.rgb * h.s.albedo * d
                                              + L.specular.rgb * spec));
                } else if (model == 2) {
                    direct += vis * (atten * (L.specular.rgb * (specRaw * specStrength)));
                } else {
                    direct += vis * (atten * (L.color.rgb * h.s.albedo * NoL
                                              + L.specular.rgb * (specRaw * specStrength)));
                }
            }
            if (front && wantsIncoming) incoming += L.color.rgb * vis * (NoL * atten);
            if (wantsSSS) {
                sssAccum += L.color.rgb * vis
                          * (atten * ollin_sss_translucency(wo, toLight, h.s.N));
            }
        } else {
            // Area (rect / disk / tube): sample one point on the emitting surface.
            float4 u = ollin_pt_rand4(gid, sampleIndex, dim + uint(i));
            float3 p, lightN;
            float area;
            if (L.kind == 3) {                       // rect: uniform over the panel
                float2 q = u.xy * 2.0 - 1.0;
                p = L.position.xyz + L.axisA.xyz * (q.x * L.axisA.w)
                                   + L.axisB.xyz * (q.y * L.axisB.w);
                lightN = L.direction.xyz;
                area = 4.0 * L.axisA.w * L.axisB.w;
            } else if (L.kind == 4) {                // disk: concentric over the face
                float r = sqrt(u.x), phi = 6.28318530718 * u.y;
                p = L.position.xyz + L.axisA.xyz * (r * cos(phi) * L.axisA.w)
                                   + L.axisB.xyz * (r * sin(phi) * L.axisB.w);
                lightN = L.direction.xyz;
                area = 3.14159265 * L.axisA.w * L.axisB.w;
            } else {                                 // tube: a point on the facing line
                float3 axis = L.axisA.xyz;
                p = L.position.xyz + axis * ((u.x * 2.0 - 1.0) * L.axisA.w);
                // A diffuse cylinder radiates like its silhouette ribbon (length ×
                // diameter) turned toward the receiver: emit from the surface point
                // nearest the receiver, with the ribbon's area, so the tube's total
                // light matches its physical output rather than its full skin.
                float3 toRecv = h.s.P - p;
                float3 radial = normalize(toRecv - axis * dot(toRecv, axis));
                p += radial * L.axisB.w;
                lightN = radial;
                area = 2.0 * L.axisA.w * 2.0 * L.axisB.w;
            }
            float3 toL = p - h.s.P;
            float dist2 = max(dot(toL, toL), 1e-6);
            float3 wi = toL * rsqrt(dist2);
            float NoL = dot(h.s.N, wi);
            bool front = NoL > 0.0;
            // A cel band and a highlight under a panel are the panel's whole
            // integrals in the lit fragment (the exact diffuse one, banded, and the
            // fitted one of the highlight's lobe), which no one sample holds.
            bool tabled = styled && light.ltcEnabled != 0
                       && (model == 1 || specStrength > 0.0);
            if (!front && !wantsSSS && !tabled) continue;
            // The reach, measured from the panel's center as the raster measures it.
            float within = 1.0;
            if (L.position.w > 0.0) {
                within = ollin_light_reach(length(L.position.xyz - h.s.P), L.position.w);
                if (within <= 0.0) continue;
            }
            float cosL = dot(-wi, lightN);
            if (L.direction.w > 0.5) cosL = abs(cosL);   // two-sided panel
            bool facing = cosL > 0.0;
            if (!facing && !tabled) continue;
            float3 vis = float3(1.0);
            if (facing && L.shaping.w < 0.5) {       // this light throws
                if (front) {
                    vis = ollin_pt_transmittance(origin, p, eps, accel,
                                                 verts, geoOffsets, geoMats,
                                                 anyTransmission);
                } else {
                    vis = ollin_pt_through(h.s.P, h.Ng, p, eps, accel,
                                           verts, geoOffsets, geoMats, anyTransmission);
                }
            }
            if (tabled) {
                // Both are the fragment's own numbers, so an unshadowed band is flat
                // and an unshadowed highlight is the window's to the last bit, with
                // no grain. The sample only says whether its point on the panel is
                // hidden: the shadow is the share of the panel's points this surface
                // cannot see. A point the surface faces away from says nothing about
                // a shadow and counts as seen.
                float NoVt = saturate(dot(h.s.N, wo));
                float2 ltcUV = ollin_ltc_uv(roughEq, NoVt);
                float4 lt1 = ltcMat.sample(ollinLTCSampler, ltcUV, level(0.0));
                float4 lt2 = ltcAmp.sample(ollinLTCSampler, ltcUV, level(0.0));
                float3x3 Minv = float3x3(float3(lt1.x, 0.0, lt1.y),
                                         float3(0.0,  1.0, 0.0),
                                         float3(lt1.z, 0.0, lt1.w));
                float diffI = 0.0, specI = 0.0;
                ollin_ltc_light(L, h.s.N, wo, h.s.P, Minv, ltcAmp, diffI, specI);
                float3 whole = L.specular.rgb * (specI * lt2.x * specStrength);
                if (model == 1) {
                    whole += h.s.albedo * L.color.rgb * (ceil(saturate(diffI) * bands) / bands);
                }
                float3 seenShare = (front && facing) ? vis : float3(1.0);
                direct += whole * seenShare * within;
            }
            if (!facing || all(vis <= float3(0.0))) continue;
            if (!front) {
                // The glow through the body under a panel: what the sample pours on
                // the far side, seen against the light.
                float back = pow(max(dot(wo, -wi), 0.0), 3.0);
                sssAccum += L.color.rgb * vis
                          * (back * (-NoL) * cosL * area / dist2 * within * (1.0 / 3.14159265));
                continue;
            }
            if (!styled) {
                float3 f = ollin_pt_bsdf(h, wo, wi);
                direct += f * L.color.rgb * vis * (NoL * cosL * area / dist2 * within);
            } else if (model == 0 || (model == 1 && !tabled)) {
                // The matte body under the highlight, sampled as any matte body is.
                direct += h.s.albedo * L.color.rgb * vis
                        * (NoL * cosL * area / dist2 * within * (1.0 / 3.14159265));
            }
            if (wantsIncoming) {
                incoming += L.color.rgb * vis
                          * (NoL * cosL * area / dist2 * within * (1.0 / 3.14159265));
            }
        }
    }
    if (look) direct += ollin_pt_look_layers(h, wo, light, incoming, sssAccum, keyToLight);
    return direct;
}

// MARK: - The trace kernel

// One thread per pixel; each dispatch integrates `window.w` samples starting at
// `window.z` and adds their radiance (rgb) and hit (a) one sample at a time onto the
// running accumulation, so the composite's divide by the count yields the mean. The
// first dispatch also writes the primary depth (the pixel-center pinhole hit,
// projected), which is what lets the un-traced 3D kinds raster over the composite
// correctly.
//
// The sums grow sample by sample from the value the texture already holds, never as
// a chunk total added at the end: the host cuts the sample range into dispatches by
// GPU time, and a sum grouped by those cuts rounds differently from one grouped
// another way, so the frame's last bits would follow the clock. Added in sample
// order from the running value, the rounding is the same whatever the cuts, which is
// what lets the adaptive stop below read a threshold off the sums and still render
// the same bytes every run.
//
// Adaptive sampling (`adaptive.x > 0`): from the first check on, a dispatch runs
// over the compacted list of open pixels rather than the grid (`open.x` entries, one
// thread each), so a settled pixel costs no lane at all; a dispatch over the grid
// would keep a settled pixel's lane busy for as long as any pixel in its SIMD group
// still traces, and the time saved would be a fraction of the samples saved. Every
// sample also adds the square of the brightness the viewer would see (the radiance's
// luma on a hit, the backdrop's behind a miss), the backdrop luma it saw behind
// misses, and one to the pixel's own count, in `stats`, which is what the
// convergence check below reads.
kernel void ollin_pt_trace(uint2 lane [[thread_position_in_grid]],
                           constant OllinPathTraceUniforms &pt [[buffer(0)]],
                           constant OllinLighting &light [[buffer(1)]],
                           instance_acceleration_structure accel [[buffer(3)]],
                           const device OllinMeshVertex *verts [[buffer(6)]],
                           const device uint *geoOffsets [[buffer(7)]],
                           const device OllinMaterial *geoMats [[buffer(9)]],
                           const device float *envTables [[buffer(10)]],
                           const device OllinPTEmissiveTri *emTris [[buffer(11)]],
                           const device OllinPTTexEntry *geoTextures [[buffer(12)]],
                           texture2d<float, access::read_write> accum [[texture(0)]],
                           texture2d<float, access::read_write> depthOut [[texture(1)]],
                           texture2d<float> equirect [[texture(2)]],
                           texture2d_array<float> iesProfiles [[texture(3)]],
                           texture2d_array<float> cookies [[texture(4)]],
                           texture2d<float, access::read_write> guideColor [[texture(5)]],
                           texture2d<float, access::read_write> guideSurface [[texture(6)]],
                           // The split-sum BRDF LUT, for the specular lobe's
                           // multiple-scattering energy compensation (`ollin_pbr_ess`);
                           // baked before the first dispatch, never a stand-in.
                           texture2d<float> brdfLUT [[texture(7)]],
                           // Adaptive sampling: each pixel's own statistics (a
                           // one-pixel stand-in under a fixed count), and the list of
                           // open pixels a compacted dispatch runs over (each entry
                           // y * width + x; unread by a dispatch over the grid).
                           texture2d<float, access::read_write> stats [[texture(8)]],
                           const device uint *openList [[buffer(13)]],
                           // The tracer's own copy of the equirect, its mip chain
                           // weighted by latitude (`ollin_pt_env_mip`), read at the
                           // footprint's level by both strategies of the pair; the
                           // backdrop reads the original.
                           texture2d<float> equirectFiltered [[texture(9)]],
                           // The area lights' two tables: a cel band and a
                           // highlight under a panel are the panel's whole integrals,
                           // as the lit fragment reads them (see `ollin_pt_direct`).
                           texture2d<float> ltcAmp [[texture(10)]],
                           texture2d<float> ltcMat [[texture(11)]]) {
    uint2 gid = lane;
    if (pt.open.x > 0u) {
        if (lane.x >= pt.open.x) return;
        uint packed = openList[lane.x];
        gid = uint2(packed % pt.window.x, packed / pt.window.x);
    } else if (gid.x >= pt.window.x || gid.y >= pt.window.y) {
        return;
    }
    bool adaptive = pt.adaptive.x > 0.0;
    // The bound on what one bounce may add to a sample (0 = none).
    float bounceLimit = pt.cone.z;
    bool bounded = bounceLimit > 0.0;
    // Whether the frame carries the earlier frames' samples (`ollin_pt_reuse`),
    // which wants every pixel's own count in the statistics layer.
    bool reusing = pt.open.y > 0u;
    bool keepsStats = adaptive || bounded || reusing;
    float eps = pt.cameraPosition.w;
    uint maxDepth = max(pt.counts.y, 1u);
    // Environment importance sampling is on when the tables were built (counts.z
    // carries their grid width; a flat-ambient scene skips it, and the lobe
    // strategy alone integrates a uniform field exactly).
    bool envSampling = pt.counts.z > 0 && light.iblEnabled != 0;
    // The denoiser's guide layers are filled only when the export asks to be
    // denoised; with the flag down the two textures are a one-pixel stand-in.
    bool wantsGuides = pt.meshLights.w > 0.5;
    float csR = cos(light.iblRotation), snR = sin(light.iblRotation);
    float3x3 envRot = float3x3(float3(csR, 0.0, -snR), float3(0.0, 1.0, 0.0),
                               float3(snR, 0.0, csR));
    float3x3 envRotInv = transpose(envRot);

    // The camera frame: unproject the pixel through the inverse view-projection, so
    // perspective, orthographic, and intrinsic projections all ray-generate the same
    // way (a perspective near point converges on the eye; an orthographic one slides).
    float2 res = float2(pt.window.x, pt.window.y);
    float3 forward = pt.forward.xyz;                  // the view axis, for the focal plane

    // The primary depth, written once (first dispatch): the pixel-center pinhole
    // hit, projected to clip depth. Deterministic, jitter-free, lens-free.
    if (pt.window.z == 0u) {
        float2 ndc = float2((float(gid.x) + 0.5) / res.x * 2.0 - 1.0,
                            1.0 - (float(gid.y) + 0.5) / res.y * 2.0);
        float4 nearH = pt.inverseViewProjection * float4(ndc, OLLIN_DEPTH_NEAR, 1.0);
        float4 farH  = pt.inverseViewProjection * float4(ndc, OLLIN_DEPTH_FAR, 1.0);
        float3 ro = nearH.xyz / nearH.w;
        float3 rd = normalize(farH.xyz / farH.w - ro);
        ray r;
        r.origin = ro;
        r.direction = rd;
        r.min_distance = 0.0;
        r.max_distance = 1e9;
        intersection_query<triangle_data, instancing> q;
        float d = OLLIN_DEPTH_FAR;
        if (ollin_rt_query(q, r, accel)) {
            float3 P = ro + rd * q.get_committed_distance();
            float4 clip = pt.viewProjection * float4(P, 1.0);
            d = clip.w > 0.0 ? clamp(clip.z / clip.w, 0.0, 1.0) : OLLIN_DEPTH_NEAR;
        }
        depthOut.write(float4(d, 0.0, 0.0, 0.0), gid);
    }

    // The running sums, continued from the texture (the first dispatch starts them
    // at zero): radiance and hit count; the guides, which are the first surface's own
    // color and normal (they carry no path noise), how far away it is, and the square
    // of each sample's brightness, which is what lets the denoiser measure the grain
    // it has to remove; and the adaptive statistics.
    bool first = pt.window.z == 0u;
    float4 acc = first ? float4(0.0) : accum.read(gid);
    float4 accColor = (wantsGuides && !first) ? guideColor.read(gid) : float4(0.0);
    float4 accSurface = (wantsGuides && !first) ? guideSurface.read(gid) : float4(0.0);
    float4 accStats = (keepsStats && !first) ? stats.read(gid) : float4(0.0);

    for (uint s = 0; s < pt.window.w; s++) {
        // The sample's place in the pixel's random stream. Under reuse each frame
        // of a sequence takes its own stretch of the stream (`open.z`, the frame's
        // offset), or every frame would retrace the same paths and the carried
        // history would average identical samples.
        uint sampleIndex = pt.window.z + s + pt.open.z;
        uint dim = 0;

        // Camera ray: sub-pixel jitter, then the thin lens when an aperture is set.
        float4 u0 = ollin_pt_rand4(gid, sampleIndex, dim++);
        float2 ndc = float2((float(gid.x) + u0.x) / res.x * 2.0 - 1.0,
                            1.0 - (float(gid.y) + u0.y) / res.y * 2.0);
        float4 nearH = pt.inverseViewProjection * float4(ndc, OLLIN_DEPTH_NEAR, 1.0);
        float4 farH  = pt.inverseViewProjection * float4(ndc, OLLIN_DEPTH_FAR, 1.0);
        float3 ro = nearH.xyz / nearH.w;
        float3 rd = normalize(farH.xyz / farH.w - ro);
        if (pt.lens.x > 0.0) {
            // Thin lens: the focus plane stands `lens.y` from the eye along the view
            // axis, and the ray starts on the near plane, `n` from the eye, so the
            // focus point is `lens.y - n` on from there. The opening sits in the
            // eye's own plane (the eye itself for a perspective camera, the ray's own
            // foot in that plane for an orthographic one, `lens.w`): the origin moves
            // over it, re-aims at the shared focus point, and walks back out to the
            // near plane, so a point `d` from the eye spreads by `R |1 - d / s|` as
            // the raster lens and the thin-lens formula have it. Measured from the
            // near point with the opening there, the focus landed a near plane too
            // far and the blur ran `s / (s - n)` too wide.
            float n = dot(ro - pt.cameraPosition.xyz, forward);
            float t = max(pt.lens.y - n, 1e-3) / max(dot(rd, forward), 1e-4);
            float3 fp = ro + rd * t;
            float3 lt, lb;
            ollin_pt_basis(forward, lt, lb);
            float2 lp;
            if (pt.lens.z >= 2.5) {
                // A bladed iris: the opening is a polygon, so an out-of-focus
                // highlight takes its shape. Pick a wedge, then a point in it,
                // which covers the polygon evenly. The same blade count shapes
                // every lens-flare ghost, so the two agree about the lens.
                //
                // It is the polygon the canvas blur draws (`ollin_dof_aperture`),
                // so one camera gives one highlight either way: as much area as
                // the round opening (n c^2 sin(2 pi / n) / 2 = pi R^2 for the
                // corners' distance c), and turned by the picture rather than by
                // the view axis alone. The first axis is the picture's own right,
                // and a corner sits half a blade and half a turn from it, which
                // points a corner of an odd count at the right for a light behind
                // the focus and at the left for one in front. The second axis may
                // run up or down the picture: the polygon is its own mirror there.
                float blades = pt.lens.z;
                float halfBlade = 3.14159265359 / blades;
                float corner = pt.lens.x
                    * sqrt(3.14159265359 / (blades * sin(halfBlade) * cos(halfBlade)));
                float4 midH  = pt.inverseViewProjection * float4(0.0, 0.0, OLLIN_DEPTH_NEAR, 1.0);
                float4 sideH = pt.inverseViewProjection * float4(1.0, 0.0, OLLIN_DEPTH_NEAR, 1.0);
                float3 across = sideH.xyz / sideH.w - midH.xyz / midH.w;
                across -= forward * dot(across, forward);
                if (dot(across, across) > 1e-20) {
                    lt = normalize(across);
                    lb = cross(forward, lt);
                }
                float walk = u0.z * blades;
                float wedge = floor(walk);
                float along = sqrt(walk - wedge);
                float a0 = 6.28318530718 * wedge / blades + halfBlade + 3.14159265359;
                float a1 = 6.28318530718 * (wedge + 1.0) / blades + halfBlade + 3.14159265359;
                float2 v0 = float2(cos(a0), sin(a0)) * corner;
                float2 v1 = float2(cos(a1), sin(a1)) * corner;
                lp = v0 * (along * (1.0 - u0.w)) + v1 * (along * u0.w);
            } else {
                float lr = sqrt(u0.z) * pt.lens.x;
                float lphi = 6.28318530718 * u0.w;
                lp = float2(lr * cos(lphi), lr * sin(lphi));
            }
            float3 opening = (pt.lens.w > 0.5 ? ro - forward * n : pt.cameraPosition.xyz)
                + lt * lp.x + lb * lp.y;
            rd = normalize(fp - opening);
            ro = opening + rd * (n / max(dot(rd, forward), 1e-4));
        }

        float3 radiance = float3(0.0);
        float3 throughput = float3(1.0);
        float dropped = 0.0;      // the luma the bounce bound took off this sample
        bool covered = false;
        float primaryDist = 0.0;
        float3 eye = ro;
        float3 eyeDir = rd;
        float prevPdf = 0.0;    // the continuation pdf that produced this ray
        bool prevNEE = false;   // whether that ray's vertex ran next-event estimation
        float aoPrev = 1.0;     // the occlusion ramp at the vertex this ray left:
                                // environment light the ray brings back arrives at
                                // that surface, so its miss pickup dims by the same
                                // ramp the vertex's own environment sample did (both
                                // halves of the pairing scale together, which is
                                // what keeps the combined estimator consistent)
        float pathDist = 0.0;   // distance traveled so far (grows the texture ray cone)
        uint straight = 0;      // thin panes crossed so far: a crossing that does not turn
                                // the ray is no scatter, so the light past it is still
                                // seen as directly as it was before it
        float legCarried = 0.0; // the length of this ray's leg before the panes it has
                                // crossed straight, from the vertex that launched it
        // The ray cone (see `ollin_pt_curvature`): the pixel's width at the near
        // plane and its angle per unit of travel, both signed; a thin lens opens the
        // width to the whole opening and turns the spread inward toward the focus
        // distance, and keeps the opening's angle from there for the read.
        float coneWidth = pt.cone.x;
        float coneSpread = pt.cone.y;
        float lensSpread = 0.0;
        if (pt.lens.x > 0.0) {
            lensSpread = 2.0 * pt.lens.x / max(pt.lens.y, 1e-3);
            coneWidth += 2.0 * pt.lens.x;
            coneSpread -= lensSpread;
        }
        float3 firstAlbedo = float3(1.0);   // the first surface's own color, and
        float3 firstNormal = float3(0.0);   // the direction it faces (the guides)
        float4 medium = float4(0.0);   // inside a solid glass body: its attenuation
                                       // color (rgb) + distance (w); w = 0 outside
        float pathDi = -2.0;           // the path's wavelength under dispersion, -1 (red)
                                       // … 1 (blue); -2 = not drawn yet
        bool seen = true;              // no matte scatter yet: the camera sees the next
                                       // surface head on, through glass, or in a
                                       // reflection, so it shows its look (see *The
                                       // look layer*)

        for (uint depth = 0; depth < maxDepth; depth++) {
            ray r;
            r.origin = ro;
            r.direction = rd;
            r.min_distance = (depth == 0) ? 0.0 : eps * 0.05;
            r.max_distance = 1e9;
            intersection_query<triangle_data, instancing> q;
            if (!ollin_rt_query(q, r, accel)) {
                // A bounced ray that leaves the scene picks up the environment (or
                // the flat ambient); a primary miss leaves the pixel to the backdrop.
                // With environment sampling on, the power heuristic hands this
                // strategy only the share the table sample doesn't already carry;
                // after a vertex that ran no next-event pass (glass), the full
                // share lands here.
                if (depth > 0) {
                    float w = (envSampling && prevNEE)
                        ? ollin_pt_mis(prevPdf, ollin_pt_env_pdf(rd, envRot, pt.counts.z,
                                                                 pt.counts.w, envTables))
                        : 1.0;
                    // Filtered importance sampling: read the environment at the mip
                    // whose texel footprint matches what this sample stands for, the
                    // ray cone as the scatters widened it (the sampled lobe's solid
                    // angle, ≈ 1/pdf, folded in at each one), so a rough bounce
                    // integrates a matched blur instead of speckling on lamp texels,
                    // a pixel's worth of a curved mirror reads the cone its
                    // reflections fan over, and a flat mirror seen pinhole-sharp (a
                    // delta lobe, a cone under a texel) stays at the sharp base level.
                    float lod = 0.0;
                    if (light.iblEnabled != 0) {
                        lod = ollin_pt_env_lod(coneSpread, lensSpread, 0.0, equirectFiltered);
                    }
                    ollin_pt_add(radiance, dropped,
                                 throughput * ollin_pt_env(rd, light, pt, equirectFiltered, lod)
                                 * (w * aoPrev),
                                 bounded && depth - straight > 1, bounceLimit);
                }
                break;
            }
            OllinPTHit h;
            bool backface = false;
            h.s = ollin_rt_fetch_surface(q, verts, geoOffsets, ro, rd, backface);
            OllinRTHit lookup = ollin_rt_hit_lookup(geoOffsets, q.get_committed_instance_id(),
                                                    q.get_committed_geometry_id());
            h.mat = geoMats[lookup.mat];
            h.copied = lookup.copied;
            h.physical = h.mat.shadingModel == 3;
            h.energyComp = float3(1.0);
            h.bodyKeep = float3(1.0);
            h.Ng = h.s.N;
            float hitDist = q.get_committed_distance();
            if (depth == 0) { covered = true; primaryDist = hitDist; }
            // How many times the light reaching the eye from here has scattered: the
            // depth less the panes crossed straight on the way.
            uint bounce = depth - straight;
            pathDist += hitDist;
            // The cone at this hit: its width here, and the spread a reflection off
            // this surface adds, twice the curvature times the footprint (the width
            // foreshortened by the arrival angle, held off grazing).
            coneWidth += coneSpread * hitDist;
            float curvature = ollin_pt_curvature(q, verts, lookup.base, h.copied, backface);
            float footprint = abs(coneWidth) / max(abs(dot(h.Ng, rd)), 0.1);
            float spreadGain = 2.0 * curvature * footprint;
            float normalSpread = curvature * footprint * 0.28867513;

            // Inside a solid glass body, the segment just traveled pays its
            // Beer-Lambert absorption (`attenuation` is what white becomes after
            // w units of interior travel; w = 0 means a clear medium).
            if (medium.w > 0.0)
                throughput *= pow(max(medium.rgb, float3(1e-4)), hitDist / medium.w);

            // The surface maps at the hit: the base color (baked tint times the
            // geometry's texture, the white stand-in when untextured), the
            // normal-map bend, the metallic-roughness channels, the occlusion
            // ramp, and the emissive map's modulation of the factor, read at
            // the mip the ray cone's footprint has grown to.
            OllinPTMapped mapped = ollin_pt_apply_maps(h, q, verts, geoOffsets,
                                                       geoTextures, rd, backface,
                                                       pt.cone.x + pt.cone.y * pathDist, light.worldOrigin.xyz);

            // Multiple-scattering energy compensation for the specular lobe, priced
            // once per hit from the same LUT the raster shading reads: the view side
            // of the lobe is fixed here (wo = -rd), so next-event light, mesh-light
            // light, and the continuation weight all carry the one factor through
            // `ollin_pt_bsdf`, and an offline frame recovers the same bounced energy
            // the live frame does. After the maps, whose channels finish the rough
            // and metal this hit shades with.
            if (h.physical) {
                float3 F0ms = mix(float3(h.mat.f0), h.s.albedo, h.s.metal);
                float NoVms = max(dot(h.s.N, -rd), 1e-4);
                h.energyComp = ollin_pbr_energy_comp(
                    F0ms, ollin_pbr_ess(brdfLUT, NoVms, h.s.rough));
                h.bodyKeep = ollin_pt_body_keep(h, brdfLUT, F0ms, NoVms);
            }

            if (depth == 0 && wantsGuides) {
                // What the denoiser separates the light from: the surface's own
                // color, after its maps, so a texture edge stays an edge; and its
                // shading normal, so a crease stays a crease. Mostly transparent
                // glass keeps a color of 1: what shows through it is not its own
                // tint, so dividing the light by that tint would smear the view
                // behind it rather than protect it.
                firstAlbedo = max(h.s.albedo, float3(0.02));
                if (h.mat.transmission > 0.5) firstAlbedo = float3(1.0);
                firstNormal = h.s.N;
            }

            // The glass share of the mix: `transmission` is the fraction of light
            // the surface passes, so that share of the paths takes the dielectric
            // branch below and the rest shades the ordinary opaque surface
            // (a stochastic, weight-free mix).
            bool glassVertex = false;
            float glassPick = 0.0;
            if (h.physical && h.mat.transmission > 0.0) {
                float4 ug = ollin_pt_rand4(gid, sampleIndex, dim++);
                glassVertex = ug.x < h.mat.transmission;
                glassPick = ug.y;
            }

            // The surface's own glow (the factor times its map, resolved above).
            // The mesh-light pass at the previous vertex may already have sampled
            // this surface, so past the first hit its emission is credited through
            // the power heuristic against that strategy (full strength when no
            // next-event pass competed). The reverse pdf prices the *factor*, the
            // basis the selection CDF ran on, exactly as the strategy's own pdf does.
            // A copy is outside the mesh-light table (its triangles are unplaced,
            // and two of the three placement forms never hand the CPU a matrix to
            // weigh them by), so no next-event pass competed for it and its glow
            // is credited whole. It reaches the scene through the paths that find
            // it, which is unbiased but grainier than a plain emissive mesh.
            if (any(mapped.emissive > float3(0.0))) {
                float wE = 1.0;
                float lum = dot(h.mat.emissive.rgb, float3(0.2126, 0.7152, 0.0722));
                if (depth > 0 && prevNEE && !h.copied && pt.meshLights.x > 0.5 && lum > 0.0) {
                    // The geometric normal: the strategy's own pdf prices the
                    // triangle plane, so a normal-map bend must not shift this.
                    // The leg runs from the vertex that aimed at this surface, through
                    // any pane it crossed straight, as that vertex's strategy saw it.
                    float cosL = max(abs(dot(h.Ng, rd)), 1e-4);
                    float leg = legCarried + hitDist;
                    float pdfSA = (lum / pt.meshLights.y) * leg * leg / cosL;
                    wE = ollin_pt_mis(prevPdf, pdfSA);
                }
                ollin_pt_add(radiance, dropped, throughput * mapped.emissive * wE,
                             bounded && bounce > 1, bounceLimit);
            }
            // The surface's own color glowing (`emissiveIntensity`): no
            // next-event strategy ever aims at this share, so it is credited
            // whole wherever a path lands on it.
            if (any(mapped.selfEmissive > float3(0.0))) {
                ollin_pt_add(radiance, dropped, throughput * mapped.selfEmissive,
                             bounded && bounce > 1, bounceLimit);
            }

            if (glassVertex) {
                // The dielectric: sample a microfacet normal from the visible-
                // normal distribution, weigh reflection against refraction by the
                // exact Fresnel, and cross or bounce accordingly (past the critical
                // angle everything reflects). A thin pane (thickness 0) passes the
                // ray straight through, both faces canceling; a solid bends it by
                // Snell's law and enters the Beer-Lambert medium. The estimator
                // weight is the outgoing Smith shadowing alone (the visible-normal
                // pdf cancels the rest), 1 for polished glass, so a clear sphere
                // in a uniform field returns the field exactly. Specular-dominated,
                // so the vertex runs no next-event pass; the next hit or miss takes
                // its light at full weight instead.
                float a = h.s.rough * h.s.rough;
                float4 u = ollin_pt_rand4(gid, sampleIndex, dim++);
                float3 wo = -rd;
                float3 t, b;
                ollin_pt_basis(h.s.N, t, b);
                float3 woT = float3(dot(wo, t), dot(wo, b), dot(wo, h.s.N));
                float3 hT = ollin_pt_sample_vndf(woT, a, u.xy);
                float3 hW = normalize(t * hT.x + b * hT.y + h.s.N * hT.z);
                bool thin = h.mat.thickness <= 0.0;
                // Dispersion: a path is one wavelength, drawn at its first dispersive
                // solid vertex and kept for the rest of its life (the caustics pass's
                // photon model: the index shifts by up to 3% across the spectrum, and
                // the throughput takes that wavelength's tint, red through green to
                // blue, so the ensemble still sums to white). Dispersion-free glass
                // draws no random of its own, so its stream, and its frame, are untouched.
                float ior = h.mat.ior;
                if (h.mat.dispersion > 0.0 && !thin) {
                    if (pathDi < -1.5) {
                        float4 uw = ollin_pt_rand4(gid, sampleIndex, dim++);
                        pathDi = 2.0 * uw.x - 1.0;
                        float3 cf = 4.0 * float3(saturate(-pathDi), 0.5 * (1.0 - fabs(pathDi)),
                                                 saturate(pathDi));
                        throughput *= mix(float3(1.0), cf, h.mat.dispersion);
                    }
                    ior *= 1.0 + 0.03 * h.mat.dispersion * pathDi;
                }
                float eta = (backface && !thin) ? ior : 1.0 / ior;
                float F = ollin_pt_fresnel_dielectric(max(dot(wo, hW), 1e-4), eta);
                float3 wi;
                bool crossed = false;
                if (glassPick < F) {
                    wi = reflect(rd, hW);
                    if (dot(wi, h.s.N) <= 0.0) break;
                } else if (thin) {
                    wi = rd;
                    crossed = true;
                    throughput *= h.s.albedo;      // the pane's tint, one sheet
                } else {
                    wi = refract(rd, hW, eta);
                    if (all(wi == float3(0.0))) {
                        wi = reflect(rd, hW);      // total internal reflection
                        if (dot(wi, h.s.N) <= 0.0) break;
                    } else if (dot(wi, h.s.N) >= 0.0) {
                        break;                     // a grazing microfacet mis-crossed
                    } else {
                        crossed = true;
                        if (!backface) {
                            throughput *= h.s.albedo;    // the crossing in carries the tint
                            medium = h.mat.attenuation;  // and enters the medium
                        } else {
                            medium = float4(0.0);        // the crossing out leaves it
                        }
                    }
                }
                if (!(thin && crossed))
                    throughput *= ollin_pt_smith_g1(max(abs(dot(h.s.N, wi)), 1e-4), a);
                if (!crossed) coneSpread += spreadGain;   // a crossing keeps the cone
                if (crossed) {
                    // A crossing is no scatter. A thin pane passes the ray on
                    // unturned, along the straight line the vertex before it ran
                    // its shadow rays through, so what the ray finds past it is
                    // still that vertex's to share out: its pdf and its pairing
                    // carry on, and so does the leg's length, or the pane would
                    // hand the full share of the light it hides to a lobe whose
                    // strategies already counted it. A solid turns the ray, and
                    // that vertex's shadow rays passed it on the straight line
                    // (`ollin_pt_transmittance`), so the pairing carries on the
                    // same way, the pickup weighed against the table at the
                    // direction the ray leaves with: where the table draws that
                    // direction reliably (a lamp) the straight pass has the light,
                    // where it does not (the room) the bent path has it, and the
                    // light behind a solid is counted once. Taken whole by the bent
                    // path, as it was, a ball behind a block of index 1 read 8%
                    // bright and behind a 0.3 slab of index 1.5 23%; taken whole by
                    // the straight pass instead, a polished ball behind the block
                    // read 42% of itself at 256 samples, since a near-mirror lobe is
                    // light only its own continuation samples well.
                    straight++;
                    legCarried += hitDist;
                } else {
                    prevPdf = 1e6;  // effectively a delta lobe (it widens the cone by nothing)
                    prevNEE = false;
                    legCarried = 0.0;
                }
                if (depth >= 3) {
                    float p = clamp(max(throughput.x, max(throughput.y, throughput.z)),
                                    0.05, 0.95);
                    if (u.w >= p) break;
                    throughput /= p;
                }
                ro = h.s.P + h.Ng * (crossed ? -eps : eps);
                rd = wi;
                continue;
            }

            // Path-space regularization: the light list's evaluation at an
            // *indirectly* seen vertex widens a polished lobe to a modest floor. A
            // listed light is a point the lobe can never sample, so its term has no
            // probability division and no partner, and on a near-mirror surface one
            // sample that happens to align with it spikes by the distribution's full
            // peak (single-pixel glitter no sample count cures); the widened lobe
            // renders the same glint softly. Direct looks (no scatter yet, a pane
            // crossed straight included) and the mirror chains themselves (the
            // continuation below) stay exact. The environment and the mesh lights
            // keep the sharp lobe: each is paired with the continuation's pickup
            // through the power heuristic, and the pair is one estimate only while
            // both halves price the same lobe (a floored lobe on one side lit a ball
            // seen through a pane of nothing 12% brighter at roughness 0.08).
            OllinPTHit hNEE = h;
            if (bounce > 0 && hNEE.s.rough < 0.25) {
                hNEE.s.rough = 0.25;
                if (h.physical) {
                    float3 F0r = mix(float3(h.mat.f0), h.s.albedo, h.s.metal);
                    float NoVr = max(dot(h.s.N, -rd), 1e-4);
                    hNEE.energyComp = ollin_pbr_energy_comp(F0r, ollin_pbr_ess(brdfLUT, NoVr, hNEE.s.rough));
                    hNEE.bodyKeep = ollin_pt_body_keep(hNEE, brdfLUT, F0r, NoVr);
                }
            }

            // The lights the surface sees directly, through the lobe its footprint
            // fans over: the normals under the footprint spread by the curvature
            // times its width, evenly, so their standard deviation is that turn over
            // root twelve, and the physically-based lobe widens by it as a lobe
            // widens under a normal distribution (alpha squared plus twice the
            // variance), the specular anti-aliasing the raster path runs. A delta
            // light on a near-delta lobe is otherwise a spike one sample in a few
            // hundred aligns with and then carries whole, the grain no count
            // settles; widened, the highlight is the pixel's share of it. The light
            // list has no sampling pair, so the widening costs the pairing nothing;
            // the environment, the mesh lights, and the continuation keep the sharp
            // lobe, and read the environment at the footprint instead (the cone).
            // A flat surface (zero curvature) is untouched.
            OllinPTHit hDirect = hNEE;
            if (h.physical && normalSpread > 0.0) {
                float a2 = hDirect.s.rough * hDirect.s.rough * hDirect.s.rough * hDirect.s.rough
                         + 2.0 * normalSpread * normalSpread;
                hDirect.s.rough = min(sqrt(sqrt(a2)), 1.0);
                // Priced as widened: the single-scatter lobe loses energy as it
                // widens (two fifths of it at roughness 1), and the compensation
                // the sharp lobe was priced at would leave that loss in the
                // highlight (measured as 4% of a bead field's light).
                float3 F0d = mix(float3(h.mat.f0), h.s.albedo, h.s.metal);
                float NoVd = max(dot(h.s.N, -rd), 1e-4);
                hDirect.energyComp = ollin_pbr_energy_comp(
                    F0d, ollin_pbr_ess(brdfLUT, NoVd, hDirect.s.rough));
                hDirect.bodyKeep = ollin_pt_body_keep(hDirect, brdfLUT, F0d, NoVd);
            }
            bool lookVertex = seen && ollin_pt_has_look(h.mat);
            ollin_pt_add(radiance, dropped,
                         throughput * ollin_pt_direct(hDirect, -rd, eps, accel, light,
                                                      gid, sampleIndex, dim,
                                                      iesProfiles, cookies,
                                                      verts, geoOffsets, geoMats,
                                                      pt.meshLights.z > 0.5,
                                                      lookVertex, h.s.rough,
                                                      mapped.tangent, ltcMat, ltcAmp),
                         bounded && bounce > 0, bounceLimit);
            dim += uint(light.lightCount) + 1u;
            // A warm-cool surface the camera sees is its ramp and its highlight and
            // nothing else: the ramp stands in for the ambient and the bounce as well
            // as the diffuse, as it does in the lit fragment, so the path ends here.
            if (lookVertex && h.mat.shadingModel == 2) break;

            // The emissive meshes' own strategy: one triangle drawn by its share
            // of the total power, credited against the lobe sample through the
            // power heuristic (the environment pair's arrangement), so a glowing
            // mesh lights its room without waiting for a lucky bounce.
            if (pt.meshLights.x > 0.5) {
                float4 ue = ollin_pt_rand4(gid, sampleIndex, dim++);
                ollin_pt_add(radiance, dropped,
                             throughput * ollin_pt_mesh_light(h, -rd, eps, accel,
                                                              verts, geoOffsets,
                                                              geoMats, emTris,
                                                              geoTextures, pt, ue),
                             bounded && bounce > 0, bounceLimit);
            }

            // The environment's own strategy: one sample drawn by the equirect's
            // brightness, credited through the power heuristic against the lobe
            // sample below, so suns and windows light rough surfaces without spray.
            // The occlusion map dims the surface's environment share (the raster
            // dims its whole IBL ambient the same way): this strategy here, and
            // the paired lobe-side pickup through `aoPrev` on a miss. Light
            // carried surface to surface stays undimmed; the trace computes that
            // occlusion from the real geometry.
            if (envSampling) {
                float4 ue = ollin_pt_rand4(gid, sampleIndex, dim++);
                float envPdf = 0.0;
                float3 dEq = ollin_pt_env_sample(ue.xy, pt.counts.z, pt.counts.w,
                                                 envTables, envPdf);
                float3 wiE = envRotInv * dEq;
                float NoLE = dot(h.s.N, wiE);
                if (NoLE > 0.0 && envPdf > 1e-8) {
                    float3 visE = ollin_pt_transmittance(h.s.P + h.Ng * eps,
                                                         h.s.P + wiE * 1e6, eps, accel,
                                                         verts, geoOffsets, geoMats,
                                                         pt.meshLights.z > 0.5);
                    if (any(visE > float3(0.0))) {
                        float3 f = ollin_pt_bsdf(h, -rd, wiE);
                        float pdfB = ollin_pt_bsdf_pdf(h, -rd, wiE);
                        float w = ollin_pt_mis(envPdf, pdfB);
                        // The draw reads the same picture the continuation would
                        // read along this direction: the tracer's own copy at the
                        // level the cone reaches once this lobe's footprint at
                        // this direction is folded in, as the continuation folds
                        // its own at the hit below. The two strategies then
                        // estimate one integrand and their weights sum to one
                        // over it; a draw read sharp beside a continuation read
                        // blurred counted a lamp's blurred skirt at nearly full
                        // weight beside its sharp core (a matte ball in the
                        // bundled interior traced 24% above the window). A draw
                        // whose lobe is sharp here reads finer than the table's
                        // cell, where the sharper read's spike is what the lobe's
                        // own weight takes, since that is the direction it draws
                        // reliably; a draw whose lobe is wide here reads coarser.
                        float lodE = ollin_pt_env_lod(
                            ollin_pt_widen(coneSpread + spreadGain, pdfB),
                            lensSpread, 0.0, equirectFiltered);
                        ollin_pt_add(radiance, dropped,
                                     throughput * f * visE
                                     * ollin_pt_env(wiE, light, pt, equirectFiltered, lodE)
                                     * (NoLE / envPdf * w * mapped.ao),
                                     bounded && bounce > 0, bounceLimit);
                    }
                }
            }

            // Continue the path: pick a lobe, sample a direction, carry the weight.
            float4 u = ollin_pt_rand4(gid, sampleIndex, dim++);
            float3 wo = -rd;
            float3 wi;
            float3 weight;
            bool matte = true;      // whether this scatter leaves through a matte lobe
            if (h.physical) {
                float a = h.s.rough * h.s.rough;
                float pSpec = ollin_pt_spec_prob(h);
                if (u.z < pSpec) {
                    matte = false;
                    // Specular: sample the visible-normal distribution.
                    float3 t, b;
                    ollin_pt_basis(h.s.N, t, b);
                    float3 woT = float3(dot(wo, t), dot(wo, b), dot(wo, h.s.N));
                    float3 hT = ollin_pt_sample_vndf(woT, a, u.xy);
                    float3 hW = normalize(t * hT.x + b * hT.y + h.s.N * hT.z);
                    wi = reflect(-wo, hW);
                } else {
                    wi = ollin_pt_cosine_dir(h.s.N, u.xy);
                }
                float NoL = dot(h.s.N, wi);
                if (NoL <= 0.0) break;
                // The combined estimator over both lobes: f · N·L / pdf, the pdf the
                // shared probability-weighted mix (`ollin_pt_bsdf_pdf`).
                float pdf = ollin_pt_bsdf_pdf(h, wo, wi);
                if (pdf <= 1e-6) break;
                weight = ollin_pt_bsdf(h, wo, wi) * (NoL / pdf);
                prevPdf = pdf;
            } else {
                // Legacy finishes bounce as matte surfaces with albedo reflectance
                // (cosine sampling makes the estimator exactly the albedo).
                wi = ollin_pt_cosine_dir(h.s.N, u.xy);
                weight = h.s.albedo;
                prevPdf = max(dot(h.s.N, wi), 0.0) * (1.0 / 3.14159265);
            }
            // A map-bent lobe can point a continuation under the real surface;
            // end the path there (with no map the check repeats the bent-normal
            // one above, so unmapped scenes are untouched).
            if (dot(wi, h.Ng) <= 0.0) break;
            throughput *= weight;
            if (matte) seen = false;
            coneSpread = ollin_pt_widen(coneSpread + spreadGain, prevPdf);
            prevNEE = true;
            legCarried = 0.0;
            aoPrev = mapped.ao;

            // Russian roulette after a few bounces: continue with probability equal
            // to the path's remaining strength, re-scaling so the estimate stays fair.
            if (depth >= 3) {
                float p = clamp(max(throughput.x, max(throughput.y, throughput.z)),
                                0.05, 0.95);
                if (u.w >= p) break;
                throughput /= p;
            }
            ro = h.s.P + h.Ng * eps;
            rd = wi;
        }

        if (covered) {
            // Atmosphere over the eye leg: the raster fragments fog their composed
            // color by their own depth; fog the sample's radiance the same way.
            if (light.fogColor.w > 1.5) {
                float tau = ollin_fog_optical_depth(eye, eyeDir, primaryDist,
                                                    light.fogParams.x, light.fogParams.y,
                                            light.fogParams2.w);
                float3 T3, Lin;
                ollin_aerial_split(tau, eyeDir, light, T3, Lin);
                radiance = radiance * T3 + Lin * (1.0 - T3);
            } else if (light.fogColor.w > 0.0) {
                float T = exp(-ollin_fog_optical_depth(eye, eyeDir, primaryDist,
                                                       light.fogParams.x, light.fogParams.y,
                                            light.fogParams2.w));
                radiance = radiance * T + light.fogColor.rgb * (1.0 - T);
            }
            acc += float4(radiance, 1.0);
            if (wantsGuides) {
                float luma = dot(radiance, ollin_pt_luma);
                accColor += float4(firstAlbedo, luma * luma);
                accSurface += float4(firstNormal, primaryDist);
            }
        }
        if (adaptive) {
            // The brightness the viewer sees for this sample: the traced radiance
            // on a hit, and behind a miss the backdrop the composite leaves showing,
            // the environment along the ray when it draws as the skybox or the clear
            // color otherwise. Measured on what is shown, a silhouette's own grain
            // against a bright sky counts and the same edge over black does not.
            float seen;
            float behind = 0.0;
            if (covered) {
                seen = dot(radiance, ollin_pt_luma);
            } else {
                behind = pt.adaptive.w > 0.5
                    ? dot(ollin_pt_env(eyeDir, light, pt, equirect, pt.miss.w), ollin_pt_luma)
                    : pt.adaptive.z;
                seen = behind;
            }
            accStats += float4(seen * seen, behind, 1.0, 0.0);
        } else if (reusing) {
            accStats.z += 1.0;
        }
        if (bounded) accStats.w += dropped;
    }

    accum.write(acc, gid);
    if (wantsGuides) {
        guideColor.write(accColor, gid);
        guideSurface.write(accSurface, gid);
    }
    if (keepsStats) stats.write(accStats, gid);
}

// MARK: - Adaptive sampling

// Whether a pixel has settled, read off its own samples: the standard error of the
// brightness it shows (the spread of its samples over their count, divided again by
// the count and square-rooted), against the square root of that brightness, or the
// brightness itself above 1. The square root follows the eye's near-logarithmic
// response, so one threshold reads about the same in a shadow and on a lit face: at
// 0.01 the standard error is about one level in 255 at any brightness, and a region
// brighter than white is held to the same share of its own value. A pixel still
// open writes 1, a settled one 0. `params.x` is the threshold. A pixel that has
// taken fewer than two samples has no spread to read and stays open.
kernel void ollin_pt_converge(uint2 gid [[thread_position_in_grid]],
                              constant float4 &params [[buffer(0)]],
                              texture2d<float, access::read> accum [[texture(0)]],
                              texture2d<float, access::read> stats [[texture(1)]],
                              texture2d<uint, access::write> active [[texture(2)]]) {
    if (gid.x >= accum.get_width() || gid.y >= accum.get_height()) return;
    float4 a = accum.read(gid);
    float4 s = stats.read(gid);
    float n = s.z;
    bool open = true;
    if (n >= 2.0) {
        // The sum of what each sample showed: the hits' luma (the radiance sum is
        // linear in the samples, so its luma is their lumas' sum) plus the backdrop
        // behind the misses.
        float sum = dot(a.rgb, ollin_pt_luma) + s.y;
        float mean = sum / n;
        // The unbiased spread (over one less than the count), then the variance of
        // the mean itself.
        float spread = max(s.x / n - mean * mean, 0.0) * (n / (n - 1.0));
        float standardError = sqrt(spread / n);
        float scale = mean < 1.0 ? sqrt(max(mean, 0.0)) : mean;
        float error = standardError / (1e-4 + scale);
        open = error >= params.x;
    }
    active.write(uint4(open ? 1u : 0u, 0u, 0u, 0u), gid);
}

// A pixel still open keeps its eight neighbors open too, so a feature one pixel has
// found and its neighbor has not yet seen (the edge of a highlight, a rare bright
// path) keeps the neighbor sampling. The pass writes the open pixels into a
// compacted list for the next dispatches to run over, and counts them: each SIMD
// group reserves one range of the list with a single atomic add and its lanes fill
// the range in lane order. The order of the list is whatever the groups' adds made
// it, which is fine, since a pixel's sums depend on its own samples alone and not on
// which thread adds them. Every thread reaches the group sum, so a thread outside
// the picture contributes a zero rather than returning.
kernel void ollin_pt_dilate(uint2 gid [[thread_position_in_grid]],
                            texture2d<uint, access::read> active [[texture(0)]],
                            device uint *openList [[buffer(0)]],
                            device atomic_uint *openCount [[buffer(1)]]) {
    int w = int(active.get_width()), h = int(active.get_height());
    bool inside = int(gid.x) < w && int(gid.y) < h;
    uint open = 0u;
    if (inside) {
        for (int dy = -1; dy <= 1 && open == 0u; dy++) {
            for (int dx = -1; dx <= 1; dx++) {
                int2 p = int2(gid) + int2(dx, dy);
                if (p.x < 0 || p.y < 0 || p.x >= w || p.y >= h) continue;
                if (active.read(uint2(p)).x != 0u) { open = 1u; break; }
            }
        }
    }
    uint before = simd_prefix_exclusive_sum(open);
    uint total = simd_sum(open);
    uint base = 0u;
    if (simd_is_first() && total > 0u) {
        base = atomic_fetch_add_explicit(openCount, total, memory_order_relaxed);
    }
    base = simd_broadcast_first(base);
    if (open != 0u) openList[base + before] = gid.y * uint(w) + gid.x;
}

// MARK: - Reuse across a sequence

// A frame of a sequence carries the samples the frames before it gathered at the
// same point of the scene (`--pt-reuse`, `PathTracing.reusedFrames`). Each pixel is
// followed back to where it was in the previous frame, by the motion the raster's
// own velocity pass wrote for a declared mover or by the camera's motion through the
// pixel's depth, and the previous frame's sums are read there through the four
// texels around the spot. A texel joins only if it held the same surface: its view
// depth where this pixel expects it and its facing within a tolerance, both opened
// by how much the surface changes across this pixel's own neighbors, since a read
// between texels spans a texel's worth of change. What passes is carried light, and
// it is trusted by spread: the carried mean may sit a few standard errors from the
// frame's own estimate (the two spreads together, so a history that has caught a
// rare bright path keeps it) and is pulled to that distance when it sits further,
// which is what follows a reflection sliding over a polished surface or a shadow
// sweeping a floor rather than smearing it. The sums then add, capped at the
// history's worth, and the result is written back over the frame's own sums (the
// composite divides by the carried count) and out as the next frame's history.
// The first frame of a run has no history and only writes one.

// The surface a pixel shows, as a world point: the center ray's pinhole hit where it
// has one, else, for a pixel whose center ray misses while its jittered samples hit
// (a silhouette, or a blurred edge under the lens), the samples' mean hit distance
// along the center ray. Classing such a pixel as a miss let it hold still and carry
// its edge light along as a moving edge passed it, a stripe a frame. False for a
// pixel with no hit at all, which is the backdrop and matches only another miss.
static inline bool ollin_pt_pixel_point(float2 px, float d, float hits, float distSum,
                                        float2 res, float4x4 invVP, thread float3 &wp) {
    float2 ndc = float2((px.x + 0.5) / res.x * 2.0 - 1.0, 1.0 - (px.y + 0.5) / res.y * 2.0);
    if (!ollin_depth_is_backdrop(d)) {
        float4 h = invVP * float4(ndc, d, 1.0);
        wp = h.xyz / h.w;
        return true;
    }
    if (hits > 0.0) {
        float4 nearH = invVP * float4(ndc, OLLIN_DEPTH_NEAR, 1.0);
        float4 farH = invVP * float4(ndc, OLLIN_DEPTH_FAR, 1.0);
        float3 ro = nearH.xyz / nearH.w;
        wp = ro + normalize(farH.xyz / farH.w - ro) * (distSum / hits);
        return true;
    }
    return false;
}

// The standard error of a pixel's mean facing, read off its own normal sum: the sum
// of `hits` unit normals has length `hits` when they all agree and shortens as they
// spread (to first order by half the squared spread), so the spread is the root of
// twice the shortfall, and the mean's error is that over the root of the count. A
// pixel on a small curved surface, or one whose lens samples land on several
// surfaces, reads a wide spread and a loose facing test; a flat face reads none.
static inline float ollin_pt_facing_error(float3 normalSum, float hits) {
    if (hits <= 0.0) return 0.0;
    float coherence = clamp(length(normalSum) / hits, 0.0, 1.0);
    return sqrt(max(2.0 * (1.0 - coherence), 0.0)) / sqrt(hits);
}

kernel void ollin_pt_reuse(uint2 gid [[thread_position_in_grid]],
                           constant OllinPathTraceReuseUniforms &ru [[buffer(0)]],
                           texture2d<float, access::read_write> accum [[texture(0)]],
                           texture2d<float, access::read_write> guideColor [[texture(1)]],
                           texture2d<float, access::read_write> guideSurface [[texture(2)]],
                           texture2d<float, access::read_write> stats [[texture(3)]],
                           texture2d<float, access::read> depthTex [[texture(4)]],
                           // The previous frame's history (one-pixel stand-ins on
                           // the first frame of a run, never read).
                           texture2d<float, access::read> histAccum [[texture(5)]],
                           texture2d<float, access::read> histColor [[texture(6)]],
                           texture2d<float, access::read> histSurface [[texture(7)]],
                           texture2d<float, access::read> histMeta [[texture(8)]],
                           // The raster's mover-velocity texture (previous minus
                           // current, pixels, y-down; the sentinel where no mover
                           // wrote), a stand-in when the frame declared no mover.
                           texture2d<float, access::read> mover [[texture(9)]],
                           // The next frame's history.
                           texture2d<float, access::write> nextAccum [[texture(10)]],
                           texture2d<float, access::write> nextColor [[texture(11)]],
                           texture2d<float, access::write> nextSurface [[texture(12)]],
                           texture2d<float, access::write> nextMeta [[texture(13)]]) {
    int w = int(ru.window.x), h = int(ru.window.y);
    if (int(gid.x) >= w || int(gid.y) >= h) return;
    float2 res = float2(w, h);
    float4 acc = accum.read(gid);
    float4 color = guideColor.read(gid);
    float4 surface = guideSurface.read(gid);
    float4 st = stats.read(gid);
    float n = max(st.z, 1.0);
    float d = depthTex.read(gid).x;
    float3 eye = ru.eye.xyz, forward = ru.forward.xyz;
    // The surface this pixel shows, as a world point, and its view depth: along
    // the view axis from the eye, the same number under a perspective and an
    // orthographic camera; the backdrop reads as a far sentinel.
    float3 wp = float3(0.0);
    bool covered = ollin_pt_pixel_point(float2(gid), d, acc.a, surface.w, res,
                                        ru.inverseViewProjection, wp);
    float z = covered ? dot(wp - eye, forward) : 1e30;

    if (ru.forward.w > 0.5) {
        // Where this pixel was last frame, and how deep it sat there. A mover's own
        // word wins where the velocity pass wrote one (its previous depth is not
        // known, so the pixel's own stands in); everywhere else the surface point
        // reprojects through the previous camera, which gives both. A backdrop
        // pixel holds still.
        float2 motion = float2(0.0);
        float zExpected = z;
        bool moverWrote = false;
        if (ru.eye.w > 0.5) {
            // Under a lens, a pixel's light arrives from its whole circle of
            // confusion, and a blurred mover's light spreads far past the pinhole
            // footprint the velocity pass wrote its motion at, so a blurred pixel
            // follows the mean motion of the movers inside its circle (a 5 by 5
            // sampling of it); a sharp pixel reads its own word. Followed at zero
            // motion instead, a defocused bead sweeping across the frame left a
            // trail of its blurred light a frame long.
            float coc = 0.0;
            if (ru.lens.x > 0.0 && covered) {
                float depthHere = max(z, 1e-3);
                bool orthographic = ru.window.z != 0u;
                float disc = ru.lens.x * abs(ru.lens.y - depthHere)
                    / (orthographic ? max(ru.lens.y, 1e-3) : depthHere);
                float footprint = orthographic ? ru.lens.z : ru.lens.y * ru.lens.w;
                coc = disc / max(footprint, 1e-6);
            }
            if (coc > 0.75) {
                float2 sum = float2(0.0);
                float count = 0.0;
                for (int j = -2; j <= 2; j++) {
                    for (int i = -2; i <= 2; i++) {
                        int2 p = int2(float2(gid) + float2(i, j) * (coc * 0.5) + 0.5);
                        if (p.x < 0 || p.y < 0 || p.x >= w || p.y >= h) continue;
                        float2 v = mover.read(uint2(p)).xy;
                        if (v.x > 0.5 * OLLIN_VELOCITY_NONE) { sum += v; count += 1.0; }
                    }
                }
                if (count > 0.0) { motion = sum / count; moverWrote = true; }
            } else {
                float2 v = mover.read(gid).xy;
                if (v.x > 0.5 * OLLIN_VELOCITY_NONE) { motion = v; moverWrote = true; }
            }
        }
        bool reachable = true;
        if (!moverWrote && covered) {
            float4 clip = ru.previousViewProjection * float4(wp, 1.0);
            if (clip.w > 0.0) {
                float2 pndc = clip.xy / clip.w;
                float2 pUV = float2(pndc.x * 0.5 + 0.5, 0.5 - pndc.y * 0.5);
                motion = (pUV - (float2(gid) + 0.5) / res) * res;
                zExpected = dot(wp - ru.previousEye.xyz, ru.previousForward.xyz);
            } else {
                reachable = false;   // behind the previous camera: nothing to carry
            }
        }

        // This pixel's own facing, and how much the surface turns and recedes
        // across its covered neighbors (each read by the same rule as the pixel):
        // the per-texel tolerances below open by that change, so a curved or grazing
        // surface, where one texel over is already another depth and another normal,
        // still matches itself, while a flat face stays strict.
        bool hasNormal = acc.a > 0.0 && dot(surface.xyz, surface.xyz) > 1e-12;
        float3 nCur = hasNormal ? normalize(surface.xyz) : float3(0.0);
        float depthChange = 0.0, normalChange = 0.0;
        if (covered) {
            const int2 steps[4] = { int2(1, 0), int2(-1, 0), int2(0, 1), int2(0, -1) };
            for (int k = 0; k < 4; k++) {
                int2 p = int2(gid) + steps[k];
                if (p.x < 0 || p.y < 0 || p.x >= w || p.y >= h) continue;
                uint2 up = uint2(p);
                float4 aN = accum.read(up);
                float4 sN = guideSurface.read(up);
                float3 wpN;
                if (!ollin_pt_pixel_point(float2(p), depthTex.read(up).x, aN.a, sN.w, res,
                                          ru.inverseViewProjection, wpN)) continue;
                depthChange = max(depthChange, abs(dot(wpN - eye, forward) - z));
                if (hasNormal && dot(sN.xyz, sN.xyz) > 1e-12) {
                    normalChange = max(normalChange, distance(nCur, normalize(sN.xyz)));
                }
            }
        }

        // The four texels around the spot, each read against this pixel's surface
        // before it may join, weighted as a bilinear read would weight them.
        // Coverage is part of the signal: a texel joins unless its share of hits
        // disagrees with the pixel's by more than 0.6, which still turns away a
        // surface that arrived (a covered pixel over empty history) or left (an
        // empty pixel over a covered history) while a silhouette pixel keeps the
        // empty texel in its footprint, so the bilinear mix gives it the partial
        // coverage it had rather than a renormalized full one. Turning away every
        // texel whose hit state differed from the pixel's selected for luck: in a
        // sparsely covered blurred field most texels have no hit by chance at a few
        // dozen samples, the survivors were the bright ones, and the field read 5%
        // bright, more the more it carried; a sharp bead fattened the same way.
        // The depth and facing tests apply where both the pixel and the texel hit.
        float4 hAcc = float4(0.0), hColor = float4(0.0), hSurface = float4(0.0);
        float hN = 0.0, sumW = 0.0;
        if (reachable) {
            float2 prev = float2(gid) + 0.5 + motion - 0.5;
            float2 base = floor(prev);
            float2 f = prev - base;
            float coverageHere = acc.a / n;
            float depthTol = ru.params.z * max(abs(zExpected), 1e-3) + 2.0 * depthChange;
            // The same-surface test per texel, loose: a texel of a curved surface a
            // step over faces another way by the local change.
            float normalTol = 0.16 + 4.0 * normalChange;
            for (int j = 0; j < 2; j++) {
                for (int i = 0; i < 2; i++) {
                    int2 p = int2(base) + int2(i, j);
                    if (p.x < 0 || p.y < 0 || p.x >= w || p.y >= h) continue;
                    float bw = (i == 0 ? 1.0 - f.x : f.x) * (j == 0 ? 1.0 - f.y : f.y);
                    if (bw <= 1e-6) continue;
                    uint2 up = uint2(p);
                    float4 meta = histMeta.read(up);
                    if (meta.x <= 0.0) continue;
                    float4 ha = histAccum.read(up);
                    float coverageThere = ha.a / meta.x;
                    if (abs(coverageThere - coverageHere) > 0.6) continue;
                    // A pixel with no hit at all keeps the bar higher: a texel
                    // that was a quarter covered is a silhouette that moved past,
                    // and carrying it into the empty pixel behind draws its edge
                    // again a frame late.
                    if (!covered && coverageThere > 0.15) continue;
                    bool coveredH = meta.y < 1e29;
                    float4 hs = float4(0.0);
                    if (covered && coveredH) {
                        if (abs(meta.y - zExpected) > depthTol) continue;
                        hs = histSurface.read(up);
                        if (hasNormal && dot(hs.xyz, hs.xyz) > 1e-12
                            && distance(nCur, normalize(hs.xyz)) > normalTol) continue;
                    } else if (coveredH) {
                        hs = histSurface.read(up);
                    }
                    hAcc += ha * bw;
                    hColor += histColor.read(up) * bw;
                    hSurface += hs * bw;
                    hN += meta.x * bw;
                    sumW += bw;
                }
            }
        }

        if (sumW > 1e-4 && hN > 0.0) {
            float inv = 1.0 / sumW;
            hAcc *= inv; hColor *= inv; hSurface *= inv; hN *= inv;
            // Light follows the facing, not the material point: a ball that turns
            // in place carries its surface points around while its shading and its
            // mirror image of the room stay put, so a mover's motion fetches the
            // wrong light there, and the spread test cannot tell it from a rare path
            // the frame has not caught yet. The one cue is the facing: a point that
            // only moved keeps its normal, a point that turned does not. So the
            // history interpolated at the spot must face this pixel's way within
            // about two degrees plus what either side's own sampling noise allows
            // (the error of each mean facing, read off its normal sum; a pixel on a
            // small curved surface, or one whose lens samples land on several
            // surfaces, reads a wide one) and the interpolation's own slack on a
            // curved surface (a quarter of the squared change to a neighbor). The
            // per-texel test above stays loose on purpose: it only asks whether a
            // texel is the same surface at all.
            if (covered && hasNormal && dot(hSurface.xyz, hSurface.xyz) > 1e-12) {
                float tolerance = ru.params.w
                    + 3.0 * (ollin_pt_facing_error(surface.xyz, acc.a)
                             + ollin_pt_facing_error(hSurface.xyz, hAcc.a))
                    + 0.25 * normalChange * normalChange;
                if (distance(nCur, normalize(hSurface.xyz)) > tolerance) {
                    hN = 0.0;
                }
            }
        }
        if (hN > 0.0) {
            // Trust by spread. The frame's own estimate carries a standard error
            // read off its samples, and so does the carried one; the carried mean
            // may sit `params.y` of their combined error away and is pulled to that
            // distance beyond it, per channel toward the frame's own mean. A pixel
            // with one sample has no spread to read and is taken as uncertain by
            // its whole brightness. The carried spread follows its mean down, so a
            // pulled history stops claiming the grain its old level had.
            float3 meanC = acc.rgb / n;
            float3 meanH = hAcc.rgb / hN;
            float lumaC = dot(meanC, ollin_pt_luma), lumaH = dot(meanH, ollin_pt_luma);
            float varC = n > 1.5 ? max(color.a / n - lumaC * lumaC, 0.0) * (n / (n - 1.0))
                                 : lumaC * lumaC;
            float varH = hN > 1.5 ? max(hColor.a / hN - lumaH * lumaH, 0.0) * (hN / (hN - 1.0))
                                  : lumaH * lumaH;
            float tol = ru.params.y * sqrt(varC / n + varH / hN);
            float3 pulled = clamp(meanH, meanC - tol, meanC + tol);
            float lumaP = dot(pulled, ollin_pt_luma);
            float ratio = lumaH > 1e-8 ? lumaP / lumaH : 1.0;
            hAcc.rgb = pulled * hN;
            hColor.a *= ratio * ratio;
            // The cap: the history's worth at the count. Past it the carried sums
            // scale down so the whole holds exactly the cap, which from then on is a
            // running mean over the last frames' worth.
            float cap = max(ru.params.x, n);
            float s = (n + hN > cap) ? (cap - n) / hN : 1.0;
            acc += hAcc * s;
            color += hColor * s;
            surface += hSurface * s;
            n += hN * s;
            st.z = n;
            accum.write(acc, gid);
            guideColor.write(color, gid);
            guideSurface.write(surface, gid);
            stats.write(st, gid);
        }
    }

    nextAccum.write(acc, gid);
    nextColor.write(color, gid);
    nextSurface.write(surface, gid);
    nextMeta.write(float4(n, z, 0.0, 0.0), gid);
}

// MARK: - The denoiser

// A traced still is an unbiased estimate, so what is left of the error shows as
// grain rather than as a wrong picture, and sending it away by sampling costs the
// square: four times the paths halve the grain. The other half of the answer is to
// filter what the trace already knows about the surfaces it hit.
//
// Three ideas carry it, each implemented from its published technique (see
// ATTRIBUTION.md's Techniques list):
// - Separate the light from the surface. Divide the traced radiance by the first
//   hit's own color before filtering and put it back after, so a texture edge or a
//   painted pattern is never blurred, only the light falling on it.
// - Filter with a wavelet that skips pixels. The blur runs several times and
//   doubles the gap between the pixels it reads each time, so a wide reach costs
//   the same 25 reads as a narrow one. Each read is weighed by how much its
//   normal, its distance, and its brightness agree with the middle pixel's, which
//   is what keeps the blur inside one surface.
// - Take the strength from the measured variance. The trace records the spread of
//   its own samples per pixel, and the brightness weight divides by it. A thin
//   render therefore filters hard and a converged one filters almost nothing, with
//   no dial to set per scene, and more samples always move the picture toward the
//   true answer instead of toward a smoother wrong one.
//
// The chain runs prepare, then the wavelet a few times over two textures in turn,
// then finish, which writes the result back into the accumulation in the units the
// composite already reads. A pixel no sample covered stays untouched throughout.

// Turn the running sums into the per-pixel values the filter reads: the mean
// radiance divided by the surface color (the light alone), the surface color and
// its coverage, the normal and the distance, and the variance of this pixel's own
// mean, which is the spread of its samples divided by how many there were.
kernel void ollin_pt_denoise_prepare(uint2 gid [[thread_position_in_grid]],
                                     texture2d<float, access::read> accum [[texture(0)]],
                                     texture2d<float, access::read> guideColor [[texture(1)]],
                                     texture2d<float, access::read> guideSurface [[texture(2)]],
                                     texture2d<float, access::write> lightOut [[texture(3)]],
                                     texture2d<float, access::write> albedoOut [[texture(4)]],
                                     texture2d<float, access::write> surfaceOut [[texture(5)]]) {
    if (gid.x >= accum.get_width() || gid.y >= accum.get_height()) return;
    float4 a = accum.read(gid);
    if (a.a <= 0.0) {
        lightOut.write(float4(0.0), gid);
        albedoOut.write(float4(0.0), gid);
        surfaceOut.write(float4(0.0), gid);
        return;
    }
    float inv = 1.0 / a.a;
    float3 radiance = a.rgb * inv;
    float4 gc = guideColor.read(gid);
    float3 albedo = max(gc.rgb * inv, float3(0.02));
    float4 gs = guideSurface.read(gid);
    float3 normal = length(gs.xyz) > 1e-6 ? normalize(gs.xyz) : float3(0.0, 0.0, 1.0);
    float3 light = radiance / albedo;
    // The variance of the mean, carried in the same units the filter compares:
    // the spread of the samples over one less than their number (which is what
    // makes it an honest estimate from a sample rather than from a whole), divided
    // again by the surface color the light was divided by. One sample has no
    // spread to measure, which is why the pass never runs on a single-sample render.
    float luma = dot(radiance, ollin_pt_luma);
    float albedoLuma = max(dot(albedo, ollin_pt_luma), 1e-3);
    float spread = max(gc.a * inv - luma * luma, 0.0) / max(a.a - 1.0, 1.0);
    float variance = spread / (albedoLuma * albedoLuma);
    lightOut.write(float4(light, variance), gid);
    albedoOut.write(float4(albedo, a.a), gid);
    surfaceOut.write(float4(normal, gs.w * inv), gid);
}

// One pass of the wavelet. `params` carries the gap between the pixels read (1, 2,
// 4 and so on), then the three agreement widths: brightness, distance, and normal.
kernel void ollin_pt_denoise_atrous(uint2 gid [[thread_position_in_grid]],
                                    constant float4 &params [[buffer(0)]],
                                    texture2d<float, access::read> light [[texture(0)]],
                                    texture2d<float, access::read> albedo [[texture(1)]],
                                    texture2d<float, access::read> surface [[texture(2)]],
                                    texture2d<float, access::write> lightOut [[texture(3)]]) {
    int w = int(light.get_width()), h = int(light.get_height());
    if (int(gid.x) >= w || int(gid.y) >= h) return;
    float4 center = light.read(gid);
    if (albedo.read(gid).a <= 0.0) { lightOut.write(center, gid); return; }
    float4 centerSurface = surface.read(gid);

    // The variance drives the brightness weight, so read it through a small blur of
    // its own first: a single pixel's estimate of its own spread is itself noisy,
    // and an under-reported one would freeze that pixel's grain in place.
    float blurred = 0.0, blurredWeight = 0.0;
    for (int dy = -1; dy <= 1; dy++) {
        for (int dx = -1; dx <= 1; dx++) {
            int2 p = int2(gid) + int2(dx, dy);
            if (p.x < 0 || p.y < 0 || p.x >= w || p.y >= h) continue;
            uint2 up = uint2(p);
            if (albedo.read(up).a <= 0.0) continue;
            float k = (dx == 0 ? 2.0 : 1.0) * (dy == 0 ? 2.0 : 1.0);
            blurred += light.read(up).a * k;
            blurredWeight += k;
        }
    }
    float variance = blurredWeight > 0.0 ? blurred / blurredWeight : center.a;

    const float spline[3] = { 3.0 / 8.0, 1.0 / 4.0, 1.0 / 16.0 };
    int step = max(int(params.x), 1);
    float centerLuma = dot(center.rgb, ollin_pt_luma);
    float lumaWidth = params.y * sqrt(max(variance, 0.0)) + 1e-5;
    float3 sum = float3(0.0);
    float varianceSum = 0.0, weightSum = 0.0;
    for (int dy = -2; dy <= 2; dy++) {
        for (int dx = -2; dx <= 2; dx++) {
            int2 p = int2(gid) + int2(dx, dy) * step;
            if (p.x < 0 || p.y < 0 || p.x >= w || p.y >= h) continue;
            uint2 up = uint2(p);
            if (albedo.read(up).a <= 0.0) continue;
            float4 tap = light.read(up);
            float4 tapSurface = surface.read(up);
            float normalWeight = pow(max(dot(centerSurface.xyz, tapSurface.xyz), 0.0), params.w);
            // Distance is compared as a fraction of how far away the middle pixel
            // is, so one width reads the same on a near surface and a far one, and
            // it opens with the gap, since a wider reach crosses more real depth.
            float depthWidth = params.z * max(centerSurface.w, 1e-3) * float(step) + 1e-6;
            float depthWeight = exp(-abs(centerSurface.w - tapSurface.w) / depthWidth);
            float lumaWeight = exp(-abs(centerLuma - dot(tap.rgb, ollin_pt_luma)) / lumaWidth);
            float kernelWeight = spline[abs(dx)] * spline[abs(dy)];
            float weight = kernelWeight * normalWeight * depthWeight * lumaWeight;
            sum += tap.rgb * weight;
            // Variance is a squared quantity, so it carries the squared weights.
            varianceSum += tap.a * weight * weight;
            weightSum += weight;
        }
    }
    if (weightSum <= 0.0) { lightOut.write(center, gid); return; }
    lightOut.write(float4(sum / weightSum, varianceSum / (weightSum * weightSum)), gid);
}

// Put the surface color back and write the result into the accumulation in its own
// units (a sum over the covered samples), so the composite needs to know nothing
// about any of this.
kernel void ollin_pt_denoise_finish(uint2 gid [[thread_position_in_grid]],
                                    texture2d<float, access::read> light [[texture(0)]],
                                    texture2d<float, access::read> albedo [[texture(1)]],
                                    texture2d<float, access::read_write> accum [[texture(2)]]) {
    if (gid.x >= accum.get_width() || gid.y >= accum.get_height()) return;
    float4 a = accum.read(gid);
    if (a.a <= 0.0) return;
    float3 radiance = max(light.read(gid).rgb * albedo.read(gid).rgb, float3(0.0));
    accum.write(float4(radiance * a.a, a.a), gid);
}

// MARK: - The composite

// Draw the traced layer into the geometry pass where the raster mesh batches would
// have drawn: a fullscreen triangle whose fragment turns the accumulated sum into the
// mean, premultiplied by coverage (so silhouette edges blend over the backdrop and the
// 2D content under them), writing the primary depth so the un-traced 3D kinds still
// occlude and are occluded correctly. Pixels no sample covered leave the backdrop
// untouched. `params.x` = 1 / total samples; under adaptive sampling (`params.y` =
// 1) each pixel divides by its own count instead, read from the statistics layer.
struct OllinPTCompositeOut {
    float4 color [[color(0)]];
    float depth [[depth(any)]];
};

fragment OllinPTCompositeOut ollin_pt_composite_fragment(OllinSkyboxOut in [[stage_in]],
                                                         constant Uniforms3D &u [[buffer(0)]],
                                                         constant float4 &params [[buffer(1)]],
                                                         texture2d<float> accum [[texture(0)]],
                                                         texture2d<float> depthTex [[texture(1)]],
                                                         texture2d<float> counts [[texture(2)]]) {
    uint2 px = uint2(in.position.xy);
    float4 sum = accum.read(px);
    float inv = params.y > 0.5 ? 1.0 / max(counts.read(px).z, 1.0) : params.x;
    float coverage = sum.a * inv;
    if (coverage <= 0.0) discard_fragment();
    OllinPTCompositeOut out;
    // The mean radiance already carries the coverage (misses added nothing), so it
    // *is* the premultiplied color; alpha is the coverage itself.
    out.color = float4(sum.rgb * inv, coverage);
    out.depth = depthTex.read(px).x;
    return out;
}

#endif  // OLLIN_RT_SHADOWS
