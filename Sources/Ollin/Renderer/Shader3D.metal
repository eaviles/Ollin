// Ollin shader library (4 of 5), concatenated after ShaderCore (whose preamble and
// shared helpers it relies on) and compiled as one library, not on its own. See
// MetalRenderer.loadLibrary.

// What this segment builds on. The resolver reads each one in ahead of this file
// and only once, so the segment list itself carries no order (see ShaderIncludes).
#include "ShaderCore.metal"
#include "ShaderShapes.metal"

// MARK: - GPU particles
//
// The render path for a compute-resident particle buffer (OllinParticle,
// updated each frame by a kernel; see the compute core). Each particle is a
// disc read straight from the buffer in sketch space (no CTM, since the kernel works
// in canvas coordinates), drawn one of two ways that land the same pixels: as
// an instanced quad, a strip of four vertices covering the disc plus its AA
// margin, or as one point primitive, when the sketch named the largest size in
// the buffer and it fits a point (`[[point_size]]` is capped at 511 texels, so
// the largest disc decides, and the renderer picks per draw). A point costs one
// vertex where the quad costs four, and the vertex stage is most of what a
// spray of millions of sub-pixel points pays, so a known size halves its frame.
// Each deposit is written once, as a helper both the quad fragment and the point
// fragment call with the fragment's offset from the particle's center: the quad
// interpolates it, the point takes it from its own place on the attachment.
// The fragments reuse the disc's coverage (diskCoverage, the share of each pixel
// the disc covers, held at a pixel's footprint below a pixel), the same path
// drawCircle uses, so a million jittered sub-pixel marks fade by area instead of
// flickering, the earned depth-of-field look. Straight-alpha out, so it composites under the active blend mode (.add
// sums it as light) exactly like the SDF disc.

// The quad's four corners, a strip: two triangles over the diagonal from the
// second corner to the third. A quad is affine in screen space, so its
// interpolants and their derivatives are the same whichever diagonal splits it.
constant float2 particleCorners[4] = { float2(-1, -1), float2(1, -1), float2(-1, 1), float2(1, 1) };

// The largest point the rasterizer draws, in texels. A size past it is clamped
// here as the GPU would clamp it, and the renderer keeps such a particle on the
// quad, so the clamp is only ever a guard against a size a sketch misnamed.
constant float particleMaxPointSize = 511.0;

// A particle's center in clip space.
static inline float4 particleClip(float2 sketch, constant Uniforms &uniforms) {
    float2 ndc;
    ndc.x = (sketch.x / uniforms.viewport.x) * 2.0 - 1.0;
    ndc.y = 1.0 - (sketch.y / uniforms.viewport.y) * 2.0;
    return float4(ndc, uniforms.clipDepth, 1.0);
}

// The unit disc's share of a pixel known to be the rectangle `q +- side`, as a
// particle's always is: the forms of ollin_unit_disc_coverage that need no
// walk round a parallelogram, so a fragment that can never need the walk does
// not carry it (compiled in and never taken, it cost a million marks 1.8 ms).
static inline float ollin_unit_disc_square_coverage(float2 q, float2 side) {
    float reach = length(side);
    float qq = dot(q, q);
    if (qq >= (1.0 + reach) * (1.0 + reach)) { return 0.0; }
    if (reach < 1.0 && qq <= (1.0 - reach) * (1.0 - reach)) { return 1.0; }
    if (reach <= kOllinDiscSmallPixel) {
        return ollin_unit_disc_edge_share(q, float2(side.x, 0.0), float2(0.0, side.y), sqrt(qq));
    }
    return ollin_unit_disc_rect_share(q, side);
}

// A particle's disc coverage: diskCoverage's fill for a pixel square to the
// dot's axes and `pixel` across on each.
static inline float squareDotCoverage(float2 p, float radius, float2 pixel) {
    float2 ab = float2(max(radius, 0.0));
    float2 least = max(0.5 * pixel, float2(1e-6));
    float tent = ollin_dot_tent_share(ab, least);
    float cover = 0.0;
    if (tent > 0.0) {
        float2 share = max(1.0 - abs(p) / max(pixel, float2(1e-6)), float2(0.0));
        cover = tent * share.x * share.y * min(3.141592653589793 * ab.x * ab.y / max(pixel.x * pixel.y, 1e-20), 1.0);
    }
    if (tent < 1.0) {
        float2 abE = max(ab, least);
        cover += (1.0 - tent) * ollin_unit_disc_square_coverage(p / abE, 0.5 * pixel / abE) * (ab.x * ab.y) / (abE.x * abE.y);
    }
    return cover;
}

// The ink deposit of a `.marks` particle: the area-conserving disc coverage,
// remapped to perceptual alpha, over the particle's own alpha. The tone arrives in linear light: a particle has one color, so its
// vertex stage linearizes it once rather than every fragment doing so.
static inline float4 particleMarkDeposit(float2 local, float radius, float4 color) {
    float2 pixel = abs(float2(dfdx(local).x, dfdy(local).y));
    float a = color.a * perceptualCoverage(squareDotCoverage(local, radius, pixel));
    // Discarded, not returned empty: under a depth write the quad's transparent
    // corners would otherwise hide what sits behind them (see the splat below).
    if (a <= 0.0) { discard_fragment(); }
    // Straight alpha into the linear float target; the active blend mode
    // composites it (additive sums it as light).
    return float4(color.rgb, a);
}

struct ParticleOut {
    float4 position [[position]];
    float2 local;     // fragment offset from the particle center, in sketch points
    float  radius;    // disc radius in points
    float4 color [[flat]];   // straight RGBA, the tone in linear light
};

vertex ParticleOut ollin_particle_vertex(uint vid [[vertex_id]],
                                         uint iid [[instance_id]],
                                         const device OllinParticle *particles [[buffer(0)]],
                                         constant Uniforms &uniforms [[buffer(1)]]) {
    OllinParticle pt = particles[iid];

    // The quad in [-1, 1], sized to the disc plus a texel and a quarter: every
    // texel the disc touches (their centers lie within its radius and a texel's
    // half diagonal) is then whole inside the quad. A disc under half a texel
    // across is drawn at a texel's footprint, so the quad is sized as for that.
    float2 texel = 1.0 / max(uniforms.pixelScale, float2(1e-6));
    float radius = pt.size * 0.5;
    float2 local = particleCorners[vid] * (max(float2(radius), 0.25 * texel) + 1.25 * texel);

    ParticleOut out;
    out.position = particleClip(pt.position + local, uniforms);
    out.local = local;
    out.radius = radius;
    out.color = float4(srgbToLinear(pt.color.rgb), pt.color.a);
    return out;
}

fragment float4 ollin_particle_fragment(ParticleOut in [[stage_in]]) {
    return ollin_blend_ready(particleMarkDeposit(in.local, in.radius, in.color));
}

// The same mark as one point primitive. The point is a square of texels, so
// its size is the quad's extent in texels on the coarser axis, and the
// fragment turns its place on the attachment back into the quad's offset in
// points (a texel's size per axis, so an anisotropic scale lands the disc where
// the quad lands it). The square may reach past the quad on the finer axis; the
// extra fragments have no coverage and are discarded.

struct ParticlePointOut {
    float4 position [[position]];
    float  pointSize [[point_size]];   // the square's side, in texels
    float2 center [[flat]];   // the particle's center, in the attachment's texels
    float2 unit [[flat]];     // the fragment's units per texel, on each axis
    float  radius;    // disc radius in points; 0 marks a one-texel light point
    float4 color;
};

vertex ParticlePointOut ollin_particle_point_vertex(uint vid [[vertex_id]],
                                                    const device OllinParticle *particles [[buffer(0)]],
                                                    constant Uniforms &uniforms [[buffer(1)]]) {
    OllinParticle pt = particles[vid];
    float2 texel = 1.0 / max(uniforms.pixelScale, float2(1e-6));
    float radius = pt.size * 0.5;
    float sideTexels = min(max(pt.size * max(uniforms.pixelScale.x, uniforms.pixelScale.y), 0.5) + 2.5,
                           particleMaxPointSize);

    ParticlePointOut out;
    out.position = particleClip(pt.position, uniforms);
    out.pointSize = sideTexels;
    out.center = pt.position * uniforms.pixelScale;
    out.unit = texel;
    out.radius = radius;
    out.color = float4(srgbToLinear(pt.color.rgb), pt.color.a);
    return out;
}

// A point's fragment reads its offset from the particle's center off its own
// place on the attachment, which is exact; the point coordinate runs over the
// square as the rasterizer sized and placed it, which is a little off the
// square that was asked for (a light disc 1.2 texels across read up to 3% over
// its area through it).
static inline float2 particlePointOffset(ParticlePointOut in) {
    return (in.position.xy - in.center) * in.unit;
}

fragment float4 ollin_particle_point_fragment(ParticlePointOut in [[stage_in]]) {
    return ollin_blend_ready(particleMarkDeposit(particlePointOffset(in), in.radius, in.color));
}

// MARK: - GPU particles as light
//
// The `.light` particle style: the same disc per particle, but the deposit is
// radiometric. Coverage is the plain area ramp (no perceptual remap), so a disc
// deposits color * alpha * its area wherever it lands, and the color is taken as
// linear light rather than an sRGB tone. A disc at or under one texel takes the
// cheap path: its quad is exactly one texel wide, centered on the point, so it
// rasterizes to the texel that holds it (two to four under MSAA, sharing the
// deposit by covered samples) and the fragment writes the whole disc's area at
// once. The area is continuous across the one-texel boundary, so a size animated
// through it never steps in brightness.

// The light deposit: the whole area on the one-texel path (radius 0), the
// plain area ramp over the disc otherwise.
static inline float4 particleLightDeposit(float2 local, float radius, float4 color) {
    if (radius <= 0.0) {
        // One texel, the whole area: straight linear light out.
        if (color.a <= 0.0) { return float4(0.0); }
        return float4(color.rgb, color.a);
    }
    // Plain area coverage, never remapped: the share of this texel the disc
    // covers, so the total deposit is the disc's area wherever it lands on the
    // texel grid, and continuous with the one-texel path at a one-texel diameter.
    float2 pixel = abs(float2(dfdx(local).x, dfdy(local).y));
    float coverage = ollin_unit_disc_square_coverage(local / radius, 0.5 * pixel / radius);
    float a = color.a * coverage;
    if (a <= 0.0) { discard_fragment(); }
    return float4(color.rgb, a);
}

// What a light particle's vertex works out once for its quad or its point: the
// square's half-extent from the center in points, the radius the fragment
// reads (0 on the one-texel path), and the color with the area folded in there.
// `pointHalfTexels` is the one-texel path's half-extent in texels: a half for
// the multisampled texel-wide square, a little over one for the bilinear splat.
static inline void particleLightLayout(OllinParticle pt, constant Uniforms &uniforms,
                                       float pointHalfTexels,
                                       thread float2 &halfExtent, thread float &radius,
                                       thread float4 &color) {
    // One canvas point is `pixelScale` texels; a texel is `texel` points on each axis.
    float2 texel = 1.0 / max(uniforms.pixelScale, float2(1e-6));
    float diameterTexels = pt.size * max(uniforms.pixelScale.x, uniforms.pixelScale.y);
    if (diameterTexels <= 1.0) {
        // The point path: a square `pointHalfTexels` texels each way, so it
        // covers the texel holding the point (or the centers with a share of
        // it); the fragment deposits the disc's whole area in texels.
        halfExtent = pointHalfTexels * texel;
        radius = 0.0;
        float areaTexels = 0.78539816339 * diameterTexels * diameterTexels;
        color = float4(pt.color.rgb, pt.color.a * areaTexels);
    } else {
        // The disc path: the square grown by one texel for the coverage ramp.
        radius = max(pt.size, 0.0) * 0.5;
        halfExtent = float2(radius + max(texel.x, texel.y));
        color = pt.color;
    }
}

struct ParticleLightOut {
    float4 position [[position]];
    float2 local;     // fragment offset from the particle center, in sketch points
    float  radius;    // disc radius in points; 0 marks the one-texel point path
    float4 color;     // linear light rgb; a = weight (the area is folded in on the point path)
};

// A particle of no size carries no light (a spray marks its unused slots this
// way): every vertex on one spot outside the frame, so it is gone before the
// rasterizer and costs nothing past this.
static inline ParticleLightOut particleLightNothing() {
    ParticleLightOut out;
    out.position = float4(2.0, 2.0, 0.0, 1.0);
    out.local = float2(0.0);
    out.radius = 0.0;
    out.color = float4(0.0);
    return out;
}

vertex ParticleLightOut ollin_particle_light_vertex(uint vid [[vertex_id]],
                                                    uint iid [[instance_id]],
                                                    const device OllinParticle *particles [[buffer(0)]],
                                                    constant Uniforms &uniforms [[buffer(1)]]) {
    OllinParticle pt = particles[iid];
    if (!(pt.size > 0.0)) { return particleLightNothing(); }
    float2 halfExtent;
    ParticleLightOut out;
    particleLightLayout(pt, uniforms, 0.5, halfExtent, out.radius, out.color);
    float2 local = particleCorners[vid] * halfExtent;
    out.position = particleClip(pt.position + local, uniforms);
    out.local = local;
    return out;
}

fragment float4 ollin_particle_light_fragment(ParticleLightOut in [[stage_in]]) {
    return ollin_blend_ready(particleLightDeposit(in.local, in.radius, in.color));
}

// The same light as one point primitive: the square's side is the quad's
// extent in texels on the coarser axis (a one-texel point is a one-texel
// square either way), and the fragment reads its offset in points from its
// own place on the attachment, as the mark does.

static inline ParticlePointOut particlePointNothing() {
    ParticlePointOut out;
    out.position = float4(2.0, 2.0, 0.0, 1.0);
    out.pointSize = 0.0;
    out.center = float2(0.0);
    out.unit = float2(0.0);
    out.radius = 0.0;
    out.color = float4(0.0);
    return out;
}

// The point for a light particle laid out by `particleLightLayout`: the
// square's side in texels is the half-extent doubled on the coarser axis.
static inline ParticlePointOut particleLightPoint(OllinParticle pt, constant Uniforms &uniforms,
                                                  float2 halfExtent, float radius, float4 color,
                                                  bool localInTexels) {
    float2 texel = 1.0 / max(uniforms.pixelScale, float2(1e-6));
    float sideTexels = min(2.0 * max(halfExtent.x * uniforms.pixelScale.x,
                                     halfExtent.y * uniforms.pixelScale.y),
                           particleMaxPointSize);
    ParticlePointOut out;
    out.position = particleClip(pt.position, uniforms);
    out.pointSize = sideTexels;
    out.center = pt.position * uniforms.pixelScale;
    out.unit = localInTexels ? float2(1.0) : texel;
    out.radius = radius;
    out.color = color;
    return out;
}

vertex ParticlePointOut ollin_particle_light_point_vertex(uint vid [[vertex_id]],
                                                          const device OllinParticle *particles [[buffer(0)]],
                                                          constant Uniforms &uniforms [[buffer(1)]]) {
    OllinParticle pt = particles[vid];
    if (!(pt.size > 0.0)) { return particlePointNothing(); }
    float2 halfExtent; float radius; float4 color;
    particleLightLayout(pt, uniforms, 0.5, halfExtent, radius, color);
    return particleLightPoint(pt, uniforms, halfExtent, radius, color, false);
}

fragment float4 ollin_particle_light_point_fragment(ParticlePointOut in [[stage_in]]) {
    return ollin_blend_ready(particleLightDeposit(particlePointOffset(in), in.radius, in.color));
}

// MARK: - GPU particles as light, single-sample
//
// The same light as above, drawn into a single-sample layer (an accumulator
// whose pass holds nothing but light particles, which needs no multisampling
// and is held in single precision). A point at or under one texel spreads its
// area over the four texels around it in bilinear shares, (1 - |dx|)(1 - |dy|)
// from each texel's center, which sum to one wherever the point falls, so its
// light is kept exactly below a pixel and it lands where a multisampled one-
// texel square would (the same box over the texel grid, without its eight-
// sample steps). The square reaches a sixteenth of a texel past one texel on
// each side, so every center with a share is inside it whatever the
// rasterizer's snapping; one at a whole texel or more has none and is
// discarded. A disc over one texel takes the area ramp exactly as above.

// The splat's deposit: the bilinear share on the one-texel path, where `local`
// is the offset in texels, the area ramp over a disc, where it is in points.
static inline float4 particleSplatDeposit(float2 local, float radius, float4 color) {
    if (radius <= 0.0) {
        float2 share = max(1.0 - abs(local), 0.0);
        float a = color.a * share.x * share.y;
        if (a <= 0.0) { discard_fragment(); }
        return float4(color.rgb, a);
    }
    return particleLightDeposit(local, radius, color);
}

vertex ParticleLightOut ollin_particle_splat_vertex(uint vid [[vertex_id]],
                                                    uint iid [[instance_id]],
                                                    const device OllinParticle *particles [[buffer(0)]],
                                                    constant Uniforms &uniforms [[buffer(1)]]) {
    OllinParticle pt = particles[iid];
    if (!(pt.size > 0.0)) { return particleLightNothing(); }
    float2 halfExtent;
    ParticleLightOut out;
    particleLightLayout(pt, uniforms, 1.0625, halfExtent, out.radius, out.color);
    float2 local = particleCorners[vid] * halfExtent;
    out.position = particleClip(pt.position + local, uniforms);
    // In texels for the point path, so the fragment reads its offset from the
    // texel's center directly; in points for the disc path, as above.
    out.local = out.radius <= 0.0 ? particleCorners[vid] * 1.0625 : local;
    return out;
}

fragment float4 ollin_particle_splat_fragment(ParticleLightOut in [[stage_in]]) {
    return particleSplatDeposit(in.local, in.radius, in.color);
}

// The splat as one point primitive: a square of 2.125 texels on the one-texel
// path, whose offset the fragment reads in texels, the disc's in points.

vertex ParticlePointOut ollin_particle_splat_point_vertex(uint vid [[vertex_id]],
                                                          const device OllinParticle *particles [[buffer(0)]],
                                                          constant Uniforms &uniforms [[buffer(1)]]) {
    OllinParticle pt = particles[vid];
    if (!(pt.size > 0.0)) { return particlePointNothing(); }
    float2 halfExtent; float radius; float4 color;
    particleLightLayout(pt, uniforms, 1.0625, halfExtent, radius, color);
    return particleLightPoint(pt, uniforms, halfExtent, radius, color, radius <= 0.0);
}

fragment float4 ollin_particle_splat_point_fragment(ParticlePointOut in [[stage_in]]) {
    return particleSplatDeposit(particlePointOffset(in), in.radius, in.color);
}

// MARK: - 3D point cloud (instanced splats)
//
// One instanced quad per point, billboarded in camera (view) space so it always
// faces the camera, sized in world units (perspective shrinks distant points).
// Positions are world space and reach clip space through the camera's view +
// projection (Uniforms3D at index 2), not the 2D viewport mapping. The disc and
// its sub-pixel area-conserving anti-aliasing reuse diskCoverage/perceptualCoverage
// exactly like the GPU-particle path, so a cloud of tiny splats fades by area
// rather than flickering. Straight-alpha out, so `.add` sums splats as light.

struct PointOut {
    float4 position [[position]];
    float2 local;     // billboard offset from the point center (view-space units)
    float  radius;    // disc radius (world units)
    float4 color [[flat]];   // straight RGBA, the tone in linear light
};

vertex PointOut ollin_point_vertex(uint vid [[vertex_id]],
                                   uint iid [[instance_id]],
                                   const device OllinPoint *points [[buffer(0)]],
                                   constant Uniforms3D &u [[buffer(2)]],
                                   constant float4 &placesFrom [[buffer(6)]]) {
    OllinPoint pt = points[iid];
    pt.position.xyz -= placesFrom.xyz;

    // Two triangles forming a quad in [-1, 1], grown a little past the disc radius
    // so the anti-aliasing halo has room inside the covered area (cf. the particle
    // path's +2pt margin, here a proportional world-space margin).
    const float2 corners[6] = { float2(-1, -1), float2(1, -1), float2(1, 1),
                                float2(-1, -1), float2(1, 1), float2(-1, 1) };
    float radius = max(pt.size * 0.5, 0.0);
    float2 corner = corners[vid] * (radius * 1.3 + 1e-4);

    // Billboard in camera space: offset the center by the corner in the camera's
    // x/y plane (so the quad always faces the camera), then project.
    float4 viewPos = u.view * float4(pt.position.xyz, 1.0);
    viewPos.xy += corner;

    PointOut out;
    out.position = u.projection * viewPos;
    out.local = corner;
    out.radius = radius;
    out.color = pt.color;
    return out;
}

fragment float4 ollin_point_fragment(PointOut in [[stage_in]],
                                     constant OllinPeel &peel [[buffer(10), function_constant(kOllinPeel)]],
                                     depth2d<float> peelDepth [[texture(29), function_constant(kOllinPeel)]]) {
    float fillCov, strokeCov;
    diskCoverage(in.local, float2(in.radius), 0.0, 0.0, 0.0, fillCov, strokeCov);
    float a = in.color.a * fillCov;
    // Discard (not just zero out) the transparent corners of the billboard quad.
    // In a 3D depth pass the quad writes depth across its whole area, so a near
    // splat's invisible corner would occlude farther splats behind it — the black
    // rectangles where dense dots overlap. Discarding writes neither color nor
    // depth, so only the disc itself participates in occlusion.
    if (a <= 0.0) { discard_fragment(); }
    // The hidden layer keeps only what lies behind the first layer (a splat faces
    // the eye, so it has no slope of its own).
    if (kOllinPeel && ollin_peel_rejects(in.position.xy, in.position.z, 1.0, peelDepth, peel)) {
        discard_fragment();
    }
    // Linearize the sRGB tone and emit straight-alpha into the linear float target.
    return ollin_blend_ready(float4(srgbToLinear(in.color.rgb), a));
}

// MARK: - Lines in 3D
//
// A line through the camera was projected and expanded on the CPU by the stroke
// expander, so its joins, caps, and anti-aliasing fringe are the 2D stroke's. Each
// vertex carries the world point of the path vertex it was laid out around and
// its offset from that point's projection, in canvas points: the vertex shader
// projects the point through this pass's camera (a stereo eye, a jittered
// projection) and moves the result by the offset on screen, which keeps the
// point's depth and the expander's width. Coverage and the offset are
// interpolated without the perspective divide, so the fringe ramps across a pixel
// the way the 2D fringe does however steeply the line recedes; the color and the
// depth keep the divide, so they change along the line where the line actually is.

struct LineOut {
    float4 position [[position]];
    float4 color;                                // rgb = sRGB stroke color, a = paint alpha
    float coverage [[center_no_perspective]];    // the fringe's coverage, screen-linear
    float far [[center_no_perspective]];         // the same toward the opposite edge
    float2 offset [[center_no_perspective]];     // canvas points from the centerline
    float viewDepth;                             // view z of the centerline under this pixel
    float4 depthRows [[flat]];                   // the projection's z and w rows (z, 1 terms)
    float unitsPerPoint [[flat]];                // view units per canvas point at w = 1
};

vertex LineOut ollin_line_vertex(uint vid [[vertex_id]],
                                 const device OllinLineVertex *vertices [[buffer(0)]],
                                 constant Uniforms3D &u [[buffer(2)]]) {
    OllinLineVertex v = vertices[vid];
    float4 viewPos = u.view * float4(v.position.xyz, 1.0);
    float4 clip = u.projection * viewPos;
    // The offset in canvas points (y down) as an NDC step, scaled by w so it
    // survives the perspective divide unchanged.
    float2 step = float2(v.offset.x * 2.0 / u.viewport.x, -v.offset.y * 2.0 / u.viewport.y);
    LineOut out;
    out.position = float4(clip.xy + step * clip.w, clip.z, clip.w);
    out.color = v.color;
    out.coverage = v.coverage;
    out.far = v.far;
    // A stamp of a brush (w of 2) is one face at one depth, so the distance its
    // pull is measured over is the whole reach everywhere on it: two stamps at
    // one depth then write one depth, and the later one draws over the earlier
    // as it does in a 2D stroke. The length handed on is `kLineDepthReach`,
    // declared with the fragment below; anything at or past it reads the same.
    out.offset = v.position.w > 1.5 ? float2(2.0, 0.0) : v.offset;
    out.viewDepth = viewPos.z;
    // Clip z and w read only the view depth (a stereo eye's shear and a jitter
    // move x and y), so two pairs of terms carry the whole depth mapping.
    out.depthRows = float4(u.projection[2][2], u.projection[3][2],
                           u.projection[2][3], u.projection[3][3]);
    out.unitsPerPoint = 2.0 / (u.projection[1][1] * u.viewport.y);
    return out;
}

// The 2D fringe's arithmetic: how much of the pixel the line covers, from the
// expander's two edge distances, remapped to perceptual alpha, the paint's own
// alpha kept linear.
static inline float4 ollin_line_color(LineOut in) {
    float3 lin = srgbToLinear(in.color.rgb);
    float a = in.color.a * perceptualCoverage(ollin_fringe_coverage(float2(in.coverage, in.far)));
    return float4(lin, a);
}

// A pass with no depth attachment (the accumulating canvas) draws the line over.
fragment float4 ollin_line_fragment(LineOut in [[stage_in]]) {
    return ollin_blend_ready(ollin_line_color(in));
}

// How far a line's depth is pulled toward the eye. A line drawn on a surface
// shares the surface's depth only along its centerline: across its width the
// surface tilts away while the line holds one depth, so on a floor seen at a low
// angle the outer half of the line sinks into it. The surface's depth departs
// from the line's in step with the distance from the centerline, so the pull
// grows with that distance too, at `kLineDepthSlope`: the cotangent of the lowest
// angle a surface can be seen at and still keep the line (10 is about 6 degrees).
// The pull follows the distance out to `kLineDepthReach` points and no farther,
// which keeps a line up to three points wide whole on such a floor; past that a
// wide line's outer edge may sink into a grazing floor rather than every wide
// line showing through whatever stands just in front of it. `kLineDepthBase` is
// the pull at the centerline, settling a line drawn exactly on a surface in the
// line's favor whichever was drawn first. All three are shares of the distance,
// so the pull looks the same near and far; what it costs is that a line that
// close behind a surface (a few percent of its distance at most) shows through.
constant float kLineDepthSlope = 10.0;
constant float kLineDepthReach = 2.0;
constant float kLineDepthBase = 0.0005;

// The depth a fragment writes holds for every sample of its pixel, while the
// surface under it is tested sample by sample, half a pixel either side of the
// pixel's center. So the distance the pull is measured over starts half a point
// out: without it the samples on the near side of a pixel beat the line even at
// its centerline, which reads as pale flecks inside solid ink on a grazing floor.
constant float kLineSampleReach = 0.5;

struct LineDepthOut {
    float4 color [[color(0)]];
    float depth [[depth(any)]];
};

// The pull is worked out per pixel rather than per vertex: a long segment
// receding from the camera is a sliver whose two ends sit at very different
// distances, and a pulled depth set at its corners and blended across it comes
// out short on one side. The centerline's view depth under the pixel is exact
// (the ribbon is planar in view space), so the depth written here is too.
fragment LineDepthOut ollin_line_depth_fragment(LineOut in [[stage_in]],
                                                constant OllinPeel &peel [[buffer(10), function_constant(kOllinPeel)]],
                                                depth2d<float> peelDepth [[texture(29), function_constant(kOllinPeel)]]) {
    float4 rows = in.depthRows;
    float w = rows.z * in.viewDepth + rows.w;       // the centerline's distance (1 if orthographic)
    float reach = min(length(in.offset) + kLineSampleReach, kLineDepthReach);
    float share = kLineDepthBase + reach * in.unitsPerPoint * kLineDepthSlope;
    float z = in.viewDepth + share * w;              // toward the eye, which looks down -z
    LineDepthOut out;
    out.color = ollin_blend_ready(ollin_line_color(in));
    out.depth = clamp((rows.x * z + rows.y) / (rows.z * z + rows.w), 0.0, 1.0);
    // The hidden layer keeps only what lies behind the first layer, tested on the
    // depth the line writes (a ribbon faces the eye, so it has no slope of its own).
    if (kOllinPeel && ollin_peel_rejects(in.position.xy, out.depth, 1.0, peelDepth, peel)) {
        discard_fragment();
    }
    return out;
}

// MARK: - Feature edges (hidden-line solids)
//
// Where a copy stands, measured from the frame's origin. The copies a sketch lists
// arrive measured from it, and `placesFrom` is zero. The ones a kernel places are in
// the sketch's own world, and it is the origin, taken off the copy's place before
// the matrix turns a vertex, while both are whole numbers of the same size.
static inline float4x4 ollin_copy_model(OllinMeshInstance copy, float4 placesFrom) {
    float4x4 model = copy.model;
    model[3].xyz -= placesFrom.xyz;
    return model;
}

// A mesh's feature edges drawn over its faces as lines (`featureEdges`): each
// edge is a round-capped segment on the canvas, placed here per copy through
// the copy's matrix, so ten thousand boxes are one instanced draw beside their
// solid draw. Coverage is the 2D fringe's ramp worked out per pixel from the
// distance to the projected segment, which is the expander's profile along the
// sides and a round cap at each end, so three edges meeting at a box's corner
// close into one. The depth is the line path's pulled depth, taken at the
// nearest point of the segment, so a near solid hides a far edge and a face
// never hides its own. Like the line path, the core writes depth and the
// fringe only tests it.

struct EdgeOut {
    float4 position [[position]];
    float2 canvas [[center_no_perspective]];   // this fragment, in canvas points
    float4 ends [[flat]];                      // the projected ends, canvas points
    float2 halfWidths [[flat]];                // the half width at each end, canvas points
    float2 viewDepths [[flat]];                // view z at each end
    float4 color [[flat]];                     // rgb = sRGB stroke color, a = paint alpha
    float4 depthRows [[flat]];                 // the projection's z and w rows (z, 1 terms)
    float unitsPerPoint [[flat]];              // view units per canvas point at w = 1
};

// The anti-aliasing fringe, in canvas points: the 2D stroke's.
constant float kEdgeFringe = 1.0;

// The instanced mesh's normal transform, defined with its vertex function below.
static inline float3 ollin_instance_normal(float3x3 lin, float3 n);

vertex EdgeOut ollin_edge_vertex(uint vid [[vertex_id]],
                                 uint iid [[instance_id]],
                                 const device OllinMeshEdge *edges [[buffer(0)]],
                                 constant Uniforms3D &u [[buffer(2)]],
                                 const device OllinMeshInstance *copies [[buffer(4)]],
                                 constant OllinEdgeStyle &style [[buffer(5)]],
                                 constant float4 &placesFrom [[buffer(6)]]) {
    OllinMeshEdge e = edges[vid / 6];
    float4x4 model = ollin_copy_model(copies[iid], placesFrom);
    EdgeOut out;
    out.color = style.color;
    out.depthRows = float4(u.projection[2][2], u.projection[3][2],
                           u.projection[2][3], u.projection[3][3]);
    out.unitsPerPoint = 2.0 / (u.projection[1][1] * u.viewport.y);
    out.canvas = float2(0.0);
    out.ends = float4(0.0);
    out.halfWidths = float2(0.0);
    out.viewDepths = float2(-1.0);
    // A corner that draws nothing: nearer than the near plane, so the triangle clips away.
    out.position = float4(0.0, 0.0, 2.0, 1.0);

    float4 va = u.view * (model * float4(e.a.xyz, 1.0));
    float4 vb = u.view * (model * float4(e.b.xyz, 1.0));
    bool perspective = u.projection[2][3] != 0.0;

    // Whether this edge shows on this copy. The faces' normals go to view space
    // by the instanced mesh's own transform, so a mirrored copy faces the way it
    // looks.
    int kind = int(e.a.w + 0.5);
    float2 outward = float2(0.0);
    if (kind != 0) {
        float3x3 lin = float3x3(model[0].xyz, model[1].xyz, model[2].xyz);
        float3x3 viewLin = float3x3(u.view[0].xyz, u.view[1].xyz, u.view[2].xyz);
        float3 n0 = viewLin * ollin_instance_normal(lin, e.normal0.xyz);
        float3 n1 = viewLin * ollin_instance_normal(lin, e.normal1.xyz);
        float3 toEye = perspective ? -(va.xyz + vb.xyz) * 0.5 : float3(0.0, 0.0, 1.0);
        bool front0 = dot(n0, toEye) > 0.0, front1 = dot(n1, toEye) > 0.0;
        bool shows = kind == 1 ? (front0 || front1 || style.closed < 0.5) : (front0 != front1);
        if (!shows) return out;
        // A curved surface's silhouette runs beside a face seen nearly edge on,
        // whose depth comes toward the eye faster across the line's width than
        // any pull keeps up with, so the line is set just outside the contour:
        // both faces lean outward there, and their normals on the canvas say
        // which side that is (view y up, canvas y down).
        if (kind == 2) {
            float3 lean = n0 + n1;
            outward = float2(lean.x, -lean.y);
        }
    }

    // Cut at the near plane (clip z reaches w there), never dragged
    // around behind the eye.
    float4 ca = u.projection * va, cb = u.projection * vb;
    float da = ca.w - ca.z - 1e-6 * abs(ca.w), db = cb.w - cb.z - 1e-6 * abs(cb.w);
    if (da < 0.0 && db < 0.0) return out;
    if (da < 0.0) {
        float t = da / (da - db);
        ca = mix(ca, cb, t);
        va = mix(va, vb, t);
    } else if (db < 0.0) {
        float t = db / (db - da);
        cb = mix(cb, ca, t);
        vb = mix(vb, va, t);
    }

    float2 pa = float2((ca.x / ca.w + 1.0) * 0.5 * u.viewport.x, (1.0 - ca.y / ca.w) * 0.5 * u.viewport.y);
    float2 pb = float2((cb.x / cb.w + 1.0) * 0.5 * u.viewport.x, (1.0 - cb.y / cb.w) * 0.5 * u.viewport.y);
    float ha = style.halfWidth, hb = style.halfWidth;
    if (style.worldUnits > 0.5) {
        // A weight in the world: the copy's own scale, then the projection's.
        float scale = (length(model[0].xyz) + length(model[1].xyz) + length(model[2].xyz)) / 3.0;
        float pointsPerUnit = u.projection[1][1] * u.viewport.y * 0.5;
        ha *= scale * pointsPerUnit / max(ca.w, 1e-9);
        hb *= scale * pointsPerUnit / max(cb.w, 1e-9);
    }

    // The quad that covers the segment's capsule. The pass draws into the
    // multisampled target, and a fragment's color reaches only the samples its
    // quad covers, so the quad has to hold every sample of a pixel it shades in
    // full. For the fringe its half width reaches the ramp's outer edge at the
    // wider end, where coverage is zero, as the CPU line's fringe does. For the
    // core it reaches past the core's edge by more than half a pixel's diagonal,
    // so a pixel with whole coverage at its center is whole in every sample.
    float2 along = pb - pa;
    float length2 = dot(along, along);
    float2 dir = length2 > 1e-12 ? along * rsqrt(length2) : float2(1.0, 0.0);
    float2 side = float2(-dir.y, dir.x);
    float2 shiftA = float2(0.0), shiftB = float2(0.0);
    if (any(outward != 0.0)) {
        float2 away = dot(outward, side) >= 0.0 ? side : -side;
        shiftA = away * ha;
        shiftB = away * hb;
    }
    float reach = style.core > 0.5 ? max(ha, hb) - 0.5 * kEdgeFringe + 0.75
                                   : max(ha, hb) + 0.5 * kEdgeFringe;
    // Two triangles, corners 0 1 2 and 2 1 3: 0 and 1 at the first end, 2 and 3
    // at the second, each corner taking its own end's clip depth.
    uint corner = vid % 6;
    uint c = corner < 3 ? corner : (corner == 3 ? 2u : (corner == 4 ? 1u : 3u));
    bool second = c >= 2;
    // The corner's place from its end's projection, the silhouette's shift
    // included, so the quad and the line it carries move together.
    float2 offset = (second ? shiftB : shiftA)
                  + (second ? dir : -dir) * reach + ((c & 1u) == 0u ? side : -side) * reach;
    float4 clip = second ? cb : ca;
    float2 step = float2(offset.x * 2.0 / u.viewport.x, -offset.y * 2.0 / u.viewport.y);
    out.position = float4(clip.xy + step * clip.w, clip.z, clip.w);
    out.canvas = (second ? pb : pa) + offset;
    out.ends = float4(pa + shiftA, pb + shiftB);
    out.halfWidths = float2(ha, hb);
    out.viewDepths = float2(va.z, vb.z);
    return out;
}

// How much of a pixel the edge covers, the 2D fringe's ramp across the
// distance from the segment, and where along the segment that distance is
// measured from (0 at the first end, 1 at the second).
static inline float ollin_edge_cover(EdgeOut in, thread float &distance, thread float &along) {
    float2 a = in.ends.xy, b = in.ends.zw;
    float2 ab = b - a;
    float length2 = dot(ab, ab);
    along = length2 > 1e-12 ? clamp(dot(in.canvas - a, ab) / length2, 0.0, 1.0) : 0.0;
    distance = length(in.canvas - (a + ab * along));
    float halfWidth = mix(in.halfWidths.x, in.halfWidths.y, along);
    return clamp((halfWidth + kEdgeFringe * 0.5 - distance) / kEdgeFringe, 0.0, 1.0);
}

static inline float4 ollin_edge_color(float4 color, float cover) {
    return float4(srgbToLinear(color.rgb), color.a * perceptualCoverage(cover));
}

// The line path's pulled depth (see `ollin_line_depth_fragment`), at the point
// of the segment nearest this pixel. Inverse view depth runs straight across
// the canvas under a perspective, so the depth there is exact, the caps' too.
static inline float ollin_edge_depth(EdgeOut in, float distance, float along) {
    float4 rows = in.depthRows;
    bool perspective = rows.z != 0.0;
    float za = in.viewDepths.x, zb = in.viewDepths.y;
    float z = perspective ? 1.0 / mix(1.0 / za, 1.0 / zb, along) : mix(za, zb, along);
    float w = rows.z * z + rows.w;
    float reach = min(distance + kLineSampleReach, kLineDepthReach);
    float share = kLineDepthBase + reach * in.unitsPerPoint * kLineDepthSlope;
    float pulled = z + share * w;
    return clamp((rows.x * pulled + rows.y) / (rows.z * pulled + rows.w), 0.0, 1.0);
}

// A pass with no depth attachment (the accumulating canvas) draws the edge over.
fragment float4 ollin_edge_fragment(EdgeOut in [[stage_in]]) {
    float distance, along;
    float cover = ollin_edge_cover(in, distance, along);
    if (cover <= 0.0) discard_fragment();
    return ollin_blend_ready(ollin_edge_color(in.color, cover));
}

// The core: whole coverage only, writing the pulled depth.
fragment LineDepthOut ollin_edge_core_fragment(EdgeOut in [[stage_in]],
                                               constant OllinPeel &peel [[buffer(10), function_constant(kOllinPeel)]],
                                               depth2d<float> peelDepth [[texture(29), function_constant(kOllinPeel)]]) {
    float distance, along;
    float cover = ollin_edge_cover(in, distance, along);
    if (cover < 1.0) discard_fragment();
    LineDepthOut out;
    out.color = ollin_blend_ready(ollin_edge_color(in.color, 1.0));
    out.depth = ollin_edge_depth(in, distance, along);
    if (kOllinPeel && ollin_peel_rejects(in.position.xy, out.depth, 1.0, peelDepth, peel)) {
        discard_fragment();
    }
    return out;
}

// The fringe: partial coverage only, tested against the pulled depth with the
// depth write off (the pass's depth state), so its soft edge never stops
// something drawn later behind it.
fragment LineDepthOut ollin_edge_fringe_fragment(EdgeOut in [[stage_in]],
                                                 constant OllinPeel &peel [[buffer(10), function_constant(kOllinPeel)]],
                                                 depth2d<float> peelDepth [[texture(29), function_constant(kOllinPeel)]]) {
    float distance, along;
    float cover = ollin_edge_cover(in, distance, along);
    if (cover <= 0.0 || cover >= 1.0) discard_fragment();
    LineDepthOut out;
    out.color = ollin_blend_ready(ollin_edge_color(in.color, cover));
    out.depth = ollin_edge_depth(in, distance, along);
    if (kOllinPeel && ollin_peel_rejects(in.position.xy, out.depth, 1.0, peelDepth, peel)) {
        discard_fragment();
    }
    return out;
}

// MARK: - 3D solid mesh (triangles)
//
// Solid triangle geometry (the box/sphere/… primitives) drawn through the camera
// with depth testing. Positions and normals are already world space — the model
// matrix and its normal matrix were baked in on the CPU (like the point cloud) —
// so the vertex shader only applies the camera's view + projection (Uniforms3D at
// index 2). With no lights set (`light.enabled == 0`) the fragment draws the
// surface flat in its color (the unlit look — set a light to shade the form); with
// lights it shades that color through a Blinn-Phong material — ambient + per-light
// diffuse + specular, directional/point/spot. The material's specular strength +
// specularSharpness are stored in the vertices' spare w slots. Opacity is the baked
// color's alpha. Straight-alpha out into the linear target.

struct MeshOut {
    float4 position [[position]];
    float3 normal;    // world-space normal, interpolated
    float3 worldPos;  // world-space position (point/spot lights + specular view dir)
    float4 color;     // baked surface (diffuse) color; alpha = opacity
};

vertex MeshOut ollin_mesh_vertex(uint vid [[vertex_id]],
                                 const device OllinMeshVertex *verts [[buffer(0)]],
                                 constant Uniforms3D &u [[buffer(2)]]) {
    OllinMeshVertex v = verts[vid];
    MeshOut out;
    out.worldPos = v.position.xyz;
    out.position = u.projection * (u.view * float4(v.position.xyz, 1.0));
    out.normal = v.normal.xyz;
    out.color = v.color;
    return out;
}

// MARK: - The ink line (inverted hull)
//
// A solid or textured mesh batch whose material carries an outline is drawn a
// second time through this pair: every vertex moves out along its normal by the
// line's width in *screen pixels* (the clip-space normal, scaled by the vertex's
// own clip w, so the push survives the perspective divide as a constant number
// of pixels at any distance, the way a pen line does), and the encoder culls the
// faces toward the eye, so of the hull only the rim past the silhouette lands.
// Depth-tested and written like the surface it rings, so a nearer shape hides a
// farther one's line. A vertex whose normal points straight at the eye has no
// screen direction to move in and stays put; its faces are the ones culled.
// The line's color is stored in `OllinMaterial.outline` (rgb linear, w = the width);
// alpha is the surface's own baked opacity, straight like the lit fragment's.

struct OutlineOut {
    float4 position [[position]];
    float4 color;
};

vertex OutlineOut ollin_mesh_outline_vertex(uint vid [[vertex_id]],
                                            const device OllinMeshVertex *verts [[buffer(0)]],
                                            constant OllinMaterial &mat [[buffer(1)]],
                                            constant Uniforms3D &u [[buffer(2)]]) {
    OllinMeshVertex v = verts[vid];
    float4 clip = u.projection * (u.view * float4(v.position.xyz, 1.0));
    // The normal through the view's rotation and the projection's x/y scale is the
    // direction the surface faces on screen; its length carries no meaning here.
    float3 nView = (u.view * float4(v.normal.xyz, 0.0)).xyz;
    float2 nClip = float2(u.projection[0][0] * nView.x, u.projection[1][1] * nView.y);
    float len = length(nClip);
    if (len > 1e-6) {
        // NDC spans two units across the viewport, so `width` pixels is
        // 2 * width / viewport of NDC; times clip w to survive the divide.
        float2 pixels = 2.0 * mat.outline.w / max(u.viewport, float2(1.0));
        clip.xy += (nClip / len) * pixels * clip.w;
    }
    OutlineOut out;
    out.position = clip;
    out.color = float4(mat.outline.rgb, v.color.a);
    return out;
}

fragment float4 ollin_mesh_outline_fragment(OutlineOut in [[stage_in]]) {
    return ollin_blend_ready(in.color);
}

// MARK: - Mover velocity (temporal AA)
//
// The velocity pass re-renders this frame's declared movers (`withMotion`) into
// an rg16Float screen-motion texture: per pixel, where the surface was last
// frame minus where it is now, in pixels, y-down (the texture's own
// orientation). Positions are already baked world space, so the previous
// position is `previousOfCurrent * p` (back through this frame's model matrix,
// forward through last frame's), projected by last frame's unjittered
// view·projection; the current side uses this frame's unjittered one. Both
// clip positions interpolate and divide per fragment, so the delta is
// perspective-exact along a triangle. A surface behind the previous camera has
// no previous screen position, so it writes the sentinel and the resolve keeps
// its depth-reprojection fallback there.

struct VelocityOut {
    float4 position [[position]];
    float4 curClip;
    float4 prevClip;
};

vertex VelocityOut ollin_mesh_velocity_vertex(uint vid [[vertex_id]],
                                              const device OllinMeshVertex *verts [[buffer(0)]],
                                              constant Uniforms3D &u [[buffer(2)]],
                                              constant OllinVelocityUniforms &vu [[buffer(3)]]) {
    float4 wp = float4(verts[vid].position.xyz, 1.0);
    VelocityOut out;
    out.position = u.projection * (u.view * wp);
    out.curClip = out.position;
    out.prevClip = vu.previousViewProjection * (vu.previousOfCurrent * wp);
    return out;
}

// The deforming form (`drawMesh(_:previous:)`): the sketch handed last frame's
// vertex positions, and the drawer baked them to world space through last
// frame's model matrix, so each vertex reads its own previous position from a
// second buffer instead of one transform carrying the whole range. Everything
// else is the pass above, so a mesh that both moves and changes shape writes
// the sum of the two motions and a still one writes the camera's alone.
vertex VelocityOut ollin_mesh_velocity_deform_vertex(uint vid [[vertex_id]],
                                                     const device OllinMeshVertex *verts [[buffer(0)]],
                                                     constant Uniforms3D &u [[buffer(2)]],
                                                     constant OllinVelocityUniforms &vu [[buffer(3)]],
                                                     const device float4 *previous [[buffer(4)]]) {
    float4 wp = float4(verts[vid].position.xyz, 1.0);
    VelocityOut out;
    out.position = u.projection * (u.view * wp);
    out.curClip = out.position;
    out.prevClip = vu.previousViewProjection * float4(previous[vid].xyz, 1.0);
    return out;
}

// The instanced form (`drawMesh(_:instances:)` inside `withMotion`): the base
// mesh arrives in local space, and each copy carries this frame's matrix
// (buffer 4, the instanced pass's own placements) and last frame's (buffer 5,
// the same copy's matrix one frame back, matched by its place in the list), so
// every copy writes its own motion in one draw.
vertex VelocityOut ollin_mesh_velocity_instanced_vertex(uint vid [[vertex_id]],
                                                        uint iid [[instance_id]],
                                                        const device OllinMeshVertex *verts [[buffer(0)]],
                                                        constant Uniforms3D &u [[buffer(2)]],
                                                        constant OllinVelocityUniforms &vu [[buffer(3)]],
                                                        const device OllinMeshInstance *instances [[buffer(4)]],
                                                        const device float4x4 *previous [[buffer(5)]]) {
    float4 local = float4(verts[vid].position.xyz, 1.0);
    float4 wp = instances[iid].model * local;
    VelocityOut out;
    out.position = u.projection * (u.view * wp);
    out.curClip = out.position;
    out.prevClip = vu.previousViewProjection * (previous[iid] * local);
    return out;
}

fragment float4 ollin_mesh_velocity_fragment(VelocityOut in [[stage_in]],
                                             constant Uniforms3D &u [[buffer(2)]]) {
    if (in.prevClip.w <= 0.0) { return float4(OLLIN_VELOCITY_NONE, 0.0, 0.0, 0.0); }
    float2 cur = in.curClip.xy / in.curClip.w;
    float2 prev = in.prevClip.xy / in.prevClip.w;
    // NDC (y-up) -> pixels (y-down): previous minus current, so the value points
    // at where the pixel's content came from (history = pixel + velocity).
    float2 v = (prev - cur) * float2(0.5, -0.5) * u.viewport;
    return float4(v, 0.0, 0.0);
}

// Shadow factor for the one casting light: 1 fully lit, 0 fully shadowed. Projects
// the receiver into the caster's clip space and PCF-compares against the depth the
// shadow pass stored. A normal-offset bias (scaled by the shadow texel's world size,
// so it's scale-invariant and grows at grazing angles) plus a small constant depth
// bias keep self-shadowing acne off without floating the contact (peter-panning).
// Kept self-contained so a softer technique (PCSS) or a ray-traced path can replace
// it here behind the same call.
static inline float shadowFactor(float3 worldPos, float3 n, float3 toLight,
                                 float4x4 lightVP, float texelWorld,
                                 depth2d_array<float> shadowMap, uint layer,
                                 sampler shadowSamp) {
    float cosTheta = clamp(dot(n, toLight), 0.0, 1.0);
    float3 biased = worldPos + n * (texelWorld * (1.5 + 2.0 * (1.0 - cosTheta)));
    float4 lc = lightVP * float4(biased, 1.0);
    if (lc.w <= 0.0) return 1.0;
    float3 ndc = lc.xyz / lc.w;
    // Outside the caster's box nothing was rendered, so treat the surface as lit.
    if (ndc.x < -1.0 || ndc.x > 1.0 || ndc.y < -1.0 || ndc.y > 1.0 || ndc.z > 1.0) return 1.0;
    float2 uv = ndc.xy * float2(0.5, -0.5) + 0.5;   // clip (y-up) -> texture (y-down)
    float ref = ndc.z - 0.0015;                     // small constant depth bias
    float2 texel = 1.0 / float2(shadowMap.get_width(), shadowMap.get_height());
    // 3x3 PCF with the hardware comparison sampler (lessEqual → fraction lit).
    float sum = 0.0;
    for (int dy = -1; dy <= 1; dy++) {
        for (int dx = -1; dx <= 1; dx++) {
            sum += shadowMap.sample_compare(shadowSamp, uv + float2(dx, dy) * texel, layer, ref);
        }
    }
    return sum / 9.0;
}

// Vogel (golden-angle) disk sample `i` of `n`, rotated by `rot` radians: a near-uniform
// spiral over the unit disk with a procedural count, so a tap budget can vary at runtime
// without a fixed offset table.
static inline float2 vogelDisk(int i, int n, float rot) {
    float r = sqrt((float(i) + 0.5) / float(n));
    float theta = float(i) * 2.39996323 + rot;   // 2.399… = the golden angle
    return float2(cos(theta), sin(theta)) * r;
}

// Percentage-Closer Soft Shadows for the 2D (directional/spot) caster: a shadow that is
// sharp at contact and blurs as it falls away (contact-hardening), 1 fully lit → 0 fully
// shadowed. Three phases (Fernando): (1) a blocker search averages the depth of
// texels nearer the light than the receiver; (2) the receiver/blocker separation estimates
// a penumbra width; (3) a variable-radius PCF kernel sized by that penumbra filters the
// edge. The separation ratio must be formed in depths linear in distance from the light: an
// orthographic (directional) map's ndc.z already is, so it uses the plain separation; a
// perspective (spot) map's ndc.z is not, so it linearizes via `linA` = the projection's
// [2][2] term (the only constant needed; the [3][2] term cancels in the ratio). `lightSize`
// is the max penumbra radius in shadow-map texels (the caller routes size 0 to the legacy
// hard `shadowFactor`); `taps` is the total budget, split between the two disks. Same
// normal-offset + constant bias and early-outs as `shadowFactor`. The blocker search reads
// raw stored depth through a plain (non-comparison) sampler; the PCF uses the comparison one.
static inline float shadowFactorPCSS(float3 worldPos, float3 n, float3 toLight,
                                     float4x4 lightVP, float texelWorld,
                                     float lightSize, float linA, int taps,
                                     depth2d_array<float> shadowMap, uint layer,
                                     sampler shadowSamp, sampler depthSamp) {
    float cosTheta = clamp(dot(n, toLight), 0.0, 1.0);
    float3 biased = worldPos + n * (texelWorld * (1.5 + 2.0 * (1.0 - cosTheta)));
    float4 lc = lightVP * float4(biased, 1.0);
    if (lc.w <= 0.0) return 1.0;
    float3 ndc = lc.xyz / lc.w;
    if (ndc.x < -1.0 || ndc.x > 1.0 || ndc.y < -1.0 || ndc.y > 1.0 || ndc.z > 1.0) return 1.0;
    float2 uv = ndc.xy * float2(0.5, -0.5) + 0.5;
    float ref = ndc.z - 0.0015;                      // same constant depth bias as legacy
    float2 texel = 1.0 / float2(shadowMap.get_width(), shadowMap.get_height());

    bool perspective = (linA < -1e-4);               // spot (perspective) vs directional (ortho)
    // Per-pixel disk rotation decorrelates the taps so the kernel doesn't band; deterministic
    // in worldPos, so a still frame is stable (no temporal crawl, and snapshot-reproducible).
    float rot = fract(sin(dot(worldPos.xy + worldPos.z, float2(12.9898, 78.233))) * 43758.5453)
                * 6.2831853;
    int blockerTaps = max(8, taps / 3);
    int pcfTaps = clamp(taps - blockerTaps, 12, 48);

    // Phase 1: blocker search. The search region grows toward the light for a perspective
    // map (a floor across the cone), stays fixed for a parallel one.
    float searchScale = perspective ? clamp(-ndc.z / linA, 0.05, 1.0) : 1.0;
    float searchRadius = lightSize * searchScale;
    float blockerSum = 0.0;
    int blockerCount = 0;
    // A plain center tap first: the Vogel disk's innermost sample sits a few texels
    // out, so a very thin occluder crossing only the receiver's own texel would
    // otherwise count zero blockers and return fully lit (a wire's shadow speckling
    // away where the legacy 3x3, which reads the center, still shadowed it).
    float dc = shadowMap.sample(depthSamp, uv, layer);
    if (dc < ref) { blockerSum += dc; blockerCount++; }
    for (int i = 0; i < blockerTaps; i++) {
        float d = shadowMap.sample(depthSamp, uv + vogelDisk(i, blockerTaps, rot) * searchRadius * texel, layer);
        if (d < ref) { blockerSum += d; blockerCount++; }
    }
    if (blockerCount == 0) return 1.0;               // no occluder found → fully lit
    float avgBlocker = blockerSum / float(blockerCount);

    // Phase 2: penumbra estimate from the receiver/blocker separation (linearized for the
    // perspective map), then the standard penumbra-width shaping heuristic.
    float ratio = perspective ? (ndc.z - avgBlocker) / (ndc.z + linA)   // linear: [3][2] cancels
                              : (ndc.z - avgBlocker);                    // ortho: plain separation
    float penumbra = clamp(abs(ratio) * 4.0, 0.0, 1.0) * lightSize + lightSize * 0.01;

    // Phase 3: variable-kernel PCF over the comparison sampler, sized by the penumbra.
    float sum = 0.0;
    for (int i = 0; i < pcfTaps; i++) {
        sum += shadowMap.sample_compare(shadowSamp, uv + vogelDisk(i, pcfTaps, rot) * penumbra * texel, layer, ref);
    }
    return sum / float(pcfTaps);
}

// PCF tap directions for the cube shadow — a roughly even spread over the sphere so
// the kernel softens edges and breaks up residual self-shadow stripes regardless of
// which cube face the receiver looks toward.
constant float3 cubePCFOffsets[20] = {
    float3( 1,  1,  1), float3( 1, -1,  1), float3(-1, -1,  1), float3(-1,  1,  1),
    float3( 1,  1, -1), float3( 1, -1, -1), float3(-1, -1, -1), float3(-1,  1, -1),
    float3( 1,  1,  0), float3( 1, -1,  0), float3(-1, -1,  0), float3(-1,  1,  0),
    float3( 1,  0,  1), float3(-1,  0,  1), float3( 1,  0, -1), float3(-1,  0, -1),
    float3( 0,  1,  1), float3( 0, -1,  1), float3( 0, -1, -1), float3( 0,  1, -1),
};

// Shadow factor for an omnidirectional (point) caster: 1 fully lit, 0 fully shadowed.
// **Mid-point shadow mapping.** The cube stores, per direction, the nearest occluder's
// linear distance to the light in R and the farthest in G (both normalized by the far
// plane, written by MIN/MAX-blending the scene with no face culling). The receiver shadows
// where its distance exceeds the **midpoint** (R+G)/2 — i.e. it compares against a point
// *inside* the occluder volume. That's robust where front/back-face schemes fail: a
// vertical face under a high light is near-edge-on (its own near face compares against a
// midpoint deeper inside the object, so no self-shadow stripe), and the floor under a
// sphere compares against the sphere's middle (no contact "donut"). No face culling is
// involved, so there's no edge-on culling ambiguity. R == 1 means no occluder in that
// direction (lit). A small bias covers the floor's own thin self-occlusion, and a 20-tap
// PCF softens the edges. Same swap-point shape as `shadowFactor`.
static inline float shadowFactorCube(float3 worldPos, float3 n, float3 lightPos,
                                     float farPlane, float texelWorld,
                                     texturecube_array<float> shadowCube, uint cube,
                                     sampler shadowSamp) {
    // A small **fixed** normal-offset (push the receiver along its normal toward the light)
    // plus a small **lit-eager** depth bias hold off self-occlusion (chiefly the floor,
    // which the overhead light sees as its own nearest surface so R≈G sits on it). Both are
    // kept flat on purpose: scaling the offset by grazing angle or by probed occluder
    // thickness clears the floor a touch tighter but fires at a box's bottom *corners*
    // (where the ray grazes the edge and reads thin), pushing that corner's sample off and
    // notching the base ("teeth"). A flat offset has no teeth; a softer PCF then blends the
    // small residual contact gap into a natural penumbra rather than a hard step.
    // A cube texel covers 2·d/N world units at distance d from the light, so the offset,
    // the bias, and the tap spread are all worked out from THIS receiver's own distance.
    // The caster's packed `texelWorld` is measured once, where the camera looks; using it
    // whole leaves every surface further out under-biased, which combs a wide floor with
    // rings of its own self-shadow. Only its scene-scale role is kept, as a floor under
    // the receiver-relative figure, so a receiver almost on top of the light still holds
    // an offset.
    float toReceiver = length(worldPos - lightPos);
    float texel = max(2.0 * toReceiver / float(OLLIN_POINT_SHADOW_RESOLUTION), texelWorld);
    float3 biased = worldPos + n * (texel * 2.0);
    float3 v = biased - lightPos;                          // light → receiver direction
    float current = length(v) / farPlane;                 // receiver distance (normalized)
    // Past the far plane the cube knows nothing, so shade lit rather than dark: the same
    // envelope the 2D casters state for a receiver outside their fitted frustum. Without
    // it a surface out there compares against an occluder nearer than itself and the
    // whole of it goes dim at once.
    if (current >= 1.0) return 1.0;
    // A surface the light grazes crosses many texels' worth of distance inside one texel,
    // so a flat bias holds only where the light strikes it near square on: a wide floor
    // under a low light combs itself with its own rings. Scale the *depth* bias by the
    // tangent of the incidence angle, capped so a near-edge-on surface cannot ask for an
    // unbounded one. The normal offset stays flat, because moving the sample is what
    // notches a box's bottom corners; a depth bias only makes the compare lit-eager. A
    // surface square on to the light has a tangent of zero, so it takes the plain bias.
    float ndl = max(dot(n, normalize(lightPos - worldPos)), 1e-3);
    float slope = min(sqrt(max(1.0 - ndl * ndl, 0.0)) / ndl, 12.0);
    float diskRadius = texel * 3.0;                        // PCF tap spread (world units)
    // The taps reach three texels out, so the slack has to cover the distance the surface
    // crosses over that whole spread, not over one texel.
    float bias = (texel / farPlane) * (0.6 + 2.0 * slope);
    float lit = 0.0;
    for (int i = 0; i < 20; i++) {
        float2 rg = shadowCube.sample(shadowSamp, v + cubePCFOffsets[i] * diskRadius, cube).rg;
        float midpoint = (rg.x + rg.y) * 0.5;              // midpoint of nearest+farthest
        // No occluder in this direction (R never reduced below the far clear) -> lit.
        lit += (rg.x >= 0.999 || current - bias <= midpoint) ? 1.0 : 0.0;
    }
    return lit / 20.0;
}

// MARK: - Scattering transmittance (translucency)
//
// The through-body half of `Material.scattering`: where the shadow-casting light
// strikes the far side of a thin body, the fraction that survives the crossing
// re-emerges on this side (an ear against the sun, a leaf, a candle's wall).
// Written from the published shadow-map translucency technique (see
// ATTRIBUTION.md): the caster's depth already stores, along each of its rays, the
// first surface the light met, so the gap between that and the receiver *is* the
// distance the light traveled inside the body, and a physically-based T(s) turns
// it into transmitted light.

// The fraction of light that crosses a slab `s` profile-units thick, per channel:
// the closed-form slab integral of the same Gaussian sum the diffusion kernel
// tabulates (`MetalRenderer.scatterKernel`: same weights, same variances, same
// per-channel falloff stretch; integrating each normalized 2D Gaussian over the
// plane at depth s leaves w·e^(−s²/2v)). **Kept in sync with the kernel by hand**
// (the `ollin_sdf_distance` rule): a change to either Gaussian table lands in
// both. The fit's dropped narrowest term is direct bounce, which a slab does not
// transmit, and is why T(0) < 1.
static inline float3 ollin_sss_transmit(float s, float3 falloff) {
    float3 sc = s / (0.001 + falloff);
    float3 s2 = sc * sc;
    return float3(0.100) * exp(s2 / -0.0968)
         + float3(0.118) * exp(s2 / -0.374)
         + float3(0.113) * exp(s2 / -1.134)
         + float3(0.358) * exp(s2 / -3.98)
         + float3(0.078) * exp(s2 / -14.82);
}

// The occluder's world distance along the light at one map position: one manual
// bilinear over the four neighboring texels (the plain sampler is nearest, shared
// with the cube, which can't filter; a single nearest tap quantizes the thickness
// to map texels, terracing a steep gradient into bands). Each corner linearizes
// *before* the blend, since blending perspective depths first would bend the
// ramp; across a silhouette in the map the blend ramps the thickness over one
// texel instead of stepping. `lin` = `OllinLighting.shadowLinearize`.
static inline float transmitOccluderDistance(float2 uv, float2 dims, float4 lin,
                                             depth2d_array<float> shadowMap, uint layer,
                                             sampler depthSamp) {
    float2 texel = 1.0 / dims;
    float2 tc = uv * dims - 0.5;
    float2 f = fract(tc);
    float2 corner = (floor(tc) + 0.5) / dims;
    // The caster's own layer of the map array (its slot index).
    float4 z = float4(shadowMap.sample(depthSamp, corner, layer),
                      shadowMap.sample(depthSamp, corner + float2(texel.x, 0.0), layer),
                      shadowMap.sample(depthSamp, corner + float2(0.0, texel.y), layer),
                      shadowMap.sample(depthSamp, corner + texel, layer));
    // Perspective (spot): d = [3][2] / (z + [2][2]); orthographic (directional):
    // d = ([3][2] − z) / [2][2].
    float4 d = (lin.z > 0.5) ? lin.y / (z + lin.x) : (lin.y - z) / lin.x;
    return mix(mix(d.x, d.y, f.x), mix(d.z, d.w, f.x), f.y);
}

// The transmitted fraction through the body from the 2D (directional/spot) map,
// gathered over the diffusion's own entry footprint (the published translucent-
// shadow-map treatment, see ATTRIBUTION.md). Light leaving this point did not
// enter the body at one point: it entered over a neighborhood about a scattering
// radius wide, so the gather reads the caster's depth at a fixed spiral of taps
// laterally spread in *profile units* (the transmit profile spans 0…3 over the
// scattering radius) and sums the same five Gaussians as `ollin_sss_transmit`
// over each tap's 3D path (depth² + lateral²), normalized per Gaussian so a
// constant-thickness slab reduces exactly to the slab form. **Load-bearing:**
// the footprint is sized by the scattering radius in world units, never in map
// texels: that is what keeps the read from re-exposing the caster mesh's own
// tessellation, whose facets the steep transmit exponential otherwise terraces
// into bands at grazing light angles (the smooth interpolated normal hides the
// facets everywhere else; a depth difference does not); and each tap keeps the
// bilinear per-corner-linearized read, so the small-radius limit degenerates to
// one smooth bilinear read, not to nearest-texel terracing.
//
// The receiver is projected shrunk along its normal so the sample can't slip off
// the silhouette into background texels (the receiver-side mirror of growing the
// caster's vertices, sized by the map texel like the shadow biases, so it's
// scale-invariant). Returns false outside the caster's box: no estimate, the
// same "shades as lit" envelope the shadow factors use, so the term simply skips
// there. A tap holding the far clear (nothing nearer the light) reads as
// zero-or-negative separation, clamped to zero: an unoccluded back face is an
// open sheet the light reaches directly, the leaf case. Taps landing outside the
// map drop from numerator and denominator together; the center tap is always
// inside, so the weights can't sum to zero.
static inline bool transmitGather2D(float3 worldPos, float3 n, float4x4 lightVP,
                                    float texelWorld, float4 lin, float4 scatter,
                                    depth2d_array<float> shadowMap, uint layer,
                                    sampler depthSamp, thread float3 &T) {
    float3 inner = worldPos - n * (texelWorld * 2.0);
    float4 lc = lightVP * float4(inner, 1.0);
    if (lc.w <= 0.0) return false;
    float3 ndc = lc.xyz / lc.w;
    if (ndc.x < -1.0 || ndc.x > 1.0 || ndc.y < -1.0 || ndc.y > 1.0 || ndc.z > 1.0) return false;
    float2 uv = ndc.xy * float2(0.5, -0.5) + 0.5;
    float2 dims = float2(shadowMap.get_width(), shadowMap.get_height());
    float dRecv = (lin.z > 0.5) ? lin.y / (ndc.z + lin.x) : (lin.y - ndc.z) / lin.x;
    // The same five-Gaussian fit as `ollin_sss_transmit` (weights, 2·variance
    // denominators), kept in sync by hand with it and `MetalRenderer.scatterKernel`
    // (the `ollin_sdf_distance` rule); the slab form stays verbatim beside this for
    // the cube/ray paths, so its instruction stream never moves.
    const float weights[5] = {0.100, 0.118, 0.113, 0.358, 0.078};
    const float denoms[5] = {0.0968, 0.374, 1.134, 3.98, 14.82};
    // A fixed equal-area spiral in profile units, center tap first. Deterministic
    // (no frame or pixel dependence), so exports reproduce.
    const float2 taps[13] = {
        float2( 0.000000,  0.000000),
        float2(-0.510864,  0.467993),
        float2( 0.085659, -0.976044),
        float2( 0.730127,  0.952321),
        float2(-1.364459, -0.241354),
        float2( 1.307140, -0.831496),
        float2(-0.440563,  1.638873),
        float2(-0.844857, -1.626720),
        float2( 1.840686,  0.672216),
        float2(-1.921216,  0.793050),
        float2( 0.928600, -1.984364),
        float2( 0.687702,  2.192502),
        float2(-2.076507, -1.203378),
    };
    float3 falloff = 0.001 + scatter.xyz;
    // Profile units → world: one profile unit is a third of the scattering
    // radius; world → map uv through the map's own texel size (for the spot's
    // perspective map, `texelWorld` is the frustum at the scene center, the same
    // approximation every shadow bias uses).
    float profileWorld = scatter.w / 3.0;
    // A per-point rotation of the spiral, hashed from the world position at a
    // fraction of the footprint's own scale (scene-scale-invariant): thirteen
    // taps quadrature a depth field with facet steps in it, and a fixed spiral
    // leaves that quadrature error spatially structured (a blocky moire against
    // the caster mesh's tessellation); rotating it per point turns the structure
    // into fine surface-glued noise the screen-space diffusion blur absorbs.
    // World-anchored, not screen-anchored, so it neither crawls under camera
    // motion nor differs between two renders of one frame (the export promise).
    float ang = hash13(worldPos * (64.0 / max(profileWorld, 1e-5))) * 6.2831853;
    float ca = cos(ang), sa = sin(ang);
    float3 num[5] = {float3(0.0), float3(0.0), float3(0.0), float3(0.0), float3(0.0)};
    float3 den[5] = {float3(0.0), float3(0.0), float3(0.0), float3(0.0), float3(0.0)};
    for (int i = 0; i < 13; i++) {
        float2 tp = float2(taps[i].x * ca - taps[i].y * sa,
                           taps[i].x * sa + taps[i].y * ca);
        float2 tuv = uv + tp * (profileWorld / (texelWorld * dims));
        if (tuv.x < 0.0 || tuv.x > 1.0 || tuv.y < 0.0 || tuv.y > 1.0) continue;
        float dOcc = transmitOccluderDistance(tuv, dims, lin, shadowMap, layer, depthSamp);
        float tW = max(dRecv - dOcc, 0.0);
        // Depth and lateral offset in per-channel profile units (the falloff
        // stretch: red diffuses farthest laterally too).
        float3 s = float3(tW / profileWorld) / falloff;
        float3 s2 = s * s;
        float3 r2 = float3(dot(tp, tp)) / (falloff * falloff);
        for (int k = 0; k < 5; k++) {
            float3 lateral = exp(r2 / -denoms[k]);
            num[k] += lateral * exp(s2 / -denoms[k]);
            den[k] += lateral;
        }
    }
    T = float3(0.0);
    for (int k = 0; k < 5; k++) {
        T += float3(weights[k]) * num[k] / max(den[k], 1e-6);
    }
    return true;
}

// The same thickness from a point caster's cube map, which already stores the
// nearest occluder's *linear* distance to the light (normalized by the far plane):
// the receiver's own distance minus the stored one is the crossing, no
// linearization needed. A direction holding the far clear reads as zero thickness
// (the open-sheet rule above).
static inline float transmitThicknessCube(float3 worldPos, float3 n, float3 lightPos,
                                          float farPlane, float texelWorld,
                                          texturecube_array<float> shadowCube, uint cube,
                                          sampler samp) {
    float texel = max(2.0 * length(worldPos - lightPos) / float(OLLIN_POINT_SHADOW_RESOLUTION),
                      texelWorld);
    float3 inner = worldPos - n * (texel * 2.0);
    float3 v = inner - lightPos;
    // This caster's own cube of the array (`cubeIndex`, assigned in slot order).
    float nearest = shadowCube.sample(samp, v, cube).r;
    if (nearest >= 0.999) return 0.0;
    return max(length(v) - nearest * farPlane, 0.0);
}

// MARK: - Light shaping (IES profiles + cookies)
//
// A point/spot light can carry an IES photometric profile (a real fixture's
// measured angular intensity, baked to a layer of the texture2d_array at
// fragment texture 10) and a spot can project a cookie image (a gobo/gel,
// a layer of the array at fragment texture 11). The packed layer indices are stored in
// `L.shaping.x/.y` (-1 = none) with the roll about the beam axis in `.z`, and
// the whole feature is gated by `light.iesEnabled`/`light.cookieEnabled` so a
// frame without it executes the exact prior instruction stream.

// The profile bake spans vertical 0…π across u (clamped) and azimuth 0…2π
// down v (wrapping, so atan2's signed angle samples straight through).
constexpr sampler ollinIESSampler(filter::linear, s_address::clamp_to_edge,
                                  t_address::repeat);
constexpr sampler ollinCookieSampler(filter::linear, address::clamp_to_edge);

// The light's tangent frame about its beam axis: a deterministic basis (the
// same up-reference convention the shadow framing uses) spun by the fixture's
// roll. Shared by the profile's azimuth and the cookie projection so one roll
// turns both, the way rotating a real fixture in its yoke does. The winding
// (`right = axis × ref`) is the projector convention: the cookie reads
// un-mirrored as seen from the light looking along its beam, like a slide in
// a projector, pinned by the cookie orientation probe.
static inline void ollin_light_frame(float3 axis, float roll,
                                     thread float3 &right, thread float3 &up) {
    float3 ref = (fabs(axis.y) > 0.99) ? float3(0.0, 0.0, 1.0) : float3(0.0, 1.0, 0.0);
    right = normalize(cross(axis, ref));
    up = cross(right, axis);
    if (roll != 0.0) {
        float c = cos(roll), s = sin(roll);
        float3 spun = right * c + up * s;
        up = up * c - right * s;
        right = spun;
    }
}

// The profile's intensity toward this surface: the vertical angle is measured
// off the light's axis (a spot's cone axis; a point light's packed fixture
// axis), the azimuth around it. Normalized 0…1 (1 = the fixture's brightest
// direction), multiplying the light's own intensity.
static inline float ollin_ies_sample(texture2d_array<float> profiles,
                                     OllinLight L, float3 toLight) {
    float3 axis = normalize(L.direction.xyz);
    float3 d = -toLight;                       // light → surface direction
    float u = acos(clamp(dot(d, axis), -1.0, 1.0)) * (1.0 / M_PI_F);
    float3 right, up;
    ollin_light_frame(axis, L.shaping.z, right, up);
    float v = atan2(dot(d, up), dot(d, right)) * (0.5 / M_PI_F);
    return profiles.sample(ollinIESSampler, float2(u, v), (uint)max(L.shaping.x, 0.0)).r;
}

// The cookie texel this surface sits behind: project onto the plane one unit
// down the beam and map the outer cone's footprint to the texture square, so
// the image's edges land at the cone edge and a wider cone projects it larger.
// Every point outside the square is also outside the cone (the square contains
// the cone's circle), so the edge clamp is never visible. Returns the linear
// rgb multiplier (premultiplied over black: transparent blocks like a gobo's
// metal). Behind the light there is no projection: black.
static inline float3 ollin_cookie_sample(texture2d_array<float> cookies,
                                         OllinLight L, float3 worldPos) {
    float3 axis = normalize(L.direction.xyz);
    float3 d = worldPos - L.position.xyz;
    float z = dot(d, axis);
    if (z <= 1e-6) return float3(0.0);
    float3 right, up;
    ollin_light_frame(axis, L.shaping.z, right, up);
    // tan of the outer half-angle from its packed cosine (clamped so an
    // ultra-wide cone keeps a finite footprint).
    float cosO = clamp(L.cosOuter, 0.05, 0.9995);
    float invSpan = cosO / (sqrt(max(1.0 - cosO * cosO, 1e-8)) * z);
    float uu = dot(d, right) * invSpan * 0.5 + 0.5;
    float vv = 0.5 - dot(d, up) * invSpan * 0.5;   // +up reads as the image's top
    return cookies.sample(ollinCookieSampler, float2(uu, vv),
                          (uint)max(L.shaping.y, 0.0)).rgb;
}

// The combined shaping on one punctual light's local copy: the profile scales
// intensity, the cookie tints diffuse + specular (both already premultiplied
// into the packed colors, so scaling the copy touches every shading model at
// once). Skipped entirely when the frame carries no shaping (the gates).
static inline void ollin_apply_light_shaping(thread OllinLight &L,
                                             constant OllinLighting &light,
                                             float3 toLight, float3 worldPos,
                                             texture2d_array<float> iesProfiles,
                                             texture2d_array<float> cookies) {
    if (L.kind < 1 || L.kind > 2) return;
    float scale = 1.0;
    if (light.iesEnabled != 0 && L.shaping.x >= 0.0) {
        scale = ollin_ies_sample(iesProfiles, L, toLight);
    }
    float3 tint = float3(scale);
    if (light.cookieEnabled != 0 && L.kind == 2 && L.shaping.y >= 0.0) {
        tint *= ollin_cookie_sample(cookies, L, worldPos);
    }
    L.color.rgb *= tint;
    L.specular.rgb *= tint;
}

// The same shaping as a tint, for a light read in place rather than copied:
// the factor `ollin_apply_light_shaping` scales the light's color by.
static inline float3 ollin_light_shaping_tint(constant OllinLight &L,
                                              constant OllinLighting &light,
                                              float3 toLight, float3 worldPos,
                                              texture2d_array<float> iesProfiles,
                                              texture2d_array<float> cookies) {
    if (L.kind < 1 || L.kind > 2) return float3(1.0);
    float scale = 1.0;
    if (light.iesEnabled != 0 && L.shaping.x >= 0.0) {
        scale = ollin_ies_sample(iesProfiles, L, toLight);
    }
    float3 tint = float3(scale);
    if (light.cookieEnabled != 0 && L.kind == 2 && L.shaping.y >= 0.0) {
        tint *= ollin_cookie_sample(cookies, L, worldPos);
    }
    return tint;
}

// MARK: - Atmosphere (fog + volumetric light)
//
// Participating-media single scattering over the frame's atmosphere constants
// (`light.fogColor` / `.fogParams` / `.fogParams2`, gated by `fogColor.w`): every
// 3D-shading fragment dims toward the fog color by the exact transmittance along its
// own eye-to-surface path (the closed-form height-fog integral), and, with a
// volumetric gain set, adds the light actually scattered into that path: a ray march
// with one un-filtered shadow-map tap per step, so cones, cookies, IES profiles, and
// cast shadows become beams and shafts in the air. The air itself is covered by a
// fullscreen backdrop draw (see ShaderIBL) marching the same integrand out to the far
// plane; the depth-tested surfaces, each fogged to its own depth, composite over it,
// so the two halves agree without any stored scene depth. Deterministic by
// construction: the march's start jitter is a pure function of pixel position, so
// exports and snapshots reproduce with no temporal history.

// Patterns laid in the world.
//
// A frame's places are measured from `light.worldOrigin`, a point near the camera,
// so they keep their digits wherever the scene stands. A pattern that belongs to
// the world has to take the point back, or it would jump when the point moves, and
// adding it to the place would spend the digits again. The CPU counts the point in
// the pattern's own cells for each draw, in doubles (`OllinMaterial.sparkleCells`
// and the fields after it), and a cell is named by its number started over every
// so many: with the start halfway round, a cell within half of that of the center
// keeps the number it has always had.
static inline float3 ollin_wrapped_cell(float3 c, float period) {
    float3 s = c + 0.5 * period;
    return s - period * floor(s / period) - 0.5 * period;
}

// 3D value noise that repeats every `period` lattice cells, and is `valueNoise`
// itself from half a period below the center to a cell short of half a period
// above it, where a cell and the next one both keep their numbers.
static inline float ollin_tiled_noise(float3 p, float period) {
    float3 i = floor(p), f = fract(p);
    f = f * f * (3.0 - 2.0 * f);
    float c000 = hash13(ollin_wrapped_cell(i + float3(0.0, 0.0, 0.0), period));
    float c100 = hash13(ollin_wrapped_cell(i + float3(1.0, 0.0, 0.0), period));
    float c010 = hash13(ollin_wrapped_cell(i + float3(0.0, 1.0, 0.0), period));
    float c110 = hash13(ollin_wrapped_cell(i + float3(1.0, 1.0, 0.0), period));
    float c001 = hash13(ollin_wrapped_cell(i + float3(0.0, 0.0, 1.0), period));
    float c101 = hash13(ollin_wrapped_cell(i + float3(1.0, 0.0, 1.0), period));
    float c011 = hash13(ollin_wrapped_cell(i + float3(0.0, 1.0, 1.0), period));
    float c111 = hash13(ollin_wrapped_cell(i + float3(1.0, 1.0, 1.0), period));
    float x00 = mix(c000, c100, f.x), x10 = mix(c010, c110, f.x);
    float x01 = mix(c001, c101, f.x), x11 = mix(c011, c111, f.x);
    return mix(mix(x00, x10, f.y), mix(x01, x11, f.y), f.z);
}

// The four-layer sum over it, every layer repeating over the same stretch: `ollin_fbm`
// itself over the same stretch as the first layer.
static inline float ollin_tiled_fbm(float3 p, float period) {
    float v = 0.0, amp = 0.5;
    for (int i = 0; i < 4; i++) {
        v += amp * ollin_tiled_noise(p, period);
        p *= 2.0; period *= 2.0; amp *= 0.5;
    }
    return v / 0.9375;
}

// Optical depth of the height-shaped medium along [0, t] of the ray o + s·r: density
// falls off with altitude as d·e^(−h·y), whose line integral has a closed form; the
// h = 0 (uniform) case and a ray whose height barely changes in the fog's own terms
// (k·t small, k = h·r.y) take its limits so the value is continuous there (a ray
// grazing the horizon must not pop). `lift` is the frame origin's height times the
// falloff (`fogParams2.w`), the part of the world height `o.y` leaves out.
static inline float ollin_fog_optical_depth(float3 o, float3 r, float t,
                                            float density, float falloff, float lift) {
    if (density <= 0.0 || t <= 0.0) return 0.0;
    if (falloff <= 1e-5) return density * t;
    float a = -falloff * o.y - lift;
    float base = density * exp(a);
    float k = falloff * r.y;
    float kt = k * t;
    if (fabs(kt) < 1e-4) return base * t;
    // From high above the fog or a long way down into it, the density at the eye and
    // the thickening along the way are past a float on their own (0 times infinity,
    // or infinity less infinity), so the depth is added up as a logarithm and raised
    // once, held under a float's top: past e^80 the fog is opaque anyway.
    if (fabs(a) > 60.0 || -kt > 60.0) {
        float path = kt > 0.0 ? log((1.0 - exp(-kt)) / k) : -kt + log((1.0 - exp(kt)) / -k);
        return exp(min(log(density) + a + path, 80.0));
    }
    return base * (1.0 - exp(-kt)) / k;
}

// Henyey-Greenstein phase, normalized so the isotropic case (g = 0) is 1: the gain
// dial then reads comparably at any anisotropy. `c` is the cosine between the
// direction to the light and the view ray, so forward scattering peaks when the view
// looks into the light.
static inline float ollin_hg_phase(float c, float g) {
    float g2 = g * g;
    float denom = 1.0 + g2 - 2.0 * g * c;
    return (1.0 - g2) / (denom * sqrt(max(denom, 1e-6)));
}

// Interleaved gradient noise: the march's per-pixel start offset, turning step
// banding into fine structured noise the present pass's dither absorbs. A pure
// function of pixel position (no frame term), so every export path reproduces.
static inline float ollin_ign(float2 p) {
    return fract(52.9829189 * fract(0.06711056 * p.x + 0.00583715 * p.y));
}

// One un-filtered shadow-map visibility tap for a march sample. The sample sits in
// the air, so there is no surface normal to bias along; the small constant depth
// bias alone suffices (an air sample is never its own occluder). Outside the
// caster's box nothing was rendered, so the air there counts as lit.
static inline float ollin_fog_shadow_tap(float3 p, float4x4 lightVP, uint layer,
                                         depth2d_array<float> shadowMap, sampler shadowSamp) {
    float4 lc = lightVP * float4(p, 1.0);
    if (lc.w <= 0.0) return 1.0;
    float3 ndc = lc.xyz / lc.w;
    if (ndc.x < -1.0 || ndc.x > 1.0 || ndc.y < -1.0 || ndc.y > 1.0 || ndc.z > 1.0) return 1.0;
    float2 uv = ndc.xy * float2(0.5, -0.5) + 0.5;
    return shadowMap.sample_compare(shadowSamp, uv, layer, ndc.z - 0.0015);
}

// MARK: - Volumes: the box, the lattice, and a cloud's shadow on a solid
//
// Shared by the volume composite (ShaderVolume.metal) and the lit mesh fragments
// below, which read a volume's light-transmittance grid for its shadow.

// The unit box [-0.5, 0.5]^3 crossed by o + t * d: the t interval inside it
// (empty when x >= y). `d` need not be unit length; a zero component is nudged
// so the slab test never forms 0 * inf under fast math. A ray running along a
// face (a zero component on that axis) is inside that axis's slab for its whole
// length when its origin is, a point exactly on the face included: the nudged
// inverse alone ended a face point's interval at 0 there, which left every
// lattice point on a face parallel to the light with no medium in front of it
// (a bright skin on the light grid's faces, and a shadow that faded short of
// the box's edge).
static inline float2 ollin_volume_box(float3 o, float3 d) {
    bool3 along = fabs(d) < 1e-12;
    float3 safe = select(d, copysign(float3(1e-12), d), along);
    float3 inv = 1.0 / safe;
    float3 a = (-0.5 - o) * inv;
    float3 b = (0.5 - o) * inv;
    float3 lo = min(a, b), hi = max(a, b);
    bool3 within = fabs(o) <= 0.5;
    lo = select(lo, select(float3(1e30), float3(-1e30), within), along);
    hi = select(hi, select(float3(-1e30), float3(1e30), within), along);
    return float2(max(max(lo.x, lo.y), lo.z), min(min(hi.x, hi.y), hi.z));
}

// A unit-box point's texture coordinate in a grid of `n` samples per axis: the
// samples span the box corner to corner, so a face reads its own samples
// exactly and the box's center reads between the middle two.
static inline float3 ollin_volume_uvw(float3 p, float3 n) {
    return ((clamp(p, -0.5, 0.5) + 0.5) * (n - 1.0) + 0.5) / n;
}

// A light-transmittance grid read at a unit-box point: how much of its light
// survives the medium from there to the light.
static inline float ollin_volume_grid_read(texture3d<float> lit, float3 p) {
    constexpr sampler s(filter::linear, address::clamp_to_edge, coord::normalized);
    float3 n = float3(lit.get_width(), lit.get_height(), lit.get_depth());
    return lit.sample(s, ollin_volume_uvw(p, n)).r;
}

// A cloud's shadow on a solid (`drawVolume` under `castShadows()`): per caster,
// the light left after the volume's medium along the surface's ray toward that
// caster's light, which the volume's light-transmittance grid (Behrens and
// Ratering's attenuation volume, held as optical depth) already holds for every
// point inside the box. From a surface outside the box the ray enters it at one
// face, and the grid there is the optical depth of the whole column beyond, so
// one trilinear read at the entry point, exponentiated, is the shadow; a
// surface inside the box reads at itself.
// A ray that misses the box, or whose light sits short of it, keeps the light.
// The factors fold into the per-caster dimmer the marched fields' shadows use.
static inline float4 ollin_resolve_volume_shadow(float3 worldPos, constant OllinLighting &light,
                                                 constant OllinVolumeShadow *volumes) {
    float4 factor = float4(1.0);
    int casters = min(light.shadowCasterCount, OLLIN_MAX_SHADOW_CASTERS);
    for (int v = 0; v < light.volumeShadowCount; v++) {
        constant OllinVolumeShadow &vs = volumes[v];
        float3 o = (vs.inverseModel * float4(worldPos, 1.0)).xyz;
        for (int c = 0; c < casters; c++) {
            if (vs.casts[c] <= 0.0) continue;
            int li = light.shadowCasters[c].lightIndex;
            if (li < 0 || li >= OLLIN_MAX_LIGHTS) continue;
            constant OllinLight &L = light.lights[li];
            float3 toLight;
            float reach = INFINITY;
            if (L.kind == 0) {
                toLight = normalize(L.direction.xyz);
            } else {
                float3 toward = L.position.xyz - worldPos;
                reach = length(toward);
                toLight = toward / max(reach, 1e-6);
            }
            float3 d = (vs.inverseModel * float4(toLight, 0.0)).xyz;
            float2 span = ollin_volume_box(o, d);
            float t0 = max(span.x, 0.0);
            if (span.y <= t0 || t0 >= reach) continue;
            factor[c] *= exp(-ollin_volume_grid_read(vs.lit[c], o + d * t0));
        }
    }
    return factor;
}

// The view ray's crossing of a spot's outer cone: the t-interval of o + t*r inside
// the cone, clipped to [0, tEnd], written to `span`. Bounding the march to this
// interval is what keeps a thin beam resolvable: strata spread over the whole ray
// straddle a beam a fraction of a stratum wide, and the beam dissolves into noise
// (or, un-jittered, vanishes outright, the observed failure). Only the transverse
// case is bounded; a ray running within the cone's angle of its axis sees a long
// glow anyway, so it keeps the full range (and the integrand's own cone test stays
// the arbiter of what actually contributes, so a loose span only costs samples).
static inline bool ollin_ray_cone_span(float3 o, float3 r, float tEnd,
                                       float3 apex, float3 axis, float cosOuter,
                                       thread float2 &span) {
    float3 co = o - apex;
    float rd = dot(r, axis);
    float cd = dot(co, axis);
    float cos2 = cosOuter * cosOuter;
    float a = rd * rd - cos2;
    if (a >= -1e-6) { span = float2(0.0, tEnd); return true; }  // ray runs along the beam
    float b = 2.0 * (rd * cd - cos2 * dot(co, r));
    float c = cd * cd - cos2 * dot(co, co);
    float disc = b * b - 4.0 * a * c;
    if (disc <= 0.0) return false;                              // never crosses the cone
    float sq = sqrt(disc);
    float t0 = (-b - sq) / (2.0 * a);
    float t1 = (-b + sq) / (2.0 * a);
    span = float2(max(min(t0, t1), 0.0), min(max(t0, t1), tEnd));
    if (span.y <= span.x) return false;
    // The interval is one nappe of the double cone; reject the mirror one behind
    // the apex (its samples would all fail the cone test anyway).
    float tm = 0.5 * (span.x + span.y);
    return cd + tm * rd > 0.0;
}

// The light scattered into the eye along [0, tEnd] of the view ray o + s*r: the
// volumetric march, one bounded sub-march per participating light. Directional and
// spot lights participate (a spot's cone, IES profile, and cookie shape the beam;
// the 2D-map caster's shadow carves the shafts); the point and area kinds sit out,
// because the punctual no-attenuation convention gives their air glow no distance
// shape to march. Each sample weights the light scattered at that depth by the
// transmittance back to the eye, so near air glows over far. When the frame set no
// fog, a small reference density stands in for the scattering coefficient and the
// light leg's extinction, so beams still form (and still bound) while the view
// path keeps zero dimming (the dark-stage look).
static inline float3 ollin_fog_inscatter(float3 o, float3 r, float tEnd, float2 pixel,
                                         constant OllinLighting &light,
                                         depth2d_array<float> shadowMap, sampler shadowSamp,
                                         texture2d_array<float> iesProfiles,
                                         texture2d_array<float> cookies) {
    float gain = light.fogParams.z;
    if (gain <= 0.0 || tEnd <= 1e-5 || light.enabled == 0) return float3(0.0);
    int steps = clamp(int(light.fogParams2.x), 4, 160);
    float g = light.fogParams.w;
    float extinction = light.fogParams.x;
    float falloff = light.fogParams.y;
    // Both are densities at the world's own height 0; the origin's height joins the
    // exponent where each is read (`lift`).
    float lift = light.fogParams2.w;
    float scatterBase = extinction > 0.0 ? extinction : 0.05;
    float3 sum = float3(0.0);
    for (int li = 0; li < light.lightCount; li++) {
        OllinLight L0 = light.lights[li];
        if (L0.kind != 0 && L0.kind != 2) continue;
        // Which caster this light is, if it throws through a 2D map, and which layer
        // of the array that map is (the slot index). Every caster in the frame's list
        // carves its own beam. A cube or ray-traced caster is skipped: an air sample
        // has no map to read there, so its beam stays undimmed, which is what the
        // single-caster path did for the same kinds.
        int cs = -1;
        for (int c = 0; c < light.shadowCasterCount; c++) {
            if (light.shadowCasters[c].lightIndex == li && light.shadowCasters[c].kind == 0) {
                cs = c;
                break;
            }
        }
        // The sub-march range: a transverse spot crossing is bounded to the
        // ray-cone interval so every stratum lands where the beam is; anything
        // else (directional, or running along a beam) marches the whole ray under a
        // quadratic warp t = tEnd*u*u that crowds samples into the near field,
        // where the glow subtends the most screen (uniform steps over a long air
        // ray starve the foreground into visible noise).
        float2 span = float2(0.0, tEnd);
        bool bounded = false;
        float3 spotAxis = float3(0.0);
        if (L0.kind == 2) {
            spotAxis = normalize(L0.direction.xyz);
            if (!ollin_ray_cone_span(o, r, tEnd, L0.position.xyz, spotAxis,
                                     clamp(L0.cosOuter, 0.05, 0.9995), span)) continue;
            bounded = span.y < tEnd || span.x > 0.0;
        }
        for (int i = 0; i < steps; i++) {
            // Each stratum draws its own jitter (the gradient noise re-read at a
            // per-step pixel shift): one shared offset per ray moves every stratum
            // together, and that coherent error reprints the jitter pattern as a
            // woven lattice across the beam; independent strata break it into fine
            // grain. Still a pure function of (pixel, step), so exports reproduce.
            float ji = ollin_ign(pixel + float(i) * 5.588238);
            float u = (float(i) + ji) / float(steps);
            float t, w;
            if (bounded) {
                t = mix(span.x, span.y, u);
                w = (span.y - span.x) / float(steps);
            } else {
                t = tEnd * u * u;
                w = 2.0 * tEnd * u / float(steps);
            }
            float3 p = o + r * t;
            float T = exp(-ollin_fog_optical_depth(o, r, t, extinction, falloff, lift));
            if (T <= 1e-4) continue;   // fogged out; nothing left to add here
            // How much denser the air is here than at height 0, held under a float's top
            // (far under the base it is past one, and infinity times a dark leg is no number).
            float thicker = falloff > 1e-5 ? exp(min(-falloff * p.y - lift, 80.0)) : 1.0;
            float sigma = scatterBase * thicker;
            OllinLight L = L0;
            float3 toLight;
            float atten = 1.0;
            if (L.kind == 0) {
                toLight = normalize(L.direction.xyz);
                // The light leg for a directional source: under height fog the slant
                // path from the sky has a finite closed-form optical depth, so rays
                // dim the deeper they reach into the mist (the crepuscular look).
                // Uniform fog has no finite sky path; the leg is skipped there.
                if (falloff > 1e-5 && toLight.y > 0.02) {
                    atten = exp(-sigma / (falloff * toLight.y));
                }
            } else {
                float3 toL = L.position.xyz - p;
                float distPL = length(toL);
                toLight = toL / max(distPL, 1e-5);
                float cone = smoothstep(L.cosOuter, L.cosInner, dot(spotAxis, -toLight));
                if (cone <= 0.0) continue;
                // The light leg: the beam itself extincts through the medium on the
                // way to this sample, so a cone dims along its length and the
                // in-scatter integral stays bounded (without this leg a ray running
                // inside a cone accumulates without limit, washing the frame out).
                atten = cone * exp(-ollin_fog_optical_depth(p, toLight, distPL,
                                                            scatterBase, falloff, lift));
                if (atten <= 1e-4) continue;
                ollin_apply_light_shaping(L, light, toLight, p, iesProfiles, cookies);
            }
            float vis = (cs >= 0)
                      ? ollin_fog_shadow_tap(p, light.shadowCasters[cs].lightViewProjection,
                                             (uint)cs, shadowMap, shadowSamp)
                      : 1.0;
            if (vis <= 0.0) continue;
            float phase = ollin_hg_phase(dot(toLight, r), g);
            sum += L.color.rgb * (atten * vis * phase * T * sigma * w);
        }
    }
    return sum * gain;
}

// Fog + shafts over a shaded surface fragment: the exact transmittance along the
// eye-to-surface path dims the shaded color toward the fog's ambient in-scatter, and
// the marched term adds what the lights scatter into that same path. Callers gate on
// `light.fogColor.w` (0 leaves the branch untaken, byte-identical).
static inline float3 ollin_apply_fog(float3 rgb, float3 worldPos, float2 pixel,
                                     constant OllinLighting &light,
                                     depth2d_array<float> shadowMap, sampler shadowSamp,
                                     texture2d_array<float> iesProfiles,
                                     texture2d_array<float> cookies) {
    float3 o = light.cameraPosition.xyz;
    float3 v = worldPos - o;
    float t = length(v);
    if (t <= 1e-5) return rgb;
    float3 r = v / t;
    float T = exp(-ollin_fog_optical_depth(o, r, t, light.fogParams.x, light.fogParams.y,
                                            light.fogParams2.w));
    float3 inscatter = ollin_fog_inscatter(o, r, t, pixel, light, shadowMap, shadowSamp,
                                           iesProfiles, cookies);
    return rgb * T + light.fogColor.rgb * (1.0 - T) + inscatter;
}

// MARK: - Aerial perspective (fogColor.w = 2)
//
// The fog integral split by wavelength: the classic outdoor-scattering model, kept as
// a twin beside `ollin_apply_fog` rather than a branch inside it (a grown fragment
// re-contracts under fast math, and classic fog must stay byte-identical). The scalar
// optical depth from the shared helper is the green channel's; red extincts less and
// blue more (the 1/wavelength^4 law), so a far silhouette warms while the air in
// front of it adds the sun's light scattered toward the eye: blue side-on (the
// molecular phase), whiter and brighter leaning into the sun (the aerosol lobe).

// The molecular extinction's RGB ratios, normalized to green. Mirrored by hand from
// `Drawer.aerialRayleighRatios`; keep the two in step.
constant float3 OLLIN_AERIAL_RAYLEIGH = float3(0.428, 1.0, 2.442);

// Per-channel transmittance and saturated in-scatter radiance for a view ray `rd`
// whose (green) optical depth is `tau`. The in-scatter's closed form: along a
// uniformly lit path, added light accumulates as (beta_sc * phase / beta_ex) *
// E * (1 - e^(-beta_ex * s)) per channel; at small depths blue accumulates fastest
// (the haze on a mid-distance ridge), while the saturated limit tends toward the
// phase-mixed sun color. Phases are normalized so isotropic = 1, with the 1/4pi
// folded into the packed sun radiance.
static inline void ollin_aerial_split(float tau, float3 rd,
                                      constant OllinLighting &light,
                                      thread float3 &T3, thread float3 &Lin) {
    float haze = light.aerialLight.w;
    float3 betaR = OLLIN_AERIAL_RAYLEIGH * (1.0 - haze);
    float3 k = betaR + haze;                          // per-channel extinction, green = 1
    T3 = exp(-k * tau);
    float c = dot(rd, light.aerialSun.xyz);
    float phaseR = 0.75 * (1.0 + c * c);              // molecular phase, isotropic = 1
    float phaseM = ollin_hg_phase(c, light.aerialSun.w);
    Lin = (betaR * phaseR + haze * phaseM) / k * light.aerialLight.rgb;
}

// Aerial perspective over a shaded surface fragment: `ollin_apply_fog`'s twin, one
// shared optical depth exponentiated per channel, the saturated in-scatter standing
// where the fog color stood, and the same volumetric march applied on top.
static inline float3 ollin_apply_aerial(float3 rgb, float3 worldPos, float2 pixel,
                                        constant OllinLighting &light,
                                        depth2d_array<float> shadowMap, sampler shadowSamp,
                                        texture2d_array<float> iesProfiles,
                                        texture2d_array<float> cookies) {
    float3 o = light.cameraPosition.xyz;
    float3 v = worldPos - o;
    float t = length(v);
    if (t <= 1e-5) return rgb;
    float3 r = v / t;
    float tau = ollin_fog_optical_depth(o, r, t, light.fogParams.x, light.fogParams.y,
                                            light.fogParams2.w);
    float3 T3, Lin;
    ollin_aerial_split(tau, r, light, T3, Lin);
    float3 inscatter = ollin_fog_inscatter(o, r, t, pixel, light, shadowMap, shadowSamp,
                                           iesProfiles, cookies);
    return rgb * T3 + Lin * (1.0 - T3) + inscatter;
}

#if OLLIN_RT_SHADOWS
// What every query in this file assumes about the traced scene: triangles only, and all
// of them opaque (the structure is built that way). Saying so lets traversal commit a hit
// on its own, so the candidate loop each caller writes never has to run, and it costs the
// same whether the scene is one structure or one per copy.
// One ray query serves a whole fragment. Every tracing helper below takes the
// caller's, resets it for its own ray, and reads what it needs out of it before
// anything traces again, so the fragment that calls them makes one and hands it
// down. A helper that made its own would add a query to every function it is
// compiled into, once for each place it is called from, and a lit fragment
// gathers every helper there is: it came to forty-one queries in one function,
// which a GPU that traces in software stops on (the frame locks the GPU), while
// the passes holding one to ten traced the same scene.
typedef intersection_query<triangle_data, instancing> OllinRayQuery;

// Whether this fragment traces reflections and refractions: the lighting asks for
// them, and the pipeline was built to trace them (`kOllinTraces`, and
// `kOllinReflects` for a pass that traces its shadows alone). Every read of
// `rtReflections` in a lit fragment goes through here, so a pipeline built for a
// pass that traces nothing holds none of the traced paths, and one built for a
// pass with no traced reflections holds none of theirs.
static inline bool ollin_rt_reflects(constant OllinLighting &light) {
    return kOllinTraces && kOllinReflects && light.rtReflections != 0;
}

static inline intersection_params ollin_rt_params(bool anyHit = false) {
    intersection_params p;
    p.assume_geometry_type(geometry_type::triangle);
    p.force_opacity(forced_opacity::opaque);
    if (anyHit) p.accept_any_intersection(true);
    return p;
}

// One shadow ray from `origin` toward `target`: 1 if that light point is visible, 0 if an
// occluder lies between. The structure is built opaque, so an opaque triangle hit commits
// automatically and `accept_any_intersection` stops at the first one (a shadow ray needs
// no closest hit); the candidate-commit loop covers the general case.
//
// The query is the caller's (see `OllinRayQuery`).
static inline float traceShadowRay(float3 origin, float3 target, float eps,
                                   instance_acceleration_structure accel,
                                   intersection_params params,
                                   thread OllinRayQuery &q) {
    float3 sv = target - origin;
    float sd = length(sv);
    ray r;
    r.origin = origin;
    r.direction = sv / max(sd, 1e-5);
    r.min_distance = eps;
    r.max_distance = sd - eps;                     // stop just short of the light
    q.reset(r, accel, params);
    while (q.next()) {
        if (q.get_candidate_intersection_type() == intersection_type::triangle)
            q.commit_triangle_intersection();
    }
    return (q.get_committed_intersection_type() == intersection_type::none) ? 1.0 : 0.0;
}

// The same ray with a query of its own, for a caller that traces one.
static inline float traceShadowRay(float3 origin, float3 target, float eps,
                                   instance_acceleration_structure accel,
                                   intersection_params params) {
    OllinRayQuery q;
    return traceShadowRay(origin, target, eps, accel, params, q);
}

// Shadow factor for a point caster via inline ray tracing (1 fully lit, 0 fully shadowed)
// — the exact, shadow-map-free path used when the device can trace from the render stages.
// A point light is an infinitesimal source, so the physically correct shadow is a
// visibility ray to the light; a small `lightRadius` then softens it into a contact-
// hardening penumbra (a finite area light) and anti-aliases the edge, sampled over a
// deterministic Vogel disk so the result is reproducible (snapshot-stable, no per-pixel
// noise). There's no depth compare, so none of the shadow-map bias/acne/peter-pan/teeth
// tradeoffs apply; a small normal-offset only keeps the ray from re-hitting its own
// triangle. A *fixed* low sample count (no early-out branch) is deliberate: on a software-
// ray-tracing GPU (no dedicated RT units — M1/M2) each ray is a software BVH traversal, so
// the warp divergence an adaptive probe introduces costs more than the rays it skips; a
// uniform count keeps every lane in lockstep. Four samples over a small disk read smooth
// and hold 60fps even there, and a hardware-RT GPU has ample headroom for the same (a
// per-hardware ray budget is a clean future refinement). Same swap-point as `shadowFactorCube`.
//
// Under an export's temporal-AA passes the disk is one set shared out among them: pass
// `pass` of `passes` traces samples pass, pass + passes, … of the `samples · passes`-point
// disk, so the averaged passes have traced every point of it once and each pass alone
// still spans the whole disk. One pass (`passes` ≤ 1) is the whole disk, as before.
static inline float shadowFactorRayTraced(float3 worldPos, float3 n, float3 lightPos,
                                          float lightRadius, float eps, int samples,
                                          int pass, int passes,
                                          instance_acceleration_structure accel,
                                          thread OllinRayQuery &q) {
    float3 origin = worldPos + n * eps;            // lift off the surface (self-hit guard)
    float3 dir = normalize(lightPos - origin);
    float3 up = abs(dir.y) > 0.99 ? float3(0, 0, 1) : float3(0, 1, 0);
    float3 tangent = normalize(cross(up, dir));
    float3 bitangent = cross(dir, tangent);
    intersection_params params = ollin_rt_params(true);
    int n_samples = max(samples, 1);               // rays/pixel (the resolved quality tier)
    int stride = max(passes, 1);
    int first = stride > 1 ? pass : 0;
    float total = float(n_samples * stride);
    float lit = 0.0;
    for (int i = 0; i < n_samples; i++) {
        int k = first + i * stride;                // this ray's place in the whole disk
        float fi = (float(k) + 0.5) / total;
        float rr = sqrt(fi) * lightRadius;
        float th = float(k) * 2.39996323;          // golden angle
        float3 t = lightPos + tangent * (cos(th) * rr) + bitangent * (sin(th) * rr);
        lit += traceShadowRay(origin, t, eps, accel, params, q);
    }
    return lit / float(n_samples);
}

// Shadow factor for an area (rect / disk) caster via inline ray tracing: visibility
// rays sample the panel's *actual surface*, so the penumbra takes the panel's true
// size and shape (a wide softbox blurs wide, a strip blurs mostly along its length).
// `scale` widens or narrows the sampled panel about its center: the shadowSoftness
// dial, whose 0.5 default lands scale 1, the physical extent exactly; 0 collapses
// every ray to the center (a hard shadow). Deterministic sample points (antithetic
// pairs of the R2 low-discrepancy lattice for a rect, each point with its mirror
// through the center, so any budget stays balanced; the golden-angle Vogel disk,
// laid in the panel's own plane, for a disk) keep the result reproducible like the
// point path. Under an export's temporal-AA passes each pass traces its share of one
// set `samples · passes` long, as the point path does; the rect's set keeps its order
// (the center first for an odd length, then each pair's +p and −p), so the passes
// together trace every pair whole.
//
// The factor is the share of the panel's light that arrives, not the share of its points
// that can be seen: each ray counts by what its point sends this surface unshadowed (the
// cosine at the receiver times the cosine at the panel over the distance squared, the
// form factor's integrand), and the visible weight is divided by the whole weight, the
// ratio estimator of analytic light and a stochastic shadow. A point the panel faces away
// from, or one below this surface's horizon, then darkens nothing, and the near part of a
// panel counts for more than its far part. Where no point reaches the surface at all the
// light gives nothing anyway, and the plain count stands in. Under the shared passes each
// pass weighs its own rays against the whole set's weight (every point's weight is
// geometry alone, so it costs no ray), times the pass count, so the passes' mean is the
// whole set's ratio: a pass of one ray weighed against itself is that ray's 0 or 1, and
// the passes would average back to the plain count.
static inline float shadowFactorRayTracedArea(float3 worldPos, float3 n, OllinLight L,
                                              float scale, float eps, int samples,
                                              int pass, int passes,
                                              instance_acceleration_structure accel,
                                              thread OllinRayQuery &q) {
    float3 origin = worldPos + n * eps;            // lift off the surface (self-hit guard)
    intersection_params params = ollin_rt_params(true);
    int n_samples = max(samples, 1);               // rays/pixel (the resolved quality tier)
    int stride = max(passes, 1);
    int first = stride > 1 ? pass : 0;
    int total = n_samples * stride;
    bool twoSided = L.direction.w > 0.5;
    float lit = 0.0, litWeight = 0.0, weight = 0.0;
    for (int k = 0; k < total; k++) {              // every point of the whole set
        float3 t;
        if (L.kind == 4) {
            // Disk: Vogel samples in the panel's own plane (axisA/axisB span it).
            float radius = L.axisA.w * scale;
            float fi = (float(k) + 0.5) / float(total);
            float rr = sqrt(fi) * radius;
            float th = float(k) * 2.39996323;      // golden angle
            t = L.position.xyz + L.axisA.xyz * (cos(th) * rr) + L.axisB.xyz * (sin(th) * rr);
        } else if (total % 2 == 1 && k == 0) {
            // Rect: the R2 lattice over the panel, emitted as +p / -p pairs about the
            // center (an odd length adds the center itself, first), so the sample set's
            // mean sits on the panel center at any count.
            t = L.position.xyz;
        } else {
            int j = (total % 2 == 1) ? k - 1 : k;
            int pair = j / 2;
            float u = fract(0.25 + float(pair) * 0.7548776662) * 2.0 - 1.0;
            float v = fract(0.25 + float(pair) * 0.5698402910) * 2.0 - 1.0;
            float3 offset = L.axisA.xyz * (L.axisA.w * scale * u)
                          + L.axisB.xyz * (L.axisB.w * scale * v);
            t = L.position.xyz + offset * ((j % 2 == 0) ? 1.0 : -1.0);
        }
        float3 toPoint = t - origin;
        float d2 = max(dot(toPoint, toPoint), 1e-8);
        float3 l = toPoint * rsqrt(d2);
        float facing = dot(L.direction.xyz, -l);
        float w = max(dot(n, l), 0.0) * (twoSided ? abs(facing) : max(facing, 0.0)) / d2;
        weight += w;
        if (k % stride != first) continue;          // another pass's ray
        float seen = traceShadowRay(origin, t, eps, accel, params, q);
        lit += seen;
        litWeight += seen * w;
    }
    return weight > 0.0 ? float(stride) * litWeight / weight : lit / float(n_samples);
}

// The ray-traced shadow factor for one caster, or 1 (lit) when that caster isn't ray
// traced (`kind != 2`). A point caster samples a small perpendicular disk around the
// light position (`depthB` = its world radius); an area caster samples the panel's own
// surface (`depthB` = the softness scale on its extent). `texelWorld` is the self-hit
// normal-offset for both.
static inline float meshRTShadowOne(float3 worldPos, float3 normal,
                                    constant OllinLighting &light,
                                    constant OllinShadowCaster &sc,
                                    instance_acceleration_structure accel,
                                    thread OllinRayQuery &q) {
    if (!kOllinTraces || sc.kind != 2) return 1.0;
    OllinLight caster = light.lights[sc.lightIndex];
    if (caster.kind >= 3) {
        return shadowFactorRayTracedArea(worldPos, normalize(normal), caster,
                                         sc.depthB, sc.texelWorld, sc.samples,
                                         light.shadowPass, light.shadowPassCount, accel, q);
    }
    return shadowFactorRayTraced(worldPos, normalize(normal),
                                 caster.position.xyz,
                                 sc.depthB, sc.texelWorld, sc.samples,
                                 light.shadowPass, light.shadowPassCount, accel, q);
}

// The ray-traced shadow factor of every caster in the frame, one per slot, shared by the
// solid and textured fragments so they stay in step. A point light casts from any slot, so
// each traced caster gets its own rays here and the shading tail reads its own slot; a
// caster that isn't traced leaves a lit 1 behind. Slot 0 mirrors the single-caster fields
// field for field, so a one-caster frame does exactly the work the single-caster path
// does, and reads exactly its value. `OLLIN_MAX_SHADOW_CASTERS` is 4, which is why this
// is a float4.
static inline float4 meshRTShadowAll(float3 worldPos, float3 normal,
                                     constant OllinLighting &light,
                                     instance_acceleration_structure accel,
                                     thread OllinRayQuery &q) {
    float4 factors = float4(1.0);
    // A constant trip count, with the frame's own count as the exit: the compiler then
    // unrolls it and each write lands on a named component, rather than indexing a vector
    // out of scratch memory.
    for (int c = 0; c < OLLIN_MAX_SHADOW_CASTERS; c++) {
        if (c >= light.shadowCasterCount) break;
        factors[c] = meshRTShadowOne(worldPos, normal, light, light.shadowCasters[c], accel, q);
    }
    return factors;
}

// The transmittance thickness on one ray-traced point caster (`kind` 2, its light a
// point light): from just inside the surface (the same normal shrink the map paths
// use), the first triangle toward the light is where the light entered the body, so
// the committed closest hit's distance is the exact crossing. No map resolution, no
// linearization; a miss is an open sheet, zero thickness (the cube path's rule).
static inline float meshRTThicknessOne(float3 worldPos, float3 normal, OllinLight caster,
                                       float texelWorld,
                                       instance_acceleration_structure accel,
                                       thread OllinRayQuery &q) {
    float3 n = normalize(normal);
    float3 origin = worldPos - n * (texelWorld * 2.0);
    float3 sv = caster.position.xyz - origin;
    float sd = length(sv);
    ray r;
    r.origin = origin;
    r.direction = sv / max(sd, 1e-5);
    r.min_distance = 0.0;
    r.max_distance = sd;
    intersection_params params = ollin_rt_params();
    q.reset(r, accel, params);
    while (q.next()) {
        if (q.get_candidate_intersection_type() == intersection_type::triangle)
            q.commit_triangle_intersection();
    }
    if (q.get_committed_intersection_type() == intersection_type::none) return 0.0;
    return q.get_committed_distance();
}

// Every caster's thickness at once, one per slot, the shape `meshRTShadowAll` uses.
// Only a traced caster whose light is a point light walks (an area panel has no
// single entry point to measure toward, and reads zero thickness the way it did as
// the single caster). Computed by the solid/textured fragments only when the
// material scatters (a closest-hit walk costs more than a shadow ray, so it never
// runs on a surface that won't read it) and handed to `meshLitColor` beside
// `rtShadow`.
static inline float4 meshRTThicknessAll(float3 worldPos, float3 normal,
                                        constant OllinLighting &light,
                                        instance_acceleration_structure accel,
                                        thread OllinRayQuery &q) {
    float4 t = float4(0.0);
    if (!kOllinTraces) return t;
    for (int c = 0; c < OLLIN_MAX_SHADOW_CASTERS; c++) {
        if (c >= light.shadowCasterCount) break;
        constant OllinShadowCaster &sc = light.shadowCasters[c];
        if (sc.kind != 2 || sc.lightIndex < 0) continue;
        OllinLight caster = light.lights[sc.lightIndex];
        if (caster.kind != 1) continue;
        t[c] = meshRTThicknessOne(worldPos, normal, caster, sc.texelWorld, accel, q);
    }
    return t;
}

// A ray-traced scene reflection for a physically-based surface: the hybrid-rendering
// reflection (rasterize the primary surfaces, trace one reflection ray per reflective
// pixel, shade the hit). It returns the radiance arriving along the mirror direction `R`,
// used in place of the IBL prefilter sample in `ollin_pbr_ibl_ambient`, so it composites
// through the same Fresnel/BRDF weighting (a reflection only shows where the metal is
// reflective). Unlike screen-space reflections it reflects the *actual* scene (off-screen
// geometry included, no contact-seam streaks) because it traces world-space geometry.
//
// The trace is one closest-hit query against the per-frame mesh acceleration structure (so
// every solid mesh in the frame is reflectable). On a **miss** the ray left
// the scene, so it returns the environment reflection (`envReflection`, the prefilter sample
// the caller already computed), the standard hybrid-rendering miss fallback.
// On a **hit** it fetches the hit triangle's three vertices from the flat (non-indexed) mesh
// buffer (the lookup table gives the geometry's base vertex, `primId·3 + {0,1,2}` the
// corners), interpolates the world-space normal + color by the barycentric coordinate, and
// shades the hit **one bounce** (no recursion), **metalness-aware**: the hit's metalness +
// roughness are baked per vertex (the spare `OllinMeshVertex` w slots), so a metal hit shows
// its color-tinted environment reflection (reading as the metal it is, and a near-mirror floor
// shows a reflection rather than its raw albedo) while a dielectric shows a diffuse body (the
// environment's irradiance + the scene's direct lights as Lambert). One bounce, so a reflected
// metal mirrors the *environment*, not recursively the rest of the scene. **Glossy:** one ray is
// a sharp mirror, so for a rough *primary* surface it blends toward the prefiltered environment by
// roughness (a single ray can't blur). The hit radiance is left in the same un-exposed units as
// the prefilter sample, so the caller's outer IBL-intensity scale applies to hit and miss alike.
// One traced surface sample: the interpolated attributes of a committed triangle hit,
// shared by the first and second reflection bounces so they fetch and shade identically.
struct OllinRTSurface {
    float3 P;         // world hit point
    float3 N;         // interpolated normal, flipped toward the incoming ray
    float3 albedo;    // linearized vertex color (the baked fill)
    float  metal;     // baked per-vertex metalness (normal.w)
    float  rough;     // baked per-vertex roughness (position.w), clamped
    OllinRTFinish fin;// the batch's stylized finish, all zero where the frame has none
    float  ao;        // what an occlusion map leaves of the ambient here; 1 with none
    float3 glow;      // the light the surface adds of its own (display-linear); 0 with none
};

// Where a hit's triangle sits, and what the copy that carries it does to the color.
// The traced scene is an instance structure: one instance holds every mesh drawn on
// its own (their vertices already in world space), and one instance holds each copy
// of an instanced draw (its vertices in the base mesh's own space, the copy's matrix
// on the instance). `table` resolves which is which. Its layout, filled beside the
// structure on the CPU: [0] is the instance-record count N and [1] is where the finish
// records start (0 = none), then N records of five uints each (the copy's base vertex,
// its tint as three float bit patterns, and the material slot its whole run shares),
// then one base-vertex index per geometry of the plain-mesh instance, then the finish
// records. A record whose base vertex reads OLLIN_RT_PLAIN_MESH takes the geometry
// table instead, which is what the plain-mesh instance always does.
//
// The material slot indexes both per-slot tables: the path-traced export's full
// `OllinMaterial` list, and the live trace's compact `OllinRTFinish` list, which shares
// this buffer. Their tables are per geometry, and every copy of one base mesh shares a
// single geometry, so `geometryId` cannot tell two instanced draws apart; the slot
// indexes past the plain-geometry entries, so a copy resolves the finish of the draw
// that placed it. The finish table is written only for a frame that holds a stylized
// finish, so an ordinary frame reads a zero base and shades from the vertex attributes
// alone.
#define OLLIN_RT_PLAIN_MESH 0xFFFFFFFFu

struct OllinRTHit {
    uint   base;      // first vertex of the hit triangle in the mesh buffer
    float3 tint;      // the copy's own color, white for a plain mesh
    bool   copied;    // true when the hit is a copy, so its vertices are unplaced
    uint   mat;       // material slot: the geometry's own for a plain mesh, the run's for a copy
    OllinRTFinish fin;// the surface's stylized finish, all zero where the frame has none
};

// The finish every hit carries in a frame that declares none: the standard shading model
// with no rim and no subsurface, which is what the shade below treats as "nothing to add".
static inline OllinRTFinish ollin_rt_plain_finish() {
    OllinRTFinish f;
    f.model = float4(0.0);
    f.warm  = float4(0.0);
    f.cool  = float4(0.0);
    f.rim   = float4(0.0);
    f.sss   = float4(0.0);
    f.sheen = float4(0.0);
    f.coat  = float4(0.0);
    f.maps  = float4(0.0);
    f.factors = float4(0.0);
    f.glow  = float4(0.0);
    return f;
}

static inline OllinRTHit ollin_rt_hit_lookup(const device uint *table,
                                             uint instanceId, uint geometryId) {
    OllinRTHit h;
    h.tint = float3(1.0);
    h.copied = false;
    uint n = table[0];
    uint finishBase = table[1];
    uint vertexBase = OLLIN_RT_PLAIN_MESH;
    uint mat = 0u;
    if (instanceId < n) {
        uint r = 2u + instanceId * 5u;
        vertexBase = table[r];
        h.tint = float3(as_type<float>(table[r + 1u]),
                        as_type<float>(table[r + 2u]),
                        as_type<float>(table[r + 3u]));
        mat = table[r + 4u];
    }
    if (vertexBase == OLLIN_RT_PLAIN_MESH) {
        h.base = table[2u + n * 5u + geometryId];
        h.mat = geometryId;
    } else {
        h.base = vertexBase;
        h.copied = true;
        h.mat = mat;
    }
    // The finish block starts on a four-word boundary, so a record reads as its five
    // `float4` rows rather than twenty scalars. A zero base means the frame wrote none.
    h.fin = (finishBase != 0u)
        ? ((const device OllinRTFinish *)(table + finishBase))[h.mat]
        : ollin_rt_plain_finish();
    return h;
}

// A surface map read at a traced hit, through the material's address mode (0 clamp,
// 1 repeat, 2 mirrored repeat), at the level the ray's footprint asks for.
static inline float4 ollin_rt_sample_map(texture2d<float> tex, float2 uv, float lod, float wrap) {
    constexpr sampler clampSamp(filter::linear, mip_filter::linear, address::clamp_to_edge);
    constexpr sampler tileSamp(filter::linear, mip_filter::linear, address::repeat);
    constexpr sampler mirrorSamp(filter::linear, mip_filter::linear, address::mirrored_repeat);
    if (wrap >= 1.5) { return tex.sample(mirrorSamp, uv, level(lod)); }
    if (wrap >= 0.5) { return tex.sample(tileSamp, uv, level(lod)); }
    return tex.sample(clampSamp, uv, level(lod));
}

// The level a map of this size is read at: the footprint's share of the triangle's
// texel density (`lodBias`, the same for every map on the triangle) plus the map's
// own resolution, never finer than its full size.
static inline float ollin_rt_map_lod(float lodBias, texture2d<float> tex) {
    return max(lodBias + 0.5 * log2(float(tex.get_width()) * float(tex.get_height())), 0.0);
}

// `cone` is the footprint of the ray that found this surface: x its width where the ray
// started and y how much it widens per unit of travel (a pixel's own angle, and the lobe
// the ray was drawn from). A reflection or a refraction passes one, and the hit then
// reads every map the surface binds (the picture, the normal map, the metallic-roughness
// map, occlusion, and the glow) at the level whose texels match that footprint, so a
// fine picture seen small in a mirror is averaged the way the same picture seen small
// head on is, and a normal map's relief shows in the mirror. The default is no cone: the
// picture alone at full size, which is what the walks that only need a surface's place
// and color ask for (a shadow's tint, a probe's bounce, the path-traced export, which
// resolves every map itself after this fetch).
static inline OllinRTSurface ollin_rt_fetch_surface(thread OllinRayQuery &q,
                                                    const device OllinMeshVertex *verts,
                                                    const device uint *geoOffsets,
                                                    float3 origin, float3 dir,
                                                    thread bool &backface,
                                                    float2 cone = float2(-1.0)) {
    // Fetch the hit triangle from the flat mesh buffer and interpolate its attributes.
    OllinRTHit hit = ollin_rt_hit_lookup(geoOffsets, q.get_committed_instance_id(),
                                         q.get_committed_geometry_id());
    uint base = hit.base + q.get_committed_primitive_id() * 3u;
    OllinMeshVertex a = verts[base + 0u];
    OllinMeshVertex b = verts[base + 1u];
    OllinMeshVertex c = verts[base + 2u];
    float2 bc = q.get_committed_triangle_barycentric_coord();
    float3 w = float3(1.0 - bc.x - bc.y, bc.x, bc.y);
    OllinRTSurface s;
    float3 gn = w.x * a.normal.xyz + w.y * b.normal.xyz + w.z * c.normal.xyz;
    s.N = normalize(gn);
    // A copy's vertices are in the base mesh's own space, so its normal needs the
    // copy's placement. The correct map for a normal is the inverse transpose of the
    // placement, which is the transpose of the world-to-object matrix the query
    // already holds, so an unevenly scaled copy still shades square to its surface.
    if (hit.copied) {
        float4x3 w2o = q.get_committed_world_to_object_transform();
        s.N = normalize(float3(dot(w2o[0], s.N), dot(w2o[1], s.N), dot(w2o[2], s.N)));
    }
    // An open mesh's back face (or a ray that started inside geometry) hits with
    // its normal pointing away from the ray; flip it toward the ray so Fresnel and
    // irradiance shade the visible side instead of blowing out white at NoV 0.
    // The refraction walk reads the raw facing (`backface`): a back face is a surface
    // the ray is *leaving*, which is what tells an interior ray it found its exit.
    backface = dot(s.N, dir) > 0.0;
    if (backface) s.N = -s.N;
    // Vertex color is straight sRGB (the baked `fill`), like the rasterized fragment.
    s.albedo = srgbToLinear(w.x * a.color.rgb + w.y * b.color.rgb + w.z * c.color.rgb) * hit.tint;
    // Metalness + roughness are baked per vertex into the spare w slots (constant across
    // the triangle), so a hit shades as the surface it is.
    s.metal = clamp(a.normal.w, 0.0, 1.0);
    s.rough = clamp(a.position.w, 0.045, 1.0);
    s.ao = 1.0;
    s.glow = float3(0.0);
    bool mapped = cone.x >= 0.0;
    bool wantsMaps = mapped && (hit.fin.maps.x > 0.0 || hit.fin.maps.y > 0.0
                                || hit.fin.maps.z > 0.0 || hit.fin.coat.z > 0.5);
    if (hit.fin.cool.w > 0.5 || wantsMaps) {
        float2 uv = w.x * a.uv + w.y * b.uv + w.z * c.uv;
        // The footprint over the triangle's texel density. With no cone the bias stays
        // far below any map's size, so every read lands on its full-size level.
        float lodBias = -1000.0;
        if (mapped) {
            float twoWorld = length(cross(b.position.xyz - a.position.xyz,
                                          c.position.xyz - a.position.xyz));
            float2 e1 = b.uv - a.uv, e2 = c.uv - a.uv;
            float uvTwoArea = abs(e1.x * e2.y - e1.y * e2.x);
            if (twoWorld > 1e-9 && uvTwoArea > 0.0) {
                float footprint = cone.x + cone.y * q.get_committed_distance();
                lodBias = 0.5 * log2(uvTwoArea / twoWorld)
                        + log2(max(footprint, 1e-6) / max(abs(dot(s.N, dir)), 1e-3));
            }
        }
        // A picture on the surface, read at the hit the way the raster draw reads it.
        if (hit.fin.cool.w > 0.5) {
            s.albedo *= ollin_rt_sample_map(hit.fin.base, uv,
                                            ollin_rt_map_lod(lodBias, hit.fin.base),
                                            hit.fin.cool.w - 1.0).rgb;
        }
        if (wantsMaps) {
            float wrap = hit.fin.maps.w;
            if (hit.fin.maps.x > 0.0) {
                // The bend runs on the raw interpolated frame (the bitangent rebuilt as
                // sign times cross(N, T)) and flips to the viewed side after, the lit
                // fragment's own order.
                float4 tangent = float4(a.tangent) * w.x + float4(b.tangent) * w.y
                               + float4(c.tangent) * w.z;
                float3 t = tangent.xyz;
                float3 bt = cross(gn, t) * tangent.w;
                float3 nm = ollin_rt_sample_map(hit.fin.normalMap, uv,
                    ollin_rt_map_lod(lodBias, hit.fin.normalMap), wrap).xyz * 2.0 - 1.0;
                nm.xy *= hit.fin.maps.x;
                float3 bent = t * nm.x + bt * nm.y + gn * nm.z;
                float bentLen = length(bent);
                if (bentLen > 1e-6) {
                    bent /= bentLen;
                    // A bend that turns the surface away from the ray would shade its
                    // far side; such a hit keeps the triangle's own normal.
                    float3 turned = backface ? -bent : bent;
                    if (dot(turned, dir) < 0.0) s.N = turned;
                }
            }
            if (hit.fin.maps.y > 0.0) {
                float4 mr = ollin_rt_sample_map(hit.fin.metallicRoughness, uv,
                    ollin_rt_map_lod(lodBias, hit.fin.metallicRoughness), wrap);
                s.rough = clamp(hit.fin.factors.y * mr.g, 0.045, 1.0);
                s.metal = clamp(hit.fin.factors.x * mr.b, 0.0, 1.0);
            }
            if (hit.fin.maps.z > 0.0) {
                float occ = ollin_rt_sample_map(hit.fin.occlusion, uv,
                    ollin_rt_map_lod(lodBias, hit.fin.occlusion), wrap).r;
                s.ao = 1.0 + hit.fin.maps.z * (occ - 1.0);
            }
        }
        if (mapped && hit.fin.coat.z > 0.5) {
            s.glow = hit.fin.glow.rgb
                   * ollin_rt_sample_map(hit.fin.emissive, uv,
                                         ollin_rt_map_lod(lodBias, hit.fin.emissive),
                                         hit.fin.coat.z - 1.0).rgb;
        }
    }
    // The light the surface adds of its own: its emissive factor (times the map, read
    // above) and its own color times `emissiveIntensity`. Only a walk that shades what
    // it finds asks (the cone), and a frame with no glowing surface holds zeros here.
    if (mapped) {
        if (hit.fin.coat.z <= 0.5) s.glow = hit.fin.glow.rgb;
        s.glow += hit.fin.factors.z * s.albedo;
    }
    // The rest of the finish, which no vertex slot can carry: the stylized shading model
    // and the two layers that apply to any model. Zero unless the frame declared one.
    s.fin = hit.fin;
    s.P = origin + dir * q.get_committed_distance();
    return s;
}

static inline OllinRTSurface ollin_rt_fetch_surface(thread OllinRayQuery &q,
                                                    const device OllinMeshVertex *verts,
                                                    const device uint *geoOffsets,
                                                    float3 origin, float3 dir,
                                                    float2 cone = float2(-1.0)) {
    bool backface = false;
    return ollin_rt_fetch_surface(q, verts, geoOffsets, origin, dir, backface, cone);
}

// The footprint of a ray leaving `origin`, for the level its hit reads its maps at: a
// pixel's width there (its angle times the distance from the eye, or its own width
// under an orthographic camera), widening by that angle and by the lobe the ray was
// drawn from. A glossy ray stands for a whole lobe, about four of its alpha across at
// the mirror direction, and the picture it finds is seen through that blur, so it is
// read at that blur's level. `minRough` is the lobe's roughness, 0 for a mirror ray.
static inline float2 ollin_rt_cone(constant OllinLighting &light, float3 origin,
                                   float minRough) {
    float pixel = light.cameraPosition.w;
    float width = (pixel > 0.0) ? pixel * length(origin - light.cameraPosition.xyz) : -pixel;
    return float2(width, max(pixel, 0.0) + 4.0 * minRough * minRough);
}

// The order an exact tie is settled in: the back face first, then the surface drawn
// later (the higher instance, geometry, and primitive). `key` is (front facing,
// instance, geometry, primitive). The back face first, since a ray between two
// coincident faces is still inside matter: it leaves one piece before it enters the
// next. The later surface next, since that is the one the rasterized view shows where
// two surfaces share a depth (its depth test passes on equal), so a mirror shows of
// two solids in one place the one the eye sees directly.
static inline bool ollin_rt_key_before(uint4 key, uint4 than) {
    if (key.x != than.x) return key.x < than.x;
    if (key.y != than.y) return key.y > than.y;
    if (key.z != than.z) return key.z > than.z;
    return key.w > than.w;
}

// Run one closest-hit query: reset, read every candidate, and report whether a triangle
// committed. Every walk shares it (the reflection's first and second bounce and its
// tail, the refraction walk, the probe trace, the caustic photons, the path tracer), so
// their traversal loops cannot drift and an exact tie comes out one way everywhere.
//
// A tie is two faces met at one distance: a ray through the edge where a solid's side
// meets its top (the side from the front, the top from behind), a ray leaving one piece
// of a cut solid and entering the next, two surfaces laid in one place. An opaque
// traversal commits whichever of the two it reaches first, and that follows the
// acceleration structure the driver built for the process, so the same sketch drew a
// different picture in the next one: one pixel on a reflected outline, a few thousand
// pixels through a glass block cut into touching pieces (measured 2026-11-29: six runs,
// six pictures, up to 177 levels apart). Here every candidate is reported, the strictly
// nearer one is kept, and a tie goes by `ollin_rt_key_before`. A ray with no tie
// commits the triangle an opaque traversal does.
//
// The price is a candidate handed back for each triangle met on the way to the closest,
// measured at 1080 squared on a GPU that traces in software: with eighteen solids over
// a mirror floor the queries of a frame went from 2.4 ms to 3.7 ms of 53, and with four
// hundred and ten from about 16 ms to about 30 of 127, so a crowded traced scene pays
// about a tenth. A second query held to a short interval around the first one's
// distance settles the same ties and was measured no cheaper on either scene (4.9 ms
// and about 32), since it descends the structure twice.
static inline bool ollin_rt_query(thread OllinRayQuery &q, ray r,
                                  instance_acceleration_structure accel) {
    intersection_params params;
    params.assume_geometry_type(geometry_type::triangle);
    params.force_opacity(forced_opacity::non_opaque);
    q.reset(r, accel, params);
    bool held = false;
    float nearest = 0.0;
    uint4 nearestKey = uint4(0u);
    while (q.next()) {
        if (q.get_candidate_intersection_type() != intersection_type::triangle) continue;
        float t = q.get_candidate_triangle_distance();
        uint4 key = uint4(q.is_candidate_triangle_front_facing() ? 1u : 0u,
                          q.get_candidate_instance_id(), q.get_candidate_geometry_id(),
                          q.get_candidate_primitive_id());
        if (!held || t < nearest || (t == nearest && ollin_rt_key_before(key, nearestKey))) {
            held = true;
            nearest = t;
            nearestKey = key;
            q.commit_triangle_intersection();
        }
    }
    return q.get_committed_intersection_type() == intersection_type::triangle;
}

// A base's normal-incidence reflectance re-derived for the interface under a clear coat;
// defined with the physically-based helpers below, which this block precedes in the
// concatenated compile unit.
static inline float3 ollin_pbr_coat_f0(float3 f0);

// The exact LTC diffuse integral for one area light; defined with the LTC block below
// (which this ray-tracing block precedes in the concatenated compile unit).
static inline float ollin_ltc_diffuse(OllinLight L, float3 n, float3 viewDir,
                                      float3 worldPos, texture2d<float> ltcAmp);

// The scene's direct lights on a traced surface, in the finish that surface has: as
// Lambert for a standard or physically-based one, in cel bands for a toon one, and as a
// warm-cool ramp off the key light for a Gooch one, plus the rim and the subsurface bleed
// that apply to any of the three. A surface therefore reads in a mirror the way it reads head
// on, rather than as the plain diffuse body underneath its finish. An area light adds its
// exact LTC diffuse integral (the identity transform is exact Lambert over the shape,
// the same term the primary shading computes), so a panel-lit surface reads the same
// in a mirror as head-on; only the disk's horizon factor reads a table (the amp
// texture, bound on every carrier), and the gate matches the primary path: no tables,
// no area light. All terms are already in display-linear units, but the caller scales
// the whole reflection by the IBL intensity (user intensity x per-environment
// auto-exposure), which converts the *un-exposed environment* terms alone; pre-divide
// so a lit surface seen in a mirror matches the same surface seen directly (the
// bundled environments' normalization ranges to ~12x).
static inline float3 ollin_rt_direct(OllinRTSurface s, constant OllinLighting &light,
                                     float3 viewDir, texture2d<float> ltcAmp,
                                     texture2d_array<float> iesProfiles,
                                     texture2d_array<float> cookies) {
    float3 direct = float3(0.0);
    // The surface's finish, where the frame declared one. Every field is zero otherwise,
    // and each branch below is written so a zero record runs the plain Lambert sum,
    // instruction for instruction.
    OllinRTFinish f = s.fin;
    int model = (int)f.model.x;              // 0 standard / physically-based, 1 toon, 2 Gooch
    float bands = max(f.model.y, 1.0);
    float specStrength = f.model.z;
    float specularSharpness = max(f.model.w, 1.0);
    bool wantsSSS = f.sss.w > 0.0;
    float3 sssAccum = float3(0.0);
    float3 keyToLight = float3(0.0);
    bool haveKey = false;
    for (int i = 0; i < light.lightCount; i++) {
        OllinLight L = light.lights[i];
        if (L.kind >= 3) {
            if (light.ltcEnabled != 0) {
                // A panel's exact diffuse integral, banded for a cel surface and left to
                // the tone ramp for a Gooch one, the way the primary path treats it. Its
                // highlight is not traced (the standard model's is not either), and the
                // subsurface wrap needs a second, back-facing integral, so a panel adds
                // no glow through a mirror. Both are the reflection's documented envelope.
                float diffI = ollin_ltc_diffuse(L, s.N, viewDir, s.P, ltcAmp);
                if (model == 1) diffI = ceil(saturate(diffI) * bands) / bands;
                if (model != 2) direct += s.albedo * L.color.rgb * diffI;
            }
            continue;
        }
        float3 toLight = (L.kind == 0) ? L.direction.xyz : normalize(L.position.xyz - s.P);
        float atten = 1.0;
        if (L.kind == 2) atten = smoothstep(L.cosOuter, L.cosInner, dot(-toLight, L.direction.xyz));
        // The same profile/cookie shaping the primary path applies, so a
        // shaped light's pattern survives into its reflections.
        ollin_apply_light_shaping(L, light, toLight, s.P, iesProfiles, cookies);
        // Gooch takes its tone from the first punctual light, the key, exactly as the
        // primary path does (a panel is skipped above before this runs).
        if (!haveKey) { keyToLight = toLight; haveKey = true; }
        if (model == 1) {
            // Toon: hard cel bands on the diffuse, the highlight snapped to a blob.
            float ndl = max(dot(s.N, toLight), 0.0);
            float d = ceil(ndl * bands) / bands;
            float3 h = normalize(toLight + viewDir);
            float specRaw = (ndl > 0.0) ? pow(max(dot(s.N, h), 0.0), specularSharpness) : 0.0;
            float spec = (specRaw > 0.5) ? specStrength : 0.0;
            direct += atten * (s.albedo * L.color.rgb * d + L.specular.rgb * spec);
        } else if (model == 2) {
            // Gooch: the tone is set after the loop; each light still adds a highlight.
            float ndl = max(dot(s.N, toLight), 0.0);
            float3 h = normalize(toLight + viewDir);
            float specRaw = (ndl > 0.0) ? pow(max(dot(s.N, h), 0.0), specularSharpness) : 0.0;
            direct += atten * L.specular.rgb * (specRaw * specStrength);
        } else {
            direct += s.albedo * L.color.rgb * (max(dot(s.N, toLight), 0.0) * atten);
        }
        // Subsurface: light seen coming through thin geometry from behind (the wrap term).
        if (wantsSSS) {
            float back = pow(max(dot(viewDir, -toLight), 0.0), 3.0);
            sssAccum += atten * L.color.rgb * back;
        }
    }
    // Gooch warm-cool tone from the key light, which replaces the ambient and the
    // Lambert diffuse (`ollin_rt_ambient` withholds the environment term for it).
    if (model == 2 && haveKey) {
        float t = dot(s.N, keyToLight) * 0.5 + 0.5;
        direct += mix(f.cool.rgb, f.warm.rgb, t) * s.albedo;
    }
    // The soft translucent bleed, and the Fresnel rim, both as the primary path writes
    // them: display-linear like the direct terms, so they go through the same exposure divide.
    if (wantsSSS) {
        direct += f.sss.w * f.sss.rgb * s.albedo * sssAccum;
    }
    if (f.rim.w > 0.0) {
        float rim = pow(1.0 - clamp(dot(s.N, viewDir), 0.0, 1.0), f.warm.w);
        direct += f.rim.w * rim * f.rim.rgb;
    }
    return direct / max(light.iblIntensity, 1e-3);
}

// The environment's share of a traced surface's body. A Gooch surface takes none: its
// warm-cool ramp stands in for the ambient as well as the diffuse, which is what the
// primary path does when it withholds the IBL ambient and the probe field from that
// model. Every other finish reads the plain product, as it always did.
static inline float3 ollin_rt_ambient(OllinRTSurface s, float3 irr) {
    return ((int)s.fin.model.x == 2) ? float3(0.0) : s.albedo * irr * s.ao;
}

// The light a traced surface adds of its own, in the units its neighbors' terms are in
// here: display-linear like the direct lights, so it takes the same divide by the
// exposure the caller multiplies the whole reflection by.
static inline float3 ollin_rt_glow(OllinRTSurface s, constant OllinLighting &light) {
    return s.glow / max(light.iblIntensity, 1e-3);
}

// The environment reflected off a traced surface, sampled at a lobe width that accounts
// for grazing incidence: a microfacet lobe stretches by ~1/NoV as the view grazes the
// surface, so the effective filter roughness is rough / max(NoV, rough) (their ratio,
// saturating at the full-blur mip as NoV falls below the roughness). Without this the
// reflected image of a grazing-lit surface stays mirror-sharp and over-concentrated;
// the widened lobe spreads that energy the way the surface's own distribution does,
// continuously in NoV, so nothing pops and head-on reflections are untouched.
static inline float3 ollin_rt_env_lobe(texturecube<float> prefilterTex, sampler cubeSamp,
                                       float3x3 rot, float3 dir, float rough, float NoV,
                                       float maxMip) {
    float grazeRough = clamp(rough / max(NoV, rough), 0.0, 1.0);
    return prefilterTex.sample(cubeSamp, rot * dir, level(grazeRough * maxMip)).rgb;
}

// The two layered physically-based lobes on a traced surface, applied in the order the
// primary shade layers them: the sheen over the body (which scales down by
// 1 - max(tint)·E so the pair conserves energy), then the coat over both, dimming what it
// stands in front of by its own view Fresnel. The sheen keeps the *environment* sample
// even here, its lobe being wide enough that the prefiltered environment is the honest
// integral, while the coat reuses the radiance the trace already found along this
// surface's mirror direction, the same single-trace tradeoff the primary shade takes.
// Both are inert at zero, so a surface with neither returns the color it came in with.
static inline float3 ollin_rt_layer_lobes(float3 col, OllinRTSurface s, float NoV,
                                          float3 mirrorDir, float3 tracedRadiance,
                                          texturecube<float> prefilterTex, sampler cubeSamp,
                                          float3x3 rot, texture2d<float> sheenLUT,
                                          constant OllinLighting &light) {
    float3 tint = s.fin.sheen.rgb;
    if (tint.x + tint.y + tint.z > 0.0) {
        constexpr sampler lutSamp(filter::linear, address::clamp_to_edge);
        float sheenRough = clamp(s.fin.sheen.w, 0.045, 1.0);
        float E = sheenLUT.sample(lutSamp, float2(NoV, sheenRough)).r;
        float3 rad = prefilterTex.sample(cubeSamp, rot * mirrorDir,
                                         level(sheenRough * light.iblMaxMip)).rgb;
        col = col * (1.0 - max(tint.x, max(tint.y, tint.z)) * E) + tint * (E * rad);
    }
    float coat = s.fin.coat.x;
    if (coat > 0.0) {
        float Fc = (0.04 + 0.96 * pow(1.0 - NoV, 5.0)) * coat;
        col = col * (1.0 - Fc) + tracedRadiance * Fc;
    }
    return col;
}

// The probe-field sampler, defined with the GI section further down this segment;
// declared here so the hit shade above it can light a traced hit with the same
// bounce field the direct view of that surface reads (one concatenated compile unit,
// declaration-before-use).
static inline float3 ollin_gi_sample(float3 worldPos, float3 n, float3 viewDir,
                                     constant OllinLighting &light,
                                     texture2d<float> giIrradiance,
                                     texture2d<float> giDepth,
                                     texture2d<float> giProbeOffsets);
static inline float3 ollin_gi_sample_cascaded(float3 worldPos, float3 n, float3 viewDir,
                                              constant OllinLighting &light,
                                              texture2d<float> giIrradiance,
                                              texture2d<float> giDepth,
                                              texture2d<float> giProbeOffsets);

// The reflection chain past the shipped pair (`reflectionBounces` above 2). It answers
// the same question the pair's second surface answers with one environment sample: what
// arrives at surface `s` along its own mirror direction, seen from `inDir`. `extra` is how
// many *more* surfaces the walk may shade; the shade of each is the same expression the
// pair uses (a Fresnel-weighted specular carried by the throughput, plus that surface's
// own diffuse and direct light), so a chain of any length reads as one material model.
//
// It walks forward with a throughput rather than nesting the way the pair does, since
// Metal has no recursion. The one thing forward accumulation has to distribute is the
// roughness fade: the pair writes `mix(deeper, lobe, blend)` at the end, and the same
// value here is `blend` of the lobe added now plus `1 - blend` carried into the deeper
// term. That distribution is why the pair keeps its own nested form: it is the same
// number in exact arithmetic but not the same order of operations, and a default frame
// must stay byte-identical.
//
// Every surface dims what stands behind it by its own Fresnel, so the tunnel converges;
// the walk still ends at the environment when the budget runs out, exactly as the pair
// does, which is what keeps a truncated chain reading as a dimmer image rather than a
// hole. Fog stays where the pair leaves it: the receiving fragment fogs the eye-to-surface
// leg and nothing fogs the reflected legs, so a longer chain adds no haze of its own.
static inline float3 ollin_rt_specular_tail(OllinRTSurface s, float3 inDir, int extra,
                                            float eps,
                                            instance_acceleration_structure accel,
                                            thread OllinRayQuery &q,
                                            const device OllinMeshVertex *verts,
                                            const device uint *geoOffsets,
                                            constant OllinLighting &light,
                                            texturecube<float> irradianceTex,
                                            texturecube<float> prefilterTex,
                                            sampler cubeSamp, float3x3 rot,
                                            texture2d<float> ltcAmp,
                                            texture2d_array<float> iesProfiles,
                                            texture2d_array<float> cookies,
                                            texture2d<float> giIrradiance,
                                            texture2d<float> giDepth,
                                            texture2d<float> giOffsets,
                                            // The arriving cone's width, as a roughness
                                            // (see `ollin_rt_reflection_trace`). It widens
                                            // every surface the walk meets from here on.
                                            float minRough = 0.0,
                                            // The ray's footprint at `s` (see
                                            // `ollin_rt_cone`), which grows down the walk.
                                            float2 cone = float2(0.0)) {
    int steps = min(extra, OLLIN_MAX_REFLECTION_BOUNCES);
    float3 acc = float3(0.0);
    float3 tp = float3(1.0);
    for (int b = 0; b <= steps; b++) {
        float3 dir = reflect(inDir, s.N);
        float NoV = max(dot(s.N, -inDir), 0.0);
        // The lobe belongs to the surface *receiving* the reflection, so its width comes
        // from this surface's roughness, not from whatever the ray finds.
        float3 lobe = ollin_rt_env_lobe(prefilterTex, cubeSamp, rot, dir,
                                        s.rough, NoV, light.iblMaxMip);
        if (b == steps) {                 // budget spent: end at the environment
            acc += tp * lobe;
            break;
        }
        ray r;
        r.origin = s.P + s.N * eps;
        r.direction = dir;
        r.min_distance = eps * 0.05;      // the corner rule of the first two traces
        r.max_distance = 1e9;
        if (!ollin_rt_query(q, r, accel)) {
            acc += tp * lobe;             // the ray left the scene
            break;
        }
        OllinRTSurface sn = ollin_rt_fetch_surface(q, verts, geoOffsets, r.origin, dir, cone);
        cone.x += cone.y * length(sn.P - r.origin);
        sn.rough = max(sn.rough, minRough);   // no sharper than the cone that arrived
        // A rough surface cannot hold a sharp image of what it faces, so part of this
        // step reads the environment lobe and only the rest carries on down the chain.
        float blend = smoothstep(0.12, 0.55, s.rough);
        acc += tp * blend * lobe;
        tp *= (1.0 - blend);
        float3 F0n = mix(float3(0.04), sn.albedo, sn.metal);
        float NoVn = max(dot(sn.N, -dir), 0.0);
        float3 Fn = F0n + (max(float3(1.0 - sn.rough), F0n) - F0n) * pow(1.0 - NoVn, 5.0);
        float3 irrn = (light.giOrigin.w > 0.0)
            ? ollin_gi_sample_cascaded(sn.P, sn.N, -dir, light, giIrradiance, giDepth, giOffsets)
              / max(light.iblIntensity, 1e-3)
            : irradianceTex.sample(cubeSamp, rot * sn.N).rgb;
        acc += tp * (ollin_rt_ambient(sn, irrn)
                     + ollin_rt_direct(sn, light, -dir, ltcAmp, iesProfiles, cookies))
               * (1.0 - sn.metal);
        acc += tp * ollin_rt_glow(sn, light);
        tp *= Fn;                         // what this surface hands to the one behind it
        s = sn;
        inDir = dir;
    }
    return acc;
}

// The hit-or-miss half of the reflection: trace one closest-hit ray and shade the hit,
// returning (radiance, 1) on a hit or (0, 0, 0, 0) on a miss — premultiplied by the hit
// flag, so an average over jittered rays carries the fractional hit coverage in alpha
// (the deferred pass's temporal accumulation / export supersample relies on exactly that).
// The inline wrapper below folds the miss back to the environment sample, so the two
// callers stay in step.
//
// The shade is **two-bounce, metalness-aware**: the first hit's own specular reflection
// traces a *second* closest-hit ray rather than sampling the environment blindly. That
// second trace is load-bearing for corners: where two reflectors meet (the mirror floor
// at a polished pillar's base), the first hit's mirror direction points into the scene,
// and an unoccluded environment sample there pipes the HDRI's bright lower hemisphere
// straight through the floor, which the grazing-compressed reflected silhouette
// concentrates into a razor-thin bright streak along the base that no anti-aliasing can
// remove (it is consistently-shaded content, not an edge). Shading the actual second
// surface instead dims the corner by the product of the two surfaces' own reflectances,
// exactly as a real mirror corner does. The second bounce terminates at the environment,
// which is enough for one mirror; `reflectionBounces` walks past it (the tail above) where
// two mirrors face each other. Both env samples use the grazing-aware lobe width above,
// and a rough first hit fades its traced bounce back into that lobe so it still reads as
// matte.
// Shade one committed hit surface `s1` seen along `rayDir` from `rayOrigin`: the
// two-bounce, metalness-aware hit shade shared by the reflection trace and the
// refraction walk (one shade, so a surface reads the same in a mirror and through
// glass). Un-exposed radiance; the caller scales by the IBL intensity.
static inline float3 ollin_rt_hit_radiance(OllinRTSurface s1, float3 rayOrigin, float3 rayDir,
                                           float eps,
                                           instance_acceleration_structure accel,
                                           thread OllinRayQuery &q,
                                           const device OllinMeshVertex *verts,
                                           const device uint *geoOffsets,
                                           constant OllinLighting &light,
                                           texturecube<float> irradianceTex,
                                           texturecube<float> prefilterTex,
                                           sampler cubeSamp, float3x3 rot,
                                           texture2d<float> ltcAmp,
                                           texture2d_array<float> iesProfiles,
                                           texture2d_array<float> cookies,
                                           // The sheen directional-albedo LUT, read only by a
                                           // hit whose surface carries sheen (the same table
                                           // the primary shade reads).
                                           texture2d<float> sheenLUT,
                                           // The GI probe atlases: with the field active
                                           // (`light.giOrigin.w`), a hit's diffuse
                                           // irradiance comes from the probes instead of
                                           // the cube, so a surface seen in a mirror or
                                           // through glass carries the same bounce light
                                           // as its direct view. Never sampled otherwise.
                                           texture2d<float> giIrradiance,
                                           texture2d<float> giDepth,
                                           texture2d<float> giOffsets,
                                           // The arriving cone's width, as a roughness (see
                                           // `ollin_rt_reflection_trace`). The caller has
                                           // already widened the surface this shades; this
                                           // carries the same rule on to the surface *it*
                                           // reflects, which is where the speckle actually
                                           // comes from: a satin floor looking at a mirror
                                           // ball, whose own reflection is a pinpoint light.
                                           float minRough = 0.0,
                                           // The ray's footprint at `s1` (see
                                           // `ollin_rt_cone`): the surfaces this shade
                                           // reflects read their maps at the level it
                                           // has grown to by then.
                                           float2 cone = float2(0.0)) {
    float3 F0 = mix(float3(0.04), s1.albedo, s1.metal);
    if (s1.fin.coat.x > 0.0) F0 = mix(F0, ollin_pbr_coat_f0(F0), s1.fin.coat.x);
    float NoV = max(dot(s1.N, -rayDir), 0.0);
    float3 F = F0 + (max(float3(1.0 - s1.rough), F0) - F0) * pow(1.0 - NoV, 5.0);

    // The first hit's specular: trace its mirror direction. A miss sees the environment;
    // a hit shades the second surface (env-terminated, no third trace).
    float3 secDir = reflect(rayDir, s1.N);
    ray r2;
    r2.origin = s1.P + s1.N * eps;
    r2.direction = secDir;
    r2.min_distance = eps * 0.05;         // same corner rule as the first trace
    r2.max_distance = 1e9;
    float3 envAtHit;
    if (ollin_rt_query(q, r2, accel)) {
        OllinRTSurface s2 = ollin_rt_fetch_surface(q, verts, geoOffsets, r2.origin, secDir, cone);
        float2 cone2 = float2(cone.x + cone.y * length(s2.P - r2.origin), cone.y);
        s2.rough = max(s2.rough, minRough);   // no sharper than the cone that arrived
        float3 F0b = mix(float3(0.04), s2.albedo, s2.metal);
        if (s2.fin.coat.x > 0.0) F0b = mix(F0b, ollin_pbr_coat_f0(F0b), s2.fin.coat.x);
        float NoVb = max(dot(s2.N, -secDir), 0.0);
        float3 Fb = F0b + (max(float3(1.0 - s2.rough), F0b) - F0b) * pow(1.0 - NoVb, 5.0);
        // The pair ends here, at the environment. A longer chain (`reflectionBounces`)
        // walks on from this surface instead, so a mirror facing a mirror keeps opening
        // doors rather than showing the sky at the third one. The branch is what holds the
        // default byte-identical: at 2 the walk is never entered.
        float3 env2;
        if (light.rtReflectionBounces > 2) {
            env2 = ollin_rt_specular_tail(s2, secDir, light.rtReflectionBounces - 2, eps,
                                          accel, q, verts, geoOffsets, light, irradianceTex,
                                          prefilterTex, cubeSamp, rot, ltcAmp, iesProfiles,
                                          cookies, giIrradiance, giDepth, giOffsets, minRough,
                                          cone2);
        } else {
            env2 = ollin_rt_env_lobe(prefilterTex, cubeSamp, rot, reflect(secDir, s2.N),
                                     s2.rough, NoVb, light.iblMaxMip);
        }
        // The hit's ambient: the probe field where it's active (pre-divided by the IBL
        // exposure, since this whole radiance is scaled by it on composite and the
        // probes store display-linear, the `ollin_pbr_ibl_ambient` rule), else the cube.
        float3 irr2 = (light.giOrigin.w > 0.0)
            ? ollin_gi_sample_cascaded(s2.P, s2.N, -secDir, light, giIrradiance, giDepth, giOffsets)
              / max(light.iblIntensity, 1e-3)
            : irradianceTex.sample(cubeSamp, rot * s2.N).rgb;
        float3 diffuse2 = ollin_rt_ambient(s2, irr2)
                        + ollin_rt_direct(s2, light, -secDir, ltcAmp, iesProfiles, cookies);
        envAtHit = env2 * Fb + diffuse2 * (1.0 - s2.metal) + ollin_rt_glow(s2, light);
        // The second surface adds its own layered lobes over that body, its coat taking
        // the radiance the walk already found along its mirror direction.
        envAtHit = ollin_rt_layer_lobes(envAtHit, s2, NoVb, reflect(secDir, s2.N), env2,
                                        prefilterTex, cubeSamp, rot, sheenLUT, light);
        // A rough first hit cannot show a sharp mirror. One traced ray carries no lobe
        // width, so blend it back toward the prefiltered environment by this surface's
        // own roughness, the same rule the inline wrapper applies to the primary
        // surface. Without it a matte floor seen in a mirror, or through glass, shows a
        // crisp reflection the direct view of that same floor never does. The miss
        // branch below already *is* that lobe, so it needs no blend.
        float lobeBlend = smoothstep(0.12, 0.55, s1.rough);
        if (lobeBlend > 0.0) {
            float3 lobe = ollin_rt_env_lobe(prefilterTex, cubeSamp, rot, secDir,
                                            s1.rough, NoV, light.iblMaxMip);
            envAtHit = mix(envAtHit, lobe, lobeBlend);
        }
    } else {
        envAtHit = ollin_rt_env_lobe(prefilterTex, cubeSamp, rot, secDir,
                                     s1.rough, NoV, light.iblMaxMip);
    }

    // First hit: specular (the traced second bounce, F0-tinted, so a metal reads as a
    // color-tinted mirror rather than a flat blob) + diffuse (the environment's
    // irradiance, or the probe field's bounce where it's active, + the scene's direct
    // lights as Lambert, faded out as metalness rises).
    float3 col = envAtHit * F;
    float3 irr1 = (light.giOrigin.w > 0.0)
        ? ollin_gi_sample_cascaded(s1.P, s1.N, -rayDir, light, giIrradiance, giDepth, giOffsets)
          / max(light.iblIntensity, 1e-3)
        : irradianceTex.sample(cubeSamp, rot * s1.N).rgb;
    float3 diffuse = ollin_rt_ambient(s1, irr1)
                   + ollin_rt_direct(s1, light, -rayDir, ltcAmp, iesProfiles, cookies);
    col += diffuse * (1.0 - s1.metal);
    // The surface's own light, under its layers like the body it comes from.
    col += ollin_rt_glow(s1, light);
    // The layered lobes over the finished body: the sheen's own broad environment gather,
    // then the coat's polished film taking the radiance this trace already found.
    col = ollin_rt_layer_lobes(col, s1, NoV, secDir, envAtHit,
                               prefilterTex, cubeSamp, rot, sheenLUT, light);
    // Atmosphere: the reflected leg crosses the same medium, so the hit's radiance
    // fogs by the surface-to-hit path (analytic extinction + ambient only; the shaft
    // march is not traced into reflections). Shared by the inline and deferred paths,
    // so a mirror never shows a crisply un-fogged copy of a hazed scene. The primary
    // eye-to-surface leg is fogged by the receiving fragment on its composed color;
    // an environment miss keeps the environment's clarity (the documented envelope).
    if (light.fogColor.w > 1.5) {
        float tHit = length(s1.P - rayOrigin);
        float tau = ollin_fog_optical_depth(rayOrigin, rayDir, tHit,
                                            light.fogParams.x, light.fogParams.y,
                                            light.fogParams2.w);
        float3 T3, Lin;
        ollin_aerial_split(tau, rayDir, light, T3, Lin);
        col = col * T3 + Lin * (1.0 - T3);
    } else if (light.fogColor.w > 0.0) {
        float tHit = length(s1.P - rayOrigin);
        float T = exp(-ollin_fog_optical_depth(rayOrigin, rayDir, tHit,
                                               light.fogParams.x, light.fogParams.y,
                                            light.fogParams2.w));
        col = col * T + light.fogColor.rgb * (1.0 - T);
    }
    return col;
}

static inline float4 ollin_rt_reflection_trace(float3 worldPos, float3 n, float3 R,
                                               instance_acceleration_structure accel,
                                               thread OllinRayQuery &q,
                                               const device OllinMeshVertex *verts,
                                               const device uint *geoOffsets,
                                               constant OllinLighting &light,
                                               texturecube<float> irradianceTex,
                                               texturecube<float> prefilterTex,
                                               sampler cubeSamp, float3x3 rot,
                                               texture2d<float> ltcAmp,
                                               texture2d_array<float> iesProfiles,
                                               texture2d_array<float> cookies,
                                               texture2d<float> sheenLUT,
                                               texture2d<float> giIrradiance,
                                               texture2d<float> giDepth,
                                               // How far the ray went before it hit, for a caller
                                               // that reuses the hit *point* rather than the ray
                                               // (the glossy resolve). 0 on a miss: nothing was
                                               // met, so the direction is all there is. Null for
                                               // every caller that does not ask, which folds the
                                               // writes away.
                                               texture2d<float> giOffsets,
                                               thread float *hitT = nullptr,
                                               // The width of the lobe this ray was drawn
                                               // from, as a roughness. A ray that left a
                                               // rough surface stands for a whole cone of
                                               // rays, so no surface it reaches can hold an
                                               // image sharper than that cone. Without the
                                               // rule a satin floor looking at a mirror ball
                                               // reads one pinpoint light through it and
                                               // comes back many times brighter than the ray
                                               // beside it, which is the white speckle a
                                               // stochastic reflection is known for: on the
                                               // glossy example's floor it is the difference
                                               // between 1.53 grain and 0.82, and it is
                                               // plain to the eye at native size where no
                                               // whole-frame number says so. The cone
                                               // travels the whole chain (this surface, the
                                               // one it reflects, and the tail past them),
                                               // and it travels at its full width: a
                                               // fraction of it was measured and leaves the
                                               // speckle in. 0 = a mirror ray, which carries
                                               // no width and clamps nothing.
                                               float minRough = 0.0) {
    float eps = max(light.rtReflectionBias, 1e-4);
    if (hitT) { *hitT = 0.0; }
    ray r;
    r.origin = worldPos + n * eps;        // lift off the surface (self-hit guard)
    r.direction = R;
    // The lift along the normal is the self-hit guard (a reflected ray points out of
    // its own surface's half-space, so it cannot re-hit the plane it left); keep
    // min_distance well under the lift, or it eats the *neighboring* surface where
    // two reflectors meet: at a pillar base sitting on a mirror floor, the floor
    // crossing lands inside a min_distance of eps, the ray tunnels into the slab,
    // and every contact edge grows a 1-2px black seam no anti-aliasing can remove.
    r.min_distance = eps * 0.05;
    r.max_distance = 1e9;                 // exact trace; a long ray is no costlier than a short one
    if (!ollin_rt_query(q, r, accel))
        return float4(0.0);               // the ray left the scene -> the environment (caller's fallback)

    float2 cone = ollin_rt_cone(light, worldPos, minRough);
    OllinRTSurface s1 = ollin_rt_fetch_surface(q, verts, geoOffsets, r.origin, R, cone);
    cone.x += cone.y * length(s1.P - r.origin);
    if (hitT) { *hitT = length(s1.P - r.origin); }
    s1.rough = max(s1.rough, minRough);   // no sharper than the cone that arrived
    float3 col = ollin_rt_hit_radiance(s1, r.origin, R, eps, accel, q, verts, geoOffsets,
                                       light, irradianceTex, prefilterTex, cubeSamp, rot,
                                       ltcAmp, iesProfiles, cookies, sheenLUT,
                                       giIrradiance, giDepth, giOffsets, minRough, cone);
    return float4(col, 1.0);
}

// The inline single-ray form (render targets and the raymarched fields): trace, fall back
// to the environment on a miss, and blend the sharp mirror toward the prefiltered
// environment by the *primary* surface's roughness (a single ray can't blur). A miss
// returns `envReflection` exactly (mixing env toward env is the identity), so hit
// and miss both shade the same as a direct single-expression evaluation.
static inline float3 ollin_rt_reflection(float3 worldPos, float3 n, float3 R, float rough,
                                         instance_acceleration_structure accel,
                                         thread OllinRayQuery &q,
                                         const device OllinMeshVertex *verts,
                                         const device uint *geoOffsets,
                                         constant OllinLighting &light,
                                         texturecube<float> irradianceTex,
                                         texturecube<float> prefilterTex,
                                         sampler cubeSamp, float3x3 rot,
                                         float3 envReflection,
                                         texture2d<float> ltcAmp,
                                         texture2d_array<float> iesProfiles,
                                         texture2d_array<float> cookies,
                                         texture2d<float> sheenLUT,
                                         texture2d<float> giIrradiance,
                                         texture2d<float> giDepth,
                                         texture2d<float> giOffsets) {
    float4 hit = ollin_rt_reflection_trace(worldPos, n, R, accel, q, verts, geoOffsets,
                                           light, irradianceTex, prefilterTex, cubeSamp, rot,
                                           ltcAmp, iesProfiles, cookies, sheenLUT,
                                           giIrradiance, giDepth, giOffsets);
    float3 col = mix(envReflection, hit.rgb, hit.a);
    return mix(col, envReflection, smoothstep(0.12, 0.55, rough));
}

// The view *through* a transmissive surface, traced against the actual scene: the
// refraction upgrade that uses the same `rayTracedReflections()` opt-in (and accel
// structure) as the mirror trace, replacing the environment-refraction sample the way
// the reflection trace replaces the prefilter sample. `envTransmitted` is that sample,
// the miss fallback and the glossy blend target (a single ray can't blur, the
// reflection rule).
//
// Two walks by body type:
// - **Solid** (thickness > 0): refract into the body at the entry interface and trace
//   the interior leg. A *back face* hit is the surface the ray is leaving, i.e. the
//   body's real exit (no analytic thickness march needed; the traced interior span also
//   feeds Beer-Lambert exactly): refract again there and trace on into the scene. A
//   *front face* hit inside is an embedded object seen through the entry interface;
//   shade it where it is. Total internal reflection at the exit carries straight on
//   (bounded fudge; a real internal bounce would recurse unboundedly).
// - **Thin** (thickness 0): a pane or shell displaces the view imperceptibly, so the
//   walk continues the straight view ray, passing through back faces (its own far
//   shell) and shading the first front face it meets. Bounded hops so nested shells
//   can't loop forever.
// Hits shade through the shared two-bounce hit shade, so a surface reads the same
// through glass as in a mirror; glass seen through glass shades as the opaque surface
// it would be without its own transmission (the documented v1 envelope).
static inline float3 ollin_rt_refraction(float3 worldPos, float3 n, float3 viewDir,
                                         constant OllinMaterial &mat,
                                         instance_acceleration_structure accel,
                                         thread OllinRayQuery &q,
                                         const device OllinMeshVertex *verts,
                                         const device uint *geoOffsets,
                                         constant OllinLighting &light,
                                         texturecube<float> irradianceTex,
                                         texturecube<float> prefilterTex,
                                         sampler cubeSamp, float3x3 rot,
                                         float3 envTransmitted,
                                         texture2d<float> ltcAmp,
                                         texture2d_array<float> iesProfiles,
                                         texture2d_array<float> cookies,
                                         texture2d<float> sheenLUT,
                                         texture2d<float> giIrradiance,
                                         texture2d<float> giDepth,
                                         texture2d<float> giOffsets,
                                         // A body the acceleration structure doesn't hold
                                         // (a marched field) supplies its own far interface
                                         // here: xyz the exit point, w > 0 that it's set,
                                         // with the normal already facing the interior ray.
                                         // Zero means "find the exit by tracing", the mesh
                                         // path, which is byte-identical to before.
                                         float4 bodyExit = float4(0.0),
                                         float3 bodyExitNormal = float3(0.0),
                                         // The index to refract at; 0 takes the
                                         // material's own. A dispersive body walks
                                         // once per channel, each at its own.
                                         float ior = 0.0) {
    float eps = max(light.rtReflectionBias, 1e-4);
    float rough = clamp((float)mat.roughness, 0.045, 1.0);
    float index = ior > 0.0 ? ior : mat.ior;
    float3 col = envTransmitted;
    float3 absorb = float3(1.0);
    // The view through the body carries a pixel's own footprint on, so a surface seen
    // through glass reads its maps at the level it would read them at head on.
    float2 cone = ollin_rt_cone(light, worldPos, 0.0);

    if (mat.thickness > 0.0) {
        // Solid: into the body along the refracted direction.
        float3 rr = refract(-viewDir, n, 1.0 / index);
        ray r;
        r.origin = worldPos + rr * eps;   // the refracted ray points into the surface's
        r.direction = rr;                 // back half-space, so it can't re-hit the entry plane
        r.min_distance = eps * 0.05;
        r.max_distance = 1e9;
        // Resolve the far interface first, from whichever source owns it, then leave
        // through it once below. `span` is the interior run Beer-Lambert absorbs over.
        bool haveExit = false, embedded = false;
        float3 exitP = float3(0.0), exitN = float3(0.0);
        float span = -1.0;
        OllinRTSurface inside;
        if (ollin_rt_query(q, r, accel)) {
            bool backface = false;
            OllinRTSurface s = ollin_rt_fetch_surface(q, verts, geoOffsets, r.origin, rr, backface,
                                                      cone);
            float tracedSpan = length(s.P - worldPos);
            // A caller's own exit wins only while it really is the nearer surface, so an
            // object embedded in the body still shows through the entry interface alone.
            if (bodyExit.w <= 0.0 || length(bodyExit.xyz - worldPos) > tracedSpan) {
                // Beer-Lambert over the *traced* interior span (the real geometry, not the
                // analytic thickness estimate the environment path has to settle for).
                span = tracedSpan;
                if (backface) { haveExit = true; exitP = s.P; exitN = s.N; }
                else { embedded = true; inside = s; }
            }
        }
        if (span < 0.0 && bodyExit.w > 0.0) {
            // The acceleration structure holds nothing of this body: its own exit stands in.
            haveExit = true;
            exitP = bodyExit.xyz;
            exitN = bodyExitNormal;
            span = length(exitP - worldPos);
        }
        if (span > 0.0 && mat.attenuation.w > 0.0)
            absorb = pow(mat.attenuation.rgb, span / mat.attenuation.w);
        if (embedded) {
            // A front face inside the body: an embedded object, seen through the
            // entry interface alone.
            col = ollin_rt_hit_radiance(inside, r.origin, rr, eps, accel, q, verts, geoOffsets,
                                        light, irradianceTex, prefilterTex, cubeSamp, rot,
                                        ltcAmp, iesProfiles, cookies, sheenLUT,
                                        giIrradiance, giDepth, giOffsets, 0.0,
                                        float2(cone.x + cone.y * span, cone.y));
        } else if (haveExit) {
            // The body's exit: refract back out (the exit normal faces the interior ray,
            // exactly the side refract() wants) and trace the scene.
            float3 exitDir = refract(rr, exitN, index);
            if (length_squared(exitDir) < 1e-6) exitDir = rr;   // TIR: carry on
            ray r2;
            r2.origin = exitP + exitDir * eps;
            r2.direction = exitDir;
            r2.min_distance = eps * 0.05;
            r2.max_distance = 1e9;
            if (ollin_rt_query(q, r2, accel)) {
                float2 coneOut = float2(cone.x + cone.y * span, cone.y);
                OllinRTSurface s2 = ollin_rt_fetch_surface(q, verts, geoOffsets,
                                                           r2.origin, exitDir, coneOut);
                coneOut.x += coneOut.y * length(s2.P - r2.origin);
                col = ollin_rt_hit_radiance(s2, r2.origin, exitDir, eps, accel, q, verts,
                                            geoOffsets, light, irradianceTex, prefilterTex,
                                            cubeSamp, rot, ltcAmp, iesProfiles, cookies,
                                            sheenLUT, giIrradiance, giDepth, giOffsets, 0.0,
                                            coneOut);
            } else {
                col = prefilterTex.sample(cubeSamp, rot * exitDir,
                                          level(rough * light.iblMaxMip)).rgb;
            }
        } else {
            // Nothing along the interior ray at all (an open mesh posing as a solid):
            // the environment along the refracted direction is the honest answer.
            col = prefilterTex.sample(cubeSamp, rot * rr,
                                      level(rough * light.iblMaxMip)).rgb;
        }
    } else {
        // Thin: continue the straight view ray, hopping through our own (and any
        // nested) back faces until a real surface or the sky.
        float3 dir = -viewDir;
        float3 origin = worldPos + dir * eps;
        for (int hop = 0; hop < 4; hop++) {
            ray r;
            r.origin = origin;
            r.direction = dir;
            r.min_distance = eps * 0.05;
            r.max_distance = 1e9;
            if (!ollin_rt_query(q, r, accel)) {
                col = envTransmitted;     // left the scene: the environment sample
                break;
            }
            bool backface = false;
            OllinRTSurface s = ollin_rt_fetch_surface(q, verts, geoOffsets, origin, dir, backface,
                                                      cone);
            cone.x += cone.y * length(s.P - origin);
            if (backface) {
                origin = s.P + dir * eps; // our own far shell: pass through
                continue;
            }
            col = ollin_rt_hit_radiance(s, origin, dir, eps, accel, q, verts, geoOffsets,
                                        light, irradianceTex, prefilterTex, cubeSamp, rot,
                                        ltcAmp, iesProfiles, cookies, sheenLUT,
                                        giIrradiance, giDepth, giOffsets, 0.0, cone);
            break;
        }
    }

    // A single ray can't frost: blend the traced result toward the (mip-blurred)
    // environment sample by roughness, the reflection wrapper's rule and constants.
    return mix(col * absorb, envTransmitted, smoothstep(0.12, 0.55, rough));
}
#endif

// A mesh receiver's occlusion by the raymarched SDF fields under a point / ray-traced caster.
// Defined in the later ShaderRaymarch segment (it marches the 3D field VM); forward-declared
// here so the lit mesh fragments below can call it (one concatenated compile unit). The march
// budget is a fixed step count (the lit mesh fragments have no Uniforms3D / quality dial bound).
constant constexpr int OLLIN_MESH_FIELD_SHADOW_STEPS = 48;
static float ollin_fields_shadow(float3 worldPos, float3 n, float3 lightPos,
                                 const device SDF3DGroupInstance *fields,
                                 const device SDFNode3D *fieldNodes,
                                 int fieldCount, int steps);

// The mesh-receiver field-shadow factor, one channel per shadow caster: march the SDF
// fields toward each point / ray-traced caster's light (gated on `fieldCasterCount`,
// which the renderer sets only when some caster needs the march). A directional or spot
// caster has the field rendered into its own map layer instead, so its channel stays
// lit, and so does a slot with no caster. float4(1) when there are no field casters, so
// a mesh-only / directional scene takes the byte-identical path, and a frame with one
// caster marches exactly once.
static inline float4 meshFieldShadowFactor(float3 worldPos, float3 normal,
                                           constant OllinLighting &light,
                                           const device SDF3DGroupInstance *fields,
                                           const device SDFNode3D *fieldNodes) {
    float4 f = float4(1.0);
    if (light.fieldCasterCount <= 0) { return f; }
    float3 n = normalize(normal);
    for (int c = 0; c < light.shadowCasterCount; c++) {
        constant OllinShadowCaster &sc = light.shadowCasters[c];
        if (sc.lightIndex < 0 || sc.kind == 0) continue;
        f[c] = ollin_fields_shadow(worldPos, n, light.lights[sc.lightIndex].position.xyz,
                                   fields, fieldNodes, light.fieldCasterCount,
                                   OLLIN_MESH_FIELD_SHADOW_STEPS);
    }
    return f;
}

// How a lit mesh resolves its point/RT field-cast shadow: march the field inline (full-res /
// export, byte-identical), or, in the live preview where the per-pixel march is the bottleneck,
// sample the precomputed half-res field-shadow texture by screen position (the RenderQuality dial,
// `fieldShadowMode == 1`). The half-res factor is low-frequency, so bilinear upsampling is clean.
static inline float4 ollin_resolve_mesh_field_shadow(float2 screenPos, float3 worldPos, float3 normal,
                                                     constant OllinLighting &light,
                                                     const device SDF3DGroupInstance *fields,
                                                     const device SDFNode3D *fieldNodes,
                                                     texture2d<float> fieldShadowTex) {
    if (light.fieldShadowMode == 1) {
        constexpr sampler s(filter::linear, address::clamp_to_edge);
        // The half-res texture covers the full framebuffer; `position.xy` (full-res pixels) maps to
        // it by the resolution scale, so uv = position·scale / texSize is independent of the
        // logical viewport (which differs from the pixel size on a Retina drawable).
        float2 texSize = float2(fieldShadowTex.get_width(), fieldShadowTex.get_height());
        float2 uv = screenPos * light.fieldShadowScale / max(texSize, float2(1.0));
        return fieldShadowTex.sample(s, uv);
    }
    return meshFieldShadowFactor(worldPos, normal, light, fields, fieldNodes);
}

// The half-res field-shadow pre-pass fragment (the live RenderQuality path): re-renders the
// receiver meshes at reduced resolution and outputs only their point/RT field-cast shadow
// factors (the inline march), a channel per caster, depth-tested like the main mesh pass so
// the front surface wins. The full-res mesh fragments then sample it instead of marching per
// pixel. The target clears to 1 (lit), so background / silhouette texels read lit in every
// channel.
fragment float4 ollin_mesh_fieldshadow_fragment(MeshOut in [[stage_in]],
                                                constant OllinLighting &light [[buffer(0)]],
                                                const device SDF3DGroupInstance *fields [[buffer(4)]],
                                                const device SDFNode3D *fieldNodes [[buffer(5)]]) {
    return meshFieldShadowFactor(in.worldPos, in.normal, light, fields, fieldNodes);
}

// Geometric specular anti-aliasing (`specularAntialiasing()`). One pixel covers a whole
// range of shading normals wherever the surface curves or a normal map turns, and a
// narrow highlight sampled once inside that range flickers as the surface moves: the
// speck lands in the sample on one frame and misses it on the next. The published answer
// is to treat that spread as part of the surface rather than as something to find. The
// screen-space derivatives of the shading normal measure the spread, and adding it to the
// roughness turns the missed speck into a slightly broader highlight that holds still.
// Written from the published technique (normal-distribution filtering, in the isotropic
// form that reads the world-space normal's own derivatives and so needs no tangent
// frame); see the README Techniques list.
//
// The kernel is in α² units (α is the perceptual roughness squared, the linear roughness
// the terms below use), so it adds straight onto α². `sigma2` is the variance of the
// pixel filter in image space, 0.25 at strength 1 for its own σ of half a pixel, and the
// cap is what stops a silhouette pixel, where one quad straddles two surfaces, from
// turning matte. A zero `sigma2` returns zero, so a frame that does not filter never
// takes the two derivatives and every roughness read below is byte-identical.
//
// The published work gives two kernels: the conservative one (twice this, the sum of the
// covariance eigenvalues) takes out more of the aliasing and says plainly that it widens
// more than the surface asks for, and the one below (their average) balances the two.
// This takes the average, because a sketch that asked for polished metal should still
// get polished metal, and doubling the strength reaches the conservative form for a
// surface that needs it.
constant float OLLIN_NDF_FILTER_CAP = 0.18;

static inline float ollin_ndf_filter_kernel(float3 n, float sigma2) {
    if (sigma2 <= 0.0) return 0.0;
    float3 dndx = dfdx(n), dndy = dfdy(n);
    return min(sigma2 * (dot(dndx, dndx) + dot(dndy, dndy)), OLLIN_NDF_FILTER_CAP);
}

// Widen one perceptual roughness by the kernel above. α = r², so α² = r⁴, and the
// filtered roughness is the fourth root of the sum. A zero kernel returns the value it
// was given rather than sending it through two roots, which is what keeps an unfiltered
// frame bit-for-bit what it was. (The parameter cannot be called `kernel`, which is a
// reserved word here.)
static inline float ollin_ndf_filtered(float perceptual, float widen) {
    if (widen <= 0.0) return perceptual;
    float a2 = perceptual * perceptual;
    return sqrt(sqrt(saturate(a2 * a2 + widen)));
}

// Physically-based (Cook-Torrance microfacet) BRDF terms for the metallic-roughness
// model (shading model 3). Each takes the *perceptual* roughness and squares it for the
// linear α internally, so the three stay in step. Written from the published technique
// (GGX/Trowbridge-Reitz distribution, height-correlated Smith visibility, which folds in
// the 1/(4·N·L·N·V) denominator, and Schlick's Fresnel); see the README Techniques list.
static inline float ollin_pbr_D_GGX(float NoH, float roughness) {
    float a = roughness * roughness;             // α (linear roughness)
    float d = NoH * a;
    float k = a / (1.0 - NoH * NoH + d * d);     // fp16-safe optimized GGX
    return k * k * (1.0 / 3.14159265);
}

static inline float ollin_pbr_V_SmithGGX(float NoV, float NoL, float roughness) {
    float a = roughness * roughness;             // α
    float a2 = a * a;
    float GGXV = NoL * sqrt(NoV * NoV * (1.0 - a2) + a2);
    float GGXL = NoV * sqrt(NoL * NoL * (1.0 - a2) + a2);
    return 0.5 / max(GGXV + GGXL, 1e-5);         // includes /(4·NoL·NoV)
}

// The specular lobe's single-scatter directional albedo at normal-incidence
// reflectance 1 (the split-sum LUT's scale + bias row), read back from the baked
// LUT itself so every shading path prices its energy against the same integral the
// image-based ambient composites with. The LUT is environment-independent and is
// baked for any frame that carries a physically-based finish (`ensureBRDFLUT`), so
// a physically-based read never lands on a stand-in texture.
static inline float ollin_pbr_ess(texture2d<float> brdfLUT, float NoV, float rough) {
    constexpr sampler lutSamp(filter::linear, address::clamp_to_edge);
    float2 ab = brdfLUT.sample(lutSamp, float2(NoV, rough)).rg;
    return saturate(ab.x + ab.y);
}

// Multiple-scattering energy compensation for the microfacet specular lobe (written
// from the published technique; see the README Techniques list). A single-scatter
// lobe drops the light that bounces across more than one microfacet, so rough metal
// darkens: a white-furnace probe of this renderer kept 36% at roughness 1. Scaling
// the lobe by 1 + F0 * (1/E - 1), with E its single-scatter directional albedo, puts
// the dropped bounces back: exact in the furnace, tinted by F0 because every extra
// bounce reflects off the metal again (a colored metal saturates as it brightens).
// The factor is 1 at E = 1 (smooth surfaces keep their look) and within a hair of 1
// for dielectrics (F0 near 0.04), so plastics are untouched to the eye. The floor on
// E only bounds a degenerate LUT texel; real values stay well above it.
static inline float3 ollin_pbr_energy_comp(float3 F0, float ess) {
    return 1.0 + F0 * (1.0 / max(ess, 0.1) - 1.0);
}

// The directional albedo of the compensated lobe the lights shade with: the split-sum
// LUT's scale and bias at this view (F0·A + B, the single scatter) times the
// compensation that puts the multiple bounces back. One minus it is the share the matte
// body under the lobe keeps, so a white dielectric sends back the light that reaches it
// at every view angle and roughness: the body weighted by the lobe's albedo at the view
// direction alone, the layering the published surface models use (README Techniques).
// A body weighted by one minus the Fresnel at the half vector instead kept 135% of a
// uniform field at grazing at roughness 0.2, since most of the lamps a grazing view
// sees sit far from the mirror direction, where that Fresnel is small.
static inline float3 ollin_pbr_lobe_albedo(texture2d<float> brdfLUT, float3 F0, float NoV,
                                           float rough) {
    constexpr sampler lutSamp(filter::linear, address::clamp_to_edge);
    float2 ab = brdfLUT.sample(lutSamp, float2(NoV, rough)).rg;
    return (F0 * ab.x + ab.y) * ollin_pbr_energy_comp(F0, saturate(ab.x + ab.y));
}

// The Smith masking term for one direction (GGX), the half the height-correlated
// visibility above does not expose. The glossy reflection lobe's sampling density needs
// it on its own: a direction drawn from the distribution of *visible* normals has
// probability G1(V)·max(0, V·H)·D(H) / (N·V), and dividing that by the reflection
// operator's Jacobian 4(V·H) leaves G1(V)·D(H) / (4·N·V). Perceptual roughness in, like
// its siblings.
static inline float ollin_pbr_G1_SmithGGX(float NoV, float roughness) {
    float a = roughness * roughness;             // α
    float a2 = a * a;
    return 2.0 * NoV / max(NoV + sqrt(a2 + (1.0 - a2) * NoV * NoV), 1e-5);
}

static inline float3 ollin_pbr_F_Schlick(float VoH, float3 F0) {
    float f = pow(1.0 - VoH, 5.0);
    return F0 + (float3(1.0) - F0) * f;
}

// The two layered physically-based lobes. **Clear coat** is a second Cook-Torrance
// specular lobe over the base: GGX at the coat's own roughness, the cheap Kelemen
// visibility, and Schlick Fresnel at a fixed 0.04 (an IOR-1.5 lacquer film). The base
// layer dims by (1 - Fc), the energy the coat reflects away, and its normal-incidence
// reflectance re-derives for a coat-to-surface interface instead of air. **Sheen** is
// the inverted-alpha sine distribution with the cloth visibility term: a soft fuzz
// lobe that rims silhouettes, no Fresnel, tinted directly by the sheen color; its
// directional albedo E (baked once into the sheen LUT, fragment texture 12) scales
// the base down so the layering conserves energy. Both written from the published
// techniques (README Techniques list).
static inline float ollin_pbr_V_Kelemen(float LoH) {
    return 0.25 / max(LoH * LoH, 1e-4);
}

static inline float ollin_pbr_D_Charlie(float NoH, float roughness) {
    float a = max(roughness * roughness, 1e-3);   // α (linear roughness)
    float invA = 1.0 / a;
    float sin2h = max(1.0 - NoH * NoH, 0.0078125);
    return (2.0 + invA) * pow(sin2h, invA * 0.5) / (2.0 * 3.14159265);
}

static inline float ollin_pbr_V_Neubelt(float NoV, float NoL) {
    return 1.0 / max(4.0 * (NoL + NoV - NoL * NoV), 1e-4);
}

// The base layer's F0 seen through the coat: light reaching the base has already
// refracted through the IOR-1.5 film, so its normal-incidence reflectance re-derives
// for that interface (componentwise; the call sites blend by the coat intensity, so
// no coat keeps the exact original F0).
static inline float3 ollin_pbr_coat_f0(float3 f0) {
    float3 s = sqrt(clamp(f0, 0.0, 0.98));
    float3 r = (float3(1.0) - 5.0 * s) / (float3(5.0) - s);
    return r * r;
}

// Thin-film interference over the physically-based lobe (`thinFilm` in the shared
// library carries the optics). It depends on the view angle alone, so both forms take
// the view cosine the caller already has, and both are inert at strength 0, which is
// what keeps every film-less material on its exact old arithmetic.
//
// A term that traces one direction takes the reflectance straight (the film replaces
// the surface's own Fresnel); a term that integrates a whole lobe at once (an area
// light, an environment) takes the straight-on reflectance that stands in for it,
// since those carry their own angular response and would otherwise apply it twice.
static inline float3 ollin_pbr_film_F(float3 F, float3 f0, float NoV,
                                      float strength, float thicknessNm, float filmIor) {
    return mix(F, thinFilm(NoV, f0, filmIor, thicknessNm), strength);
}
static inline float3 ollin_pbr_film_f0(float3 f0, float NoV,
                                       float strength, float thicknessNm, float filmIor) {
    float3 reflectance = thinFilm(NoV, f0, filmIor, thicknessNm);
    return mix(f0, thinFilmF0(reflectance, NoV), strength);
}

// MARK: - Area lights (linearly transformed cosines)
//
// A panel, disk, or tube of light has no closed-form shading integral for a microfacet
// lobe, but a *linearly transformed cosine* does: a 3x3 transform of the clamped-cosine
// distribution both approximates the GGX lobe well and still integrates analytically
// over the light's shape (the Heitz/Dupuy/Hill/Neubelt technique; the sphere/disk and
// line extensions are Heitz/Dupuy and Heitz/Hill). The fitted transforms ship as two
// 64x64 float tables (`Resources/LTC/ltc_tables.bin`, provenance + license in the
// notice beside it): table 1 the inverse transform per (perceptual roughness,
// sqrt(1 - cos view angle)) texel, stored sparse (m00, m02, m20, m22, normalized by
// the middle element); table 2 the (BRDF norm, average Schlick Fresnel, unused,
// horizon-clipped sphere form factor) terms. Bound at fragment textures 8/9 on every
// pipeline that shades through `meshLitColor`, gated by `light.ltcEnabled`.

constexpr sampler ollinLTCSampler(filter::linear, address::clamp_to_edge);

// The half-texel LUT mapping: the tables span their domains inclusive of both ends,
// so sampling remaps [0, 1] onto texel centers (no half-texel wobble at the edges).
static inline float2 ollin_ltc_uv(float roughness, float NoV) {
    const float size = 64.0;
    float2 uv = float2(roughness, sqrt(saturate(1.0 - NoV)));
    return uv * ((size - 1.0) / size) + (0.5 / size);
}

// One polygon edge's contribution to the vector irradiance integral. The analytic
// form needs the edge arc's theta/sin(theta); the rational fit below replaces the
// acos (the technique's standard fit, stable at the +-1 poles).
static inline float3 ollin_ltc_edge(float3 v1, float3 v2) {
    float x = dot(v1, v2);
    float y = abs(x);
    float a = 0.8543985 + (0.4965155 + 0.0145206 * y) * y;
    float b = 3.4175940 + (4.1616724 + y) * y;
    float v = a / b;
    float thetaSinTheta = (x > 0.0) ? v : 0.5 * rsqrt(max(1.0 - x * x, 1e-7)) - v;
    return cross(v1, v2) * thetaSinTheta;
}

// Clip a quad (in the shading frame, z up) to the z >= 0 horizon. The 16 sign
// configurations each have a fixed clipped polygon (3-5 vertices); `n` returns the
// count, with L[3]/L[4] closing the loop for the 3- and 4-vertex cases.
static inline void ollin_ltc_clip_quad(thread float3 *L, thread int &n) {
    int config = 0;
    if (L[0].z > 0.0) config += 1;
    if (L[1].z > 0.0) config += 2;
    if (L[2].z > 0.0) config += 4;
    if (L[3].z > 0.0) config += 8;

    n = 0;
    if (config == 0) {
        // all below the horizon
    } else if (config == 1) {
        n = 3;
        L[1] = -L[1].z * L[0] + L[0].z * L[1];
        L[2] = -L[3].z * L[0] + L[0].z * L[3];
    } else if (config == 2) {
        n = 3;
        L[0] = -L[0].z * L[1] + L[1].z * L[0];
        L[2] = -L[2].z * L[1] + L[1].z * L[2];
    } else if (config == 3) {
        n = 4;
        L[2] = -L[2].z * L[1] + L[1].z * L[2];
        L[3] = -L[3].z * L[0] + L[0].z * L[3];
    } else if (config == 4) {
        n = 3;
        L[0] = -L[3].z * L[2] + L[2].z * L[3];
        L[1] = -L[1].z * L[2] + L[2].z * L[1];
    } else if (config == 5) {
        n = 0;   // opposite corners only: degenerate, treated as fully clipped
    } else if (config == 6) {
        n = 4;
        L[0] = -L[0].z * L[1] + L[1].z * L[0];
        L[3] = -L[3].z * L[2] + L[2].z * L[3];
    } else if (config == 7) {
        n = 5;
        L[4] = -L[3].z * L[0] + L[0].z * L[3];
        L[3] = -L[3].z * L[2] + L[2].z * L[3];
    } else if (config == 8) {
        n = 3;
        L[0] = -L[0].z * L[3] + L[3].z * L[0];
        L[1] = -L[2].z * L[3] + L[3].z * L[2];
        L[2] = L[3];
    } else if (config == 9) {
        n = 4;
        L[1] = -L[1].z * L[0] + L[0].z * L[1];
        L[2] = -L[2].z * L[3] + L[3].z * L[2];
    } else if (config == 10) {
        n = 0;   // opposite corners only: degenerate, treated as fully clipped
    } else if (config == 11) {
        n = 5;
        L[4] = L[3];
        L[3] = -L[2].z * L[3] + L[3].z * L[2];
        L[2] = -L[2].z * L[1] + L[1].z * L[2];
    } else if (config == 12) {
        n = 4;
        L[1] = -L[1].z * L[2] + L[2].z * L[1];
        L[0] = -L[0].z * L[3] + L[3].z * L[0];
    } else if (config == 13) {
        n = 5;
        L[4] = L[3];
        L[3] = L[2];
        L[2] = -L[1].z * L[2] + L[2].z * L[1];
        L[1] = -L[1].z * L[0] + L[0].z * L[1];
    } else if (config == 14) {
        n = 5;
        L[4] = -L[0].z * L[3] + L[3].z * L[0];
        L[0] = -L[0].z * L[1] + L[1].z * L[0];
    } else if (config == 15) {
        n = 4;
    }
    if (n == 3) L[3] = L[0];
    if (n == 4) L[4] = L[0];
}

// A deterministic tangent when the view sits exactly on the normal (V == N leaves
// nothing to project): any tangent is exact there (the head-on LUT row is fitted
// isotropic), so pick a stable one instead of normalizing a zero vector into NaNs.
static inline float3 ollin_ltc_any_tangent(float3 N) {
    float3 axis = (abs(N.y) < 0.999) ? float3(0.0, 1.0, 0.0) : float3(1.0, 0.0, 0.0);
    return normalize(cross(axis, N));
}

// The view-aligned shading frame every LTC evaluation transforms into: T1 toward the
// view, T2 = N x T1, rows of the returned matrix (so M * v rotates world into frame).
static inline float3x3 ollin_ltc_frame(float3 N, float3 V) {
    float3 T1 = V - N * dot(V, N);
    float len = length(T1);
    float3 t1 = (len > 1e-6) ? T1 / len : ollin_ltc_any_tangent(N);
    float3 t2 = cross(N, t1);
    return transpose(float3x3(t1, t2, N));
}

// The exact rect evaluation: transform the four corners into clamped-cosine space,
// clip the polygon to the shading horizon, and sum the edge integrals. Returns the
// transformed lobe's integral over the panel (0...~1). The corner winding is chosen so
// the sum is positive on the side the light faces; `twoSided` folds the back side's
// negative integral in (abs) instead of clamping it away.
static inline float ollin_ltc_rect(float3 N, float3 V, float3 P, float3x3 Minv,
                                   float3 p0, float3 p1, float3 p2, float3 p3,
                                   bool twoSided) {
    float3x3 W = Minv * ollin_ltc_frame(N, V);

    float3 L[5];
    L[0] = W * (p0 - P);
    L[1] = W * (p1 - P);
    L[2] = W * (p2 - P);
    L[3] = W * (p3 - P);

    int n;
    ollin_ltc_clip_quad(L, n);
    if (n == 0) return 0.0;

    L[0] = normalize(L[0]);
    L[1] = normalize(L[1]);
    L[2] = normalize(L[2]);
    L[3] = normalize(L[3]);
    L[4] = normalize(L[4]);

    float sum = 0.0;
    sum += ollin_ltc_edge(L[0], L[1]).z;
    sum += ollin_ltc_edge(L[1], L[2]).z;
    sum += ollin_ltc_edge(L[2], L[3]).z;
    if (n >= 4) sum += ollin_ltc_edge(L[3], L[4]).z;
    if (n == 5) sum += ollin_ltc_edge(L[4], L[0]).z;

    return twoSided ? abs(sum) : max(0.0, sum);
}

// Three real roots of a cubic with a known-all-real spectrum, by the split
// Algorithm A / Algorithm D form of the trigonometric method (the numerically
// robust variant the disk evaluation below depends on; naive single-formula
// roots lose the small root's precision and the ellipse clipping visibly bands).
static inline float3 ollin_ltc_solve_cubic(float4 c) {
    // Normalize to x^3 + 3Bx^2 + 3Cx + D, dividing the middle terms by three.
    c.xyz /= c.w;
    c.yz /= 3.0;

    float B = c.z;
    float C = c.y;
    float D = c.x;

    // Hessian coefficients and the (scaled) discriminant. This spectrum is all-real,
    // so the discriminant and the negated Hessian terms are non-negative in exact
    // math; the clamps below only absorb float round-off (a value dipping a few ulps
    // under zero feeds sqrt a negative and the NaN reads as black speckle where a
    // surface grazes the disk's plane).
    float3 delta = float3(-c.z * c.z + c.y,
                          -c.y * c.z + c.x,
                          dot(float2(c.z, -c.y), c.xy));
    float discriminant = max(dot(float2(4.0 * delta.x, -delta.y), delta.zy), 0.0);

    float2 xlc, xsc;

    // Algorithm A: the largest root, from the depressed cubic at B.
    {
        float C_a = delta.x;
        float D_a = -2.0 * B * delta.x + delta.y;
        float theta = atan2(sqrt(discriminant), -D_a) / 3.0;
        float x_1a = 2.0 * sqrt(max(-C_a, 0.0)) * cos(theta);
        float x_3a = 2.0 * sqrt(max(-C_a, 0.0)) * cos(theta + (2.0 / 3.0) * 3.14159265);
        float xl = (x_1a + x_3a > 2.0 * B) ? x_1a : x_3a;
        xlc = float2(xl - B, 1.0);
    }

    // Algorithm D: the smallest root, from the reciprocal cubic at C.
    {
        float C_d = delta.z;
        float D_d = -D * delta.y + 2.0 * C * delta.z;
        float theta = atan2(D * sqrt(discriminant), -D_d) / 3.0;
        float x_1d = 2.0 * sqrt(max(-C_d, 0.0)) * cos(theta);
        float x_3d = 2.0 * sqrt(max(-C_d, 0.0)) * cos(theta + (2.0 / 3.0) * 3.14159265);
        float xs = (x_1d + x_3d < 2.0 * C) ? x_1d : x_3d;
        xsc = float2(-D, xs + C);
    }

    // The middle root from the two, then all three as ratios.
    float E = xlc.y * xsc.y;
    float F = -xlc.x * xsc.y - xlc.y * xsc.x;
    float G = xlc.x * xsc.x;
    float2 xmc = float2(C * F - B * G, -B * F + C * E);

    float3 root = float3(xsc.x / xsc.y, xmc.x / xmc.y, xlc.x / xlc.y);
    if (root.x < root.y && root.x < root.z) {
        root.xyz = root.yxz;
    } else if (root.z < root.x && root.z < root.y) {
        root.xyz = root.xzy;
    }
    return root;
}

// The disk evaluation: the disk's bounding quad transforms into clamped-cosine space,
// where it becomes an arbitrary ellipse; an eigendecomposition finds the ellipse's
// axes, a cubic solve its horizon clipping, and the tabulated horizon-clipped sphere
// (table 2's w channel) turns the resulting form factor into the final integral.
static inline float ollin_ltc_disk(float3 N, float3 V, float3 P, float3x3 Minv,
                                   float3 center, float3 ex, float3 ey, bool twoSided,
                                   texture2d<float> ltcAmp) {
    float3x3 R = ollin_ltc_frame(N, V);

    // Three corners of the bounding quad (the same winding as the rect path), then
    // the ellipse's center and spanning axes in the shading frame.
    float3 L0 = R * (center - ex - ey - P);
    float3 L1 = R * (center - ex + ey - P);
    float3 L2 = R * (center + ex + ey - P);

    float3 C  = 0.5 * (L0 + L2);
    float3 V1 = 0.5 * (L1 - L2);
    float3 V2 = 0.5 * (L1 - L0);

    C  = Minv * C;
    V1 = Minv * V1;
    V2 = Minv * V2;

    // The one-sided front test: with this winding cross(V1, V2) points against the
    // panel's facing normal, so a lit (front) point sees a non-negative determinant.
    if (!twoSided && dot(cross(V1, V2), C) < 0.0) return 0.0;

    // Eigenvectors of the ellipse's moment matrix give its principal axes.
    float a, b;
    float d11 = dot(V1, V1);
    float d22 = dot(V2, V2);
    float d12 = dot(V1, V2);
    if (abs(d12) / sqrt(d11 * d22) > 0.0001) {
        float tr = d11 + d22;
        // Non-negative in exact math (Cauchy-Schwarz; tr - 2·det is (√d11 - √d22)²
        // when d12 vanishes): the clamps absorb float round-off, as in the cubic.
        float det = sqrt(max(-d12 * d12 + d11 * d22, 0.0));
        float u = 0.5 * sqrt(max(tr - 2.0 * det, 0.0));
        float v = 0.5 * sqrt(max(tr + 2.0 * det, 0.0));
        float eMax = (u + v) * (u + v);
        float eMin = (u - v) * (u - v);

        float3 V1_, V2_;
        if (d11 > d22) {
            V1_ = d12 * V1 + (eMax - d11) * V2;
            V2_ = d12 * V1 + (eMin - d11) * V2;
        } else {
            V1_ = d12 * V2 + (eMax - d22) * V1;
            V2_ = d12 * V2 + (eMin - d22) * V1;
        }
        a = 1.0 / eMax;
        b = 1.0 / eMin;
        V1 = normalize(V1_);
        V2 = normalize(V2_);
    } else {
        a = 1.0 / dot(V1, V1);
        b = 1.0 / dot(V2, V2);
        V1 *= sqrt(a);
        V2 *= sqrt(b);
    }

    float3 V3 = cross(V1, V2);
    if (dot(C, V3) < 0.0) V3 *= -1.0;

    float dist = dot(V3, C);
    if (dist <= 0.0) return 0.0;   // the ellipse plane passes through the shading point
    float x0 = dot(V1, C) / dist;
    float y0 = dot(V2, C) / dist;

    a *= dist * dist;
    b *= dist * dist;

    // The horizon-clipping cubic over the projected ellipse.
    float c0 = a * b;
    float c1 = a * b * (1.0 + x0 * x0 + y0 * y0) - a - b;
    float c2 = 1.0 - a * (1.0 + x0 * x0) - b * (1.0 + y0 * y0);
    float c3 = 1.0;

    float3 roots = ollin_ltc_solve_cubic(float4(c0, c1, c2, c3));
    float e1 = roots.x;
    float e2 = roots.y;
    float e3 = roots.z;

    float3 avgDir = float3(a * x0 / (a - e2), b * y0 / (b - e2), 1.0);
    avgDir = normalize(float3x3(V1, V2, V3) * avgDir);

    // e2 <= 0 <= e3 and e1 < 0 for a visible ellipse; clamped like the sqrts above.
    float len1 = sqrt(max(-e2 / e3, 0.0));
    float len2 = sqrt(max(-e2 / e1, 0.0));
    float formFactor = len1 * len2 * rsqrt((1.0 + len1 * len1) * (1.0 + len2 * len2));

    // The tabulated horizon-clipped sphere with that form factor and mean elevation.
    const float size = 64.0;
    float2 uv = float2(avgDir.z * 0.5 + 0.5, formFactor);
    uv = uv * ((size - 1.0) / size) + (0.5 / size);
    float scale = ltcAmp.sample(ollinLTCSampler, uv).w;
    return formFactor * scale;
}

// The line evaluation's two antiderivatives (the position and tangent halves of the
// analytic line integral).
static inline float ollin_ltc_fpo(float d, float l) {
    return l / (d * (d * d + l * l)) + atan(l / d) / (d * d);
}

static inline float ollin_ltc_fwt(float d, float l) {
    return l * l / (d * (d * d + l * l));
}

// The clamped-cosine integral along a line segment (endpoints in the shading frame),
// clipped to the horizon by moving a below-horizon endpoint to the crossing.
static inline float ollin_ltc_line_diffuse(float3 p1, float3 p2) {
    float3 wt = normalize(p2 - p1);
    if (p1.z <= 0.0 && p2.z <= 0.0) return 0.0;
    if (p1.z < 0.0) p1 = (+p1 * p2.z - p2 * p1.z) / (+p2.z - p1.z);
    if (p2.z < 0.0) p2 = (-p1 * p2.z + p2 * p1.z) / (-p2.z + p1.z);

    float l1 = dot(p1, wt);
    float l2 = dot(p2, wt);
    float3 po = p1 - l1 * wt;
    // The perpendicular distance to the line; floored so a surface point exactly on
    // the extended axis (a tube passing through geometry) can't divide by zero.
    float d = max(length(po), 1e-4);

    float I = (ollin_ltc_fpo(d, l2) - ollin_ltc_fpo(d, l1)) * po.z +
              (ollin_ltc_fwt(d, l2) - ollin_ltc_fwt(d, l1)) * wt.z;
    return I / 3.14159265;
}

// The transformed line integral: run the diffuse form in clamped-cosine space, then
// scale by the width factor (how the transform stretches directions across the line).
// The inverse-transpose falls out of the columns' cross products (the normal-matrix
// identity), so the sparse matrix never needs a general inverse.
static inline float ollin_ltc_line(float3 p1, float3 p2, float3x3 Minv) {
    float3 p1o = Minv * p1;
    float3 p2o = Minv * p2;
    float I = ollin_ltc_line_diffuse(p1o, p2o);

    // A shading point on the extended axis sees the segment edge-on (the cross of its
    // endpoints vanishes); the width factor is moot there, so fall back to 1 instead
    // of normalizing a zero vector into NaNs.
    float3 cr = cross(p1, p2);
    float crLen = length(cr);
    if (crLen < 1e-7) return I;
    float3 ortho = cr / crLen;
    float3 c0 = Minv[0], c1 = Minv[1], c2 = Minv[2];
    float det = dot(c0, cross(c1, c2));
    float3 invT = float3x3(cross(c1, c2), cross(c2, c0), cross(c0, c1)) * ortho / det;
    float w = 1.0 / max(length(invT), 1e-7);
    return w * I;
}

// One area light's diffuse and specular integrals at a surface point: the shared
// dispatch over the three shapes (rect / disk / tube), diffuse with the identity
// transform (an untransformed clamped cosine is exact Lambert), specular with the
// fitted inverse transform for this (roughness, view angle) texel. Intensity is carried in
// the light color as the emitting surface's radiance, so the result is scaled by
// the caller like any other light's N.L term.
static inline void ollin_ltc_light(OllinLight L, float3 n, float3 viewDir,
                                   float3 worldPos, float3x3 Minv,
                                   texture2d<float> ltcAmp,
                                   thread float &diffuse, thread float &specular,
                                   bool flipNormal = false) {
    float3 N = flipNormal ? -n : n;
    const float3x3 identity = float3x3(1.0);
    if (L.kind == 5) {
        // Tube: the analytic line integral times the tube radius. No end caps: a lit
        // tube reads without them, and a cap term would be a separate evaluation.
        float3x3 B = ollin_ltc_frame(N, viewDir);
        float3 axis = L.axisA.xyz * L.axisA.w;
        float3 p1 = B * (L.position.xyz - axis - worldPos);
        float3 p2 = B * (L.position.xyz + axis - worldPos);
        float radius = L.axisB.w;
        diffuse  = radius * ollin_ltc_line(p1, p2, identity);
        specular = radius * ollin_ltc_line(p1, p2, Minv);
    } else if (L.kind == 4) {
        float3 ex = L.axisA.xyz * L.axisA.w;
        float3 ey = L.axisB.xyz * L.axisB.w;
        bool twoSided = L.direction.w > 0.5;
        diffuse  = ollin_ltc_disk(N, viewDir, worldPos, identity, L.position.xyz, ex, ey, twoSided, ltcAmp);
        specular = ollin_ltc_disk(N, viewDir, worldPos, Minv,     L.position.xyz, ex, ey, twoSided, ltcAmp);
    } else {
        // Rect corners, wound so the integral is positive on the side the panel faces
        // (position + tangent frame packed by the CPU, facing normal = axisA x axisB).
        float3 ex = L.axisA.xyz * L.axisA.w;
        float3 ey = L.axisB.xyz * L.axisB.w;
        float3 c = L.position.xyz;
        float3 p0 = c - ex - ey;
        float3 p1 = c - ex + ey;
        float3 p2 = c + ex + ey;
        float3 p3 = c + ex - ey;
        bool twoSided = L.direction.w > 0.5;
        diffuse  = ollin_ltc_rect(N, viewDir, worldPos, identity, p0, p1, p2, p3, twoSided);
        specular = ollin_ltc_rect(N, viewDir, worldPos, Minv,     p0, p1, p2, p3, twoSided);
    }
}

// The diffuse half alone (the identity transform, exact Lambert over the shape), for
// callers that carry no specular term: the ray-traced reflection's hit shade, which
// adds the scene's direct lights as Lambert. Kept in step with `ollin_ltc_light`'s
// per-shape dispatch above; declared ahead of the ray-tracing block, which precedes
// this one in the concatenated compile unit. Only the disk path samples `ltcAmp`
// (the tabulated horizon-clipped sphere); the rect and tube integrals are closed-form.
static inline float ollin_ltc_diffuse(OllinLight L, float3 n, float3 viewDir,
                                      float3 worldPos, texture2d<float> ltcAmp) {
    const float3x3 identity = float3x3(1.0);
    if (L.kind == 5) {
        float3x3 B = ollin_ltc_frame(n, viewDir);
        float3 axis = L.axisA.xyz * L.axisA.w;
        float3 p1 = B * (L.position.xyz - axis - worldPos);
        float3 p2 = B * (L.position.xyz + axis - worldPos);
        return L.axisB.w * ollin_ltc_line(p1, p2, identity);
    }
    float3 ex = L.axisA.xyz * L.axisA.w;
    float3 ey = L.axisB.xyz * L.axisB.w;
    bool twoSided = L.direction.w > 0.5;
    if (L.kind == 4) {
        return ollin_ltc_disk(n, viewDir, worldPos, identity, L.position.xyz, ex, ey,
                              twoSided, ltcAmp);
    }
    float3 c = L.position.xyz;
    float3 p0 = c - ex - ey;
    float3 p1 = c - ex + ey;
    float3 p2 = c + ex + ey;
    float3 p3 = c + ex - ey;
    return ollin_ltc_rect(n, viewDir, worldPos, identity, p0, p1, p2, p3, twoSided);
}

// Anisotropic specular (`mat.anisotropy.x` nonzero, physically-based only): the base
// lobe stretched along a surface direction. One perceptual roughness splits into the
// two α-level roughnesses along tangent and bitangent (at = α(1+strength),
// ab = α(1−strength)); the distribution is the anisotropic GGX and the visibility the
// height-correlated anisotropic Smith form (each folds in the 1/(4·N·L·N·V)
// denominator like its isotropic sibling). The isotropic helpers above stay the
// strength-0 path (the gate keeps them bit-exact), so these run only when a material
// carries anisotropy. The area-light (LTC) lobes stay isotropic: the fitted tables
// have no anisotropic form, and the punctual + environment lobes carry the look.
// Written from the published techniques (README Techniques list).
static inline float ollin_pbr_D_GGX_Aniso(float ToH, float BoH, float NoH,
                                          float at, float ab) {
    float a2 = at * ab;
    float3 d = float3(ab * ToH, at * BoH, a2 * NoH);
    float d2 = max(dot(d, d), 1e-10);
    float b2 = a2 / d2;
    return a2 * b2 * b2 * (1.0 / 3.14159265);
}

static inline float ollin_pbr_V_SmithGGX_Aniso(float at, float ab,
                                               float ToV, float BoV,
                                               float ToL, float BoL,
                                               float NoV, float NoL) {
    float lambdaV = NoL * length(float3(at * ToV, ab * BoV, NoV));
    float lambdaL = NoV * length(float3(at * ToL, ab * BoL, NoL));
    return 0.5 / max(lambdaV + lambdaL, 1e-5);
}

// The tangent/bitangent frame the anisotropic lobe shears along. A pipeline that
// carries the real per-vertex basis passes it in (`vertexTangent.w` is the bitangent
// handedness, never 0 on a real basis); the rest leave the zero default and get a
// stable world-derived frame (the LTC fallback axis), which reads as a lathe finish
// on a rotational surface. The packed cos/sin (`mat.anisotropy.yz`) then spins the
// frame in the surface plane.
static inline void ollin_surface_frame(float3 n, float4 vertexTangent,
                                       float cr, float sr,
                                       thread float3 &t, thread float3 &b) {
    if (vertexTangent.w != 0.0) {
        // Orthonormalize against the shading normal (a map may have bent it away
        // from the frame the tangent was authored against).
        float3 raw = vertexTangent.xyz - n * dot(n, vertexTangent.xyz);
        float len = length(raw);
        t = (len > 1e-6) ? raw / len : ollin_ltc_any_tangent(n);
        b = cross(n, t) * ((len > 1e-6) ? sign(vertexTangent.w) : 1.0);
    } else {
        t = ollin_ltc_any_tangent(n);
        b = cross(n, t);
    }
    float3 t0 = t;
    t = t0 * cr + b * sr;
    b = b * cr - t0 * sr;
}
static inline void ollin_aniso_frame(float3 n, float4 vertexTangent,
                                     constant OllinMaterial &mat,
                                     thread float3 &t, thread float3 &b) {
    ollin_surface_frame(n, vertexTangent, mat.anisotropy.y, mat.anisotropy.z, t, b);
}

// MARK: - The hologram grating
//
// A diffraction grating ruled into the surface: fine parallel grooves that send
// each wavelength of a light off at its own angle, the rainbow beside the
// highlight on a hologram sticker or the back of a disc. The geometry is the
// grating equation in the form Stam's diffraction shader uses (credited in
// ATTRIBUTION.md): with L and V the unit directions toward the light and the
// eye and T the groove direction, order n of wavelength λ reflects where
// (L + V) · T = n λ / d, d the groove spacing. So the component u of the
// half-vector sum along the grooves picks, for each order, the one wavelength
// that arrives here, λ = d u / n, and the color is that wavelength's. A real
// grating is never perfectly regular, so each order is a lobe rather than a
// line: a Gaussian in wavelength whose width grows with the roughness, summed
// over the wavelength taps the lighting uniform carries (the same taps the
// spectral filters read) and weighed by the eye's response at each. The first
// three orders are summed, the second and third far fainter. The lobe is
// normalized so a narrow first order at the eye's brightest wavelength reads
// as full brightness, and the loop scales it by the share of a light a real
// embossed grating diffracts, so the metal under it still shows.
static inline float3 ollin_grating_color(float u, float spacingNm, float sigmaU,
                                         constant OllinLighting &light) {
    float tapStep = (light.spectralTaps[OLLIN_SPECTRAL_TAPS - 1].w - light.spectralTaps[0].w)
                  / float(OLLIN_SPECTRAL_TAPS - 1);
    float3 xyz = float3(0.0);
    for (int order = 1; order <= 3; order++) {
        float center = spacingNm * u / float(order);
        // Past the taps on either side the order contributes nothing here.
        if (center < 330.0 || center > 830.0) continue;
        // The lobe's width in nanometers, floored at the tap spacing so the sum
        // never falls between two taps.
        float width = max(sigmaU * spacingNm / float(order), 0.7 * tapStep);
        float3 sum = float3(0.0);
        float norm = 0.0;
        for (int i = 0; i < OLLIN_SPECTRAL_TAPS; i++) {
            float4 tap = light.spectralTaps[i];
            float z = (tap.w - center) / width;
            float w = exp(-z * z);
            sum += tap.xyz * w;
            norm += w;
        }
        // The orders past the first are far fainter on a real grating.
        float share = (order == 1) ? 1.0 : ((order == 2) ? 0.3 : 0.1);
        xyz += sum * (share / max(norm, 1e-6));
    }
    // The unit, packed by the CPU beside the matrix rows: the taps' white over
    // their brightest tap, so a narrow lobe at the eye's brightest wavelength
    // reads as full brightness through the taps' own inverse below.
    xyz *= light.spectralToRGB[0].w;
    float3x3 toRGB = float3x3(float3(light.spectralToRGB[0].x, light.spectralToRGB[1].x, light.spectralToRGB[2].x),
                              float3(light.spectralToRGB[0].y, light.spectralToRGB[1].y, light.spectralToRGB[2].y),
                              float3(light.spectralToRGB[0].z, light.spectralToRGB[1].z, light.spectralToRGB[2].z));
    return max(toRGB * xyz, 0.0);
}


// MARK: - Many lights: the reach window and the per-tile light grid
//
// Two halves of one idea. A punctual light in Ollin has no distance attenuation, so
// a lamp reaches the whole room; giving it a `reach` (packed in `position.w`) draws
// a bound around it, which is both what makes a wall of lamps read as lamps and what
// lets a cull decide that a lamp cannot matter here. Past `OLLIN_MAX_LIGHTS` the
// frame's whole light set moves into a device buffer and `ollin_light_cull` writes,
// per screen tile, the list of lights whose bound reaches into it. `OllinLightSet`
// is what the lit fragments then walk: with no tiling it is the inline `lights`
// array read straight through, instruction for instruction as before.

// The window inside a light's reach: exactly 1 at the source, a quarter of that at
// half the reach (which is about how light really thins with distance, without the
// singularity an inverse square has at the source), and exactly 0 at the reach and
// beyond. `reach <= 0` is unbounded and returns exactly 1.0, so a light without one
// multiplies through unchanged.
static inline float ollin_light_reach(float distance, float reach) {
    if (reach <= 0.0) return 1.0;
    float t = saturate(1.0 - distance / reach);
    return t * t;
}

// The bounding sphere the grid culls a light against, in world space. Returns false
// for a light that cannot be bounded (a directional one, or any light with no
// reach), which every tile therefore keeps.
static inline bool ollin_light_bounds(OllinLight L, thread float3 &center,
                                      thread float &radius) {
    float reach = L.position.w;
    if (L.kind == 0 || reach <= 0.0) return false;
    center = L.position.xyz;
    radius = reach;
    if (L.kind == 2) {
        // A spot reaches a spherical sector, not a ball: apex at the light, axis
        // along its travel direction, `reach` as the slant. Its smallest enclosing
        // sphere is the sector's cap alone once the half-angle passes 45 degrees,
        // and the apex-and-rim sphere below that.
        float c = L.cosOuter;
        if (c <= 0.0) {
            // A cone of a half-turn or wider: the whole ball is the tight answer.
        } else if (c >= 0.70710678) {
            float zc = reach / (2.0 * c);
            center = L.position.xyz + L.direction.xyz * zc;
            radius = zc;
        } else {
            float s = sqrt(max(0.0, 1.0 - c * c));
            center = L.position.xyz + L.direction.xyz * (reach * c);
            radius = reach * s;
        }
    } else if (L.kind == 3 || L.kind == 4) {
        radius = reach + max(L.axisA.w, L.axisB.w);   // the panel's own half-extent
    } else if (L.kind == 5) {
        radius = reach + L.axisA.w + L.axisB.w;       // half-length plus thickness
    }
    return true;
}

// The lights one fragment shades against. `tiled` false is the shipped path: walk
// `light.lights[0 ... count - 1]` with the index as written.
struct OllinLightSet {
    device const OllinLight *scene;    // the frame's whole set (tiled only)
    device const uint *indices;        // this tile's list (tiled only)
    int count;                         // lights this fragment shades against
    bool tiled;
};

// Resolve the set for a fragment at `pixel` (its `[[position]].xy`, in render-target
// pixels). `scale` divides that position when the caller shades at a reduced
// resolution, so a half-res pass lands on the same tile the full-res one would.
static inline OllinLightSet ollin_light_set(constant OllinLighting &light,
                                            device const OllinLight *scene,
                                            device const uint *tiles,
                                            float2 pixel, float scale = 1.0) {
    OllinLightSet set;
    set.scene = scene;
    set.indices = tiles;
    if (light.sceneLightCount <= 0) {
        set.count = light.lightCount;
        set.tiled = false;
        return set;
    }
    float2 uv = saturate(pixel * light.lightTileGrid.zw / max(scale, 1e-6));
    uint2 grid = uint2(light.lightTileGrid.xy);
    uint2 tile = min(uint2(uv * light.lightTileGrid.xy), max(grid, uint2(1)) - 1);
    uint slot = (tile.y * grid.x + tile.x) * uint(light.lightTileStride);
    set.count = int(tiles[slot]);
    set.indices = tiles + slot + 1;
    set.tiled = true;
    return set;
}

// The k-th light of the set, and its index in the frame's list (which is what the
// shadow-caster lookup matches against, tiled or not).
static inline int ollin_light_index(OllinLightSet set, int k) {
    return set.tiled ? int(set.indices[k]) : k;
}
static inline OllinLight ollin_light_at(OllinLightSet set, constant OllinLighting &light, int i) {
    // Two returns rather than one conditional: the two sides are a light in
    // `device` memory and a light in `constant` memory, and asking a ternary
    // to choose between them is ambiguous to a Metal compiler a version back,
    // which reads them as convertible to each other in both directions. It
    // fails where the library is compiled, so the whole renderer refuses to
    // start rather than one pass misdrawing. Each return converts to the
    // value on its own.
    if (set.tiled) { return set.scene[i]; }
    return light.lights[i];
}

// One thread per screen tile: keep every light whose bound reaches into this tile's
// frustum. The tile's six planes are row combinations of the view-projection (the
// left plane at NDC x0 is rowX - x0 * rowW, inside positive), which is the same
// Gribb-Hartmann extraction the mesh fields cull with, restricted to a sub-rect of
// the screen. The rect is grown by a pixel so that temporal jitter and multisample
// positions cannot land a fragment in a tile whose list was built without them.
kernel void ollin_light_cull(device const OllinLight *lights [[buffer(0)]],
                             device uint *tiles [[buffer(1)]],
                             constant OllinLightCullParams &p [[buffer(2)]],
                             uint2 tid [[thread_position_in_grid]]) {
    if (tid.x >= p.tilesX || tid.y >= p.tilesY) return;
    device uint *slot = tiles + (tid.y * p.tilesX + tid.x) * p.tileStride;
    uint capacity = p.tileStride - 1u;

    float px0 = float(tid.x * p.tileSize) - 1.0;
    float px1 = float((tid.x + 1u) * p.tileSize) + 1.0;
    float py0 = float(tid.y * p.tileSize) - 1.0;
    float py1 = float((tid.y + 1u) * p.tileSize) + 1.0;
    float x0 = 2.0 * px0 / p.renderSize.x - 1.0;
    float x1 = 2.0 * px1 / p.renderSize.x - 1.0;
    // Pixel y runs down the target and clip y runs up it, so the top edge is the
    // larger NDC value.
    float y1 = 1.0 - 2.0 * py0 / p.renderSize.y;
    float y0 = 1.0 - 2.0 * py1 / p.renderSize.y;

    float4 planes[6] = {
        p.rowX - x0 * p.rowW,   // left
        x1 * p.rowW - p.rowX,   // right
        p.rowY - y0 * p.rowW,   // bottom
        y1 * p.rowW - p.rowY,   // top
        p.rowW - p.rowZ,        // near (clip z runs from w there to 0 at the far plane)
        p.rowZ                  // far
    };
    for (uint i = 0; i < 6u; i++) {
        float n = length(planes[i].xyz);
        if (n > 0.0) planes[i] /= n;
    }

    uint n = 0u;
    for (uint i = 0u; i < p.lightCount && n < capacity; i++) {
        bool keep = true;
        float3 center = float3(0.0);
        float radius = 0.0;
        if (p.culls != 0u && ollin_light_bounds(lights[i], center, radius)) {
            for (uint f = 0u; f < 6u; f++) {
                if (dot(planes[f].xyz, center) + planes[f].w < -radius) { keep = false; break; }
            }
        }
        if (keep) { slot[1u + n] = i; n++; }
    }
    slot[0] = n;
}

// One light's contribution to the fake-subsurface bleed. Two terms: light coming
// through from behind (the view-against-light lobe, bent toward the normal so the
// glow spreads across the form instead of pinching to a point), plus a small
// always-on floor so a lit translucent body still reads translucent when every
// light is in front; jade and wax read by that floor under an ordinary rig.
// Both are weighted thinner-at-the-silhouette, standing in for a thickness map
// on the closed forms the mesh path draws.
static inline float ollin_sss_translucency(float3 viewDir, float3 toLight, float3 n) {
    float3 bent = normalize(toLight + n * 0.35);
    float through = pow(max(dot(viewDir, -bent), 0.0), 3.0);
    float thin = 1.0 - max(dot(n, viewDir), 0.0);
    float thickness = 0.35 + 0.65 * thin;
    return (through + 0.22) * thickness;
}

// The lit color for a mesh fragment given its linear diffuse `base`, opacity `alpha`,
// surface `normal`, `worldPos`, and the per-batch `mat` finish. It composes a base
// shading model (standard Lambert / toon cel / Gooch warm–cool / physically-based) with
// the layered finishes — Blinn-Phong specular, fake subsurface scattering, a Fresnel-
// driven iridescent sheen, and a Fresnel rim glow — each inert at its zero value, so a
// default material shades exactly like the plain Lambert path. Shading model 3 swaps the
// diffuse+specular term for a Cook-Torrance microfacet BRDF (metallic-roughness); the
// `fill` is its albedo. The one shadow-casting light (`light.shadowLight`, -1 when off)
// is dimmed where the receiver is occluded. Shared by the solid and textured mesh
// fragments so they stay in step; with `enabled == 0` it returns the surface flat (the
// unlit look).
static inline float4 meshLitColor(float3 base, float alpha, float3 normal,
                                  float3 worldPos, constant OllinMaterial &mat,
                                  constant OllinLighting &light,
                                  // The lights this fragment shades against: the frame's
                                  // inline set read straight through, or, past
                                  // OLLIN_MAX_LIGHTS, this pixel's own tile of the light
                                  // grid (`ollin_light_set`).
                                  OllinLightSet set,
                                  depth2d_array<float> shadowMap, sampler shadowSamp,
                                  texturecube_array<float> shadowCube, sampler shadowCubeSamp,
                                  // The two LTC lookup tables (fragment textures 8/9),
                                  // read only by the area light kinds.
                                  texture2d<float> ltcMat, texture2d<float> ltcAmp,
                                  // The light-shaping arrays (fragment textures 10/11):
                                  // baked IES profiles + cookie images, read only when
                                  // the frame's gates are up (stand-ins otherwise).
                                  texture2d_array<float> iesProfiles,
                                  texture2d_array<float> cookies,
                                  // The sheen directional-albedo LUT (fragment texture 12),
                                  // read only by a physically-based material with sheen.
                                  texture2d<float> sheenLUT,
                                  // The split-sum BRDF LUT (fragment texture 6), read only
                                  // by a physically-based material to price the energy its
                                  // single-scatter specular lobe drops (`ollin_pbr_ess`).
                                  texture2d<float> iblBRDF
#if OLLIN_RT_SHADOWS
                                  , float4 rtShadow
#endif
                                  // A marched SDF field passes its own self-shadow factors
                                  // (0…1, one per caster slot) here since it isn't in the
                                  // shadow maps; a mesh passes -1 to sample the maps as usual
                                  // (byte-identical). Slot 0 is what tells the two apart.
                                  , float4 fieldShadow
                                  // A mesh receiver also folds in its occlusion by the marched
                                  // SDF fields under a point/RT caster (1.0 = lit / none, the
                                  // byte-identical default; the raymarch caller leaves it 1.0).
                                  , float4 meshFieldShadow = float4(1.0)
                                  // World-units thickness for the scattering transmittance on a
                                  // ray-traced point caster, one per slot, traced by the
                                  // solid/textured fragments (`meshRTThicknessAll`); every other
                                  // carrier leaves the default (a slot is unread unless that
                                  // caster's kind is 2).
                                  , float4 rtThickness = float4(0.0)
                                  // The per-vertex tangent basis (xyz + bitangent
                                  // handedness w) from a pipeline that carries one;
                                  // the zero default derives a stable world frame.
                                  // Read only when the material carries anisotropy.
                                  , float4 tangent = float4(0.0)
                                  // This pixel's normal-distribution filter kernel (α²
                                  // units, `ollin_ndf_filter_kernel`), which widens the
                                  // microfacet roughness by the spread of shading normals
                                  // the pixel covers. The 0 every other carrier passes
                                  // leaves each roughness read below exactly as it was.
                                  , float roughKernel = 0.0
                                  ) {
    float3 n = normalize(normal);
    if (light.enabled == 0) {
        return float4(base, alpha);
    }
    float3 viewDir = normalize(light.cameraPosition.xyz - worldPos);
    float specStrength = mat.specular;
    float specularSharpness = max(mat.specularSharpness, 1.0);
    int model = mat.shadingModel;            // 0 standard, 1 toon, 2 Gooch
    float bands = max(mat.toonBands, 1.0);
    bool wantsSSS = mat.subsurfaceColor.a > 0.0;
    // Real-scattering translucency: the material asked for the diffusion
    // (`Material.scattering`) and the frame has a caster whose depth can say how
    // thick the body is. Field carriers pass their own `fieldShadow` and keep
    // plain shading, so the term is mesh-only like the blur; at strength 0 or with
    // no caster the branch is never taken, byte-identical.
    bool transmits = mat.scatterStrength > 0.0 && mat.scatter.w > 0.0
                  && light.shadowLight >= 0 && fieldShadow.x < 0.0;
    // Transmission swaps the physically-based diffuse body for the transmitted lobe the
    // IBL ambient adds, so the direct lights' diffuse scales down with it. Only when an
    // environment supplies that lobe: with no IBL, transmission is inert (the surface
    // shades as the plain dielectric it would otherwise be), and at transmission 0 the
    // factor is exactly 1 (byte-identical).
    float diffKeep = (model == 3 && light.iblEnabled != 0)
                   ? (1.0 - mat.transmission * (1.0 - mat.metallic)) : 1.0;
    // Thin-film interference, resolved once per pixel: what the film does depends on
    // the view angle alone, so the light loop only ever mixes it into a term it
    // already has. Strength 0 never reaches the model, so a film-less material stays
    // on its exact old arithmetic.
    float interference = (model == 3) ? mat.thinFilm : 0.0;
    float filmNoV = (interference > 0.0) ? saturate(dot(n, viewDir)) : 0.0;
    // The layered physically-based lobes, resolved once per pixel: the coat intensity
    // and roughness, and the sheen's directional albedo E (from the baked LUT), which
    // both scales the base down and sets the sheen's own strength. Zero coat and zero
    // sheen skip every new term, so existing materials shade byte-identically.
    float coat = (model == 3) ? mat.clearcoat : 0.0;
    float coatRough = ollin_ndf_filtered(clamp((float)mat.clearcoatRoughness, 0.045, 1.0),
                                         roughKernel);
    float3 sheenTint = mat.sheenColor.rgb;
    bool hasSheen = (model == 3) && (sheenTint.x + sheenTint.y + sheenTint.z > 0.0);
    float sheenRough = 1.0, sheenE = 0.0, sheenScale = 1.0;
    if (hasSheen) {
        constexpr sampler sheenSamp(filter::linear, address::clamp_to_edge);
        sheenRough = clamp((float)mat.sheenColor.w, 0.045, 1.0);
        float sheenNoV = saturate(dot(n, viewDir));
        sheenE = sheenLUT.sample(sheenSamp, float2(sheenNoV, sheenRough)).r;
        sheenScale = 1.0 - max(sheenTint.x, max(sheenTint.y, sheenTint.z)) * sheenE;
    }
    // Anisotropic base lobe: the frame and the view's projections onto it, resolved
    // once per pixel. Strength 0 takes none of this (the loop keeps the isotropic
    // helpers on their exact old arithmetic, so existing materials shade
    // byte-identically).
    float aniso = (model == 3) ? mat.anisotropy.x : 0.0;
    float3 anisoT = float3(0.0), anisoB = float3(0.0);
    float anisoToV = 0.0, anisoBoV = 0.0;
    if (aniso != 0.0) {
        ollin_aniso_frame(n, tangent, mat, anisoT, anisoB);
        anisoToV = dot(anisoT, viewDir);
        anisoBoV = dot(anisoB, viewDir);
    }
    // The hologram grating: its groove direction in the surface frame and the lobe
    // width the roughness gives it, resolved once per pixel. Strength 0 takes none
    // of this (the gate the light loop reads), so every grating-less material
    // shades byte-identically.
    float grating = (model == 3) ? mat.grating.x : 0.0;
    float3 gratingT = float3(0.0);
    float gratingSigma = 0.0;
    if (grating > 0.0) {
        float3 gratingB;
        ollin_surface_frame(n, tangent, mat.grating.z, mat.grating.w, gratingT, gratingB);
        float r = clamp((float)mat.roughness, 0.045, 1.0);
        gratingSigma = 0.02 + 0.25 * r * r;
    }

    // Gooch sets its own diffuse tone below; the others start from the flat ambient term.
    // A physically-based metal has no diffuse, so its flat ambient is killed by metalness
    // (its environment reflection is the IBL specular term, added once an environment is set).
    float3 lit;
    if (model == 2)      lit = float3(0.0);
    else if (model == 3) lit = (light.iblEnabled != 0)
                             ? float3(0.0)   // the IBL ambient is added by the mesh fragment
                             : light.ambient.rgb * base * (1.0 - mat.metallic);
    else                 lit = light.ambient.rgb * base;
    float3 incoming = light.ambient.rgb;     // light reaching the surface (drives the sheen)
    float3 sssAccum = float3(0.0);           // accumulated back-translucency
    float3 keyToLight = float3(0.0, 1.0, 0.0);   // the primary light dir (Gooch tone axis)
    bool haveKey = false;

    for (int k = 0; k < set.count; k++) {
        int i = ollin_light_index(set, k);
        OllinLight L = ollin_light_at(set, light, i);

        // Outside its own reach a light contributes nothing at all: the per-pixel
        // complement of what the grid does per tile, and what keeps a wall of lamps
        // a wall of lamps rather than one flat wash. A light with no reach packs a
        // zero here, never enters the branch, and leaves every value below as it was.
        if (L.position.w > 0.0) {
            float within = ollin_light_reach(length(L.position.xyz - worldPos), L.position.w);
            if (within <= 0.0) continue;
            L.color.rgb *= within;
            L.specular.rgb *= within;
        }

        // Which caster this light is, if any. The slot index is also the layer of the
        // shadow-map array this caster rendered into, and slot 0 is the primary caster.
        // A marched field is in no map, so a field carrier reads the factor it marched
        // for this same slot instead.
        int cs = -1;
        for (int c = 0; c < light.shadowCasterCount; c++) {
            if (light.shadowCasters[c].lightIndex == i) { cs = c; break; }
        }

        // Area kinds (rect / disk / tube) shade through the LTC integrals and skip the
        // whole punctual path below, so a frame with no area light is byte-identical.
        // Gated on the tables being bound (`ltcEnabled`; the loader logs a failure once).
        if (L.kind >= 3) {
            if (light.ltcEnabled == 0) continue;
            float3 toCenter = normalize(L.position.xyz - worldPos);
            if (!haveKey) { keyToLight = toCenter; haveKey = true; }

            // Dim the casting panel where the receiver is occluded, mirroring the
            // punctual casters below: the traced path samples the panel's own surface
            // (shadowKind 2); the 2D path reads the spot-style map from the panel's
            // center through PCSS with the penumbra sized by the panel's extent.
            // Ambient stays; only this light's integrals dim.
            float atten = 1.0;
            if (cs >= 0) {
                constant OllinShadowCaster &sc = light.shadowCasters[cs];
                float lit01;
                if (fieldShadow.x >= 0.0) {
                    lit01 = fieldShadow[cs];   // a marched field self-shadows (it isn't in the maps)
                } else {
#if OLLIN_RT_SHADOWS
                    if (sc.kind == 2) lit01 = rtShadow[cs];
                    else
#endif
                    lit01 = (sc.depthA > 0.0)
                        ? shadowFactorPCSS(worldPos, n, toCenter, sc.lightViewProjection,
                                           sc.texelWorld, sc.depthA,
                                           sc.depthB, sc.samples,
                                           shadowMap, (uint)cs, shadowSamp, shadowCubeSamp)
                        : shadowFactor(worldPos, n, toCenter, sc.lightViewProjection,
                                       sc.texelWorld, shadowMap, (uint)cs, shadowSamp);
                    // The marched fields and the contact march occlude this caster (a 2D
                    // caster reads the fields out of its own map layer instead, so its
                    // field channel stays lit).
                    lit01 *= meshFieldShadow[cs];
                }
                atten = mix(1.0, lit01, sc.strength);
            }

            // The LUT texel for this surface: the physically-based model brings its own
            // perceptual roughness; the Blinn-Phong models map their exponent onto the
            // equivalent GGX lobe width (alpha = sqrt(2/(specularSharpness + 2)), so perceptual
            // roughness is its square root).
            float rough = (model == 3)
                        ? ollin_ndf_filtered(clamp((float)mat.roughness, 0.045, 1.0), roughKernel)
                        : clamp(sqrt(sqrt(2.0 / (specularSharpness + 2.0))), 0.045, 1.0);
            float NoV = saturate(dot(n, viewDir));
            float2 ltcUV = ollin_ltc_uv(rough, NoV);
            float4 lt1 = ltcMat.sample(ollinLTCSampler, ltcUV);
            float4 lt2 = ltcAmp.sample(ollinLTCSampler, ltcUV);
            float3x3 Minv = float3x3(float3(lt1.x, 0.0, lt1.y),
                                     float3(0.0,  1.0, 0.0),
                                     float3(lt1.z, 0.0, lt1.w));

            float diffI = 0.0, specI = 0.0;
            ollin_ltc_light(L, n, viewDir, worldPos, Minv, ltcAmp, diffI, specI);
            // The shadow scales both integrals (and `incoming` below picks it up), so
            // every shading model's area term dims consistently; 1.0 with no caster.
            diffI *= atten;
            specI *= atten;

            if (model == 1) {
                // Toon: cel bands on the area diffuse; the highlight stays smooth (a
                // soft light's stretched blob has no hard cel edge to snap to).
                float d = ceil(saturate(diffI) * bands) / bands;
                lit += L.color.rgb * base * d + L.specular.rgb * (specI * lt2.x * specStrength);
            } else if (model == 2) {
                // Gooch: the tone comes from the key axis after the loop; the light
                // still adds its highlight, like the punctual path.
                lit += L.specular.rgb * (specI * lt2.x * specStrength);
            } else if (model == 3) {
                // Physically based: the fitted norm + Fresnel split reconstructs the
                // GGX response (F0 blends the two channels); diffuse is the exact
                // Lambert integral over the shape, with the usual metallic kill. Both
                // are scaled by the light's diffuse color, like the punctual microfacet path.
                float3 F0 = mix(float3(mat.f0), base, mat.metallic);
                if (coat > 0.0) F0 = mix(F0, ollin_pbr_coat_f0(F0), coat);
                if (interference > 0.0) {
                    F0 = ollin_pbr_film_f0(F0, filmNoV, interference,
                                           mat.thinFilmThickness, mat.thinFilmIor);
                }
                float3 spec = (F0 * lt2.x + (float3(1.0) - F0) * lt2.y) * specI
                            * ollin_pbr_energy_comp(F0, ollin_pbr_ess(iblBRDF, NoV, rough));
                // The body keeps what the lobe does not reflect toward the eye.
                float3 diff = base * (float3(1.0) - ollin_pbr_lobe_albedo(iblBRDF, F0, NoV, rough))
                            * ((1.0 - mat.metallic) * diffI * diffKeep);
                float3 term = diff + spec;
                // Sheen under a panel: the lobe is broad, so its response is its
                // directional albedo times the panel's exact cosine integral.
                if (hasSheen) term = term * sheenScale + sheenTint * (sheenE * diffI);
                if (coat > 0.0) {
                    // The coat runs its own LTC fetch at the coat roughness (a second,
                    // narrower lobe over the same panel); its norm + average-Fresnel
                    // split carries the film's fixed 0.04 reflectance, and the base
                    // dims by the coat's view Fresnel like the punctual path.
                    float2 uvC = ollin_ltc_uv(coatRough, NoV);
                    float4 c1 = ltcMat.sample(ollinLTCSampler, uvC);
                    float4 c2 = ltcAmp.sample(ollinLTCSampler, uvC);
                    float3x3 MinvC = float3x3(float3(c1.x, 0.0, c1.y),
                                              float3(0.0, 1.0, 0.0),
                                              float3(c1.z, 0.0, c1.w));
                    float diffC = 0.0, specC = 0.0;
                    ollin_ltc_light(L, n, viewDir, worldPos, MinvC, ltcAmp, diffC, specC);
                    float Fc = (0.04 + 0.96 * pow(1.0 - NoV, 5.0)) * coat;
                    term = term * (1.0 - Fc)
                         + float3((0.04 * c2.x + 0.96 * c2.y) * (specC * atten) * coat);
                }
                lit += term * L.color.rgb;
            } else {
                // Standard: Lambert diffuse through the exact integral; the highlight
                // takes the norm channel scaled by the material's specular strength
                // (inert at 0, the finish rule) in the light's specular tint.
                lit += L.color.rgb * base * diffI + L.specular.rgb * (specI * lt2.x * specStrength);
            }
            incoming += L.color.rgb * diffI;

            // Subsurface: what the panel pours onto the *back* face, seen through the
            // body. The flipped-normal integral is the area analogue of the punctual
            // wrap term and carries the panel's real falloff with it.
            if (wantsSSS) {
                float back = pow(max(dot(viewDir, -toCenter), 0.0), 3.0);
                float diffBack = 0.0, specBack = 0.0;
                ollin_ltc_light(L, n, viewDir, worldPos, Minv, ltcAmp, diffBack, specBack, true);
                sssAccum += atten * L.color.rgb * (back * diffBack);
            }
            continue;
        }

        float3 toLight;     // unit vector from the surface toward the light
        float atten = 1.0;
        if (L.kind == 0) {
            toLight = L.direction.xyz;            // directional: already the dir to the light
        } else {
            toLight = normalize(L.position.xyz - worldPos);
            if (L.kind == 2) {
                // Spot: gate by the cone. The axis is the light's travel direction,
                // so the direction from the light to this surface is -toLight; its
                // cosine against the axis fades over the inner→outer penumbra.
                float cosA = dot(-toLight, L.direction.xyz);
                atten = smoothstep(L.cosOuter, L.cosInner, cosA);
            }
            // Light shaping: an IES profile scales this light's intensity by the
            // emission angle, a spot cookie tints it by the projected image texel
            // (both on the local copy, so every shading model below picks it up).
            // Gated per frame; a featureless frame never enters.
            if (light.iesEnabled != 0 || light.cookieEnabled != 0) {
                ollin_apply_light_shaping(L, light, toLight, worldPos, iesProfiles, cookies);
            }
        }
        // Transmittance: the light this caster pours onto the body's far side, seen
        // through it (the translucency half of `Material.scattering`; the shadow-map
        // technique, see ATTRIBUTION.md). Only a casting light can say how thick the
        // body is here, so only a caster transmits, each reading its own map layer,
        // its own cube, or its own traced thickness. The term sits *before* the shadow
        // dim on purpose: a backlit surface stands in its own body's shadow, and
        // dimming by that factor would erase exactly the light being transported.
        // It uses the shaped/tinted local light copy and the cone attenuation, and
        // lands ahead of the screen-space blur, which diffuses it together with the
        // reflectance (the published treatment). The reversed-normal irradiance
        // keeps it off lit faces (no double count with the diffuse), its 0.3 wrap
        // easing the handoff across the terminator.
        if (transmits && cs >= 0) {
            constant OllinShadowCaster &tc = light.shadowCasters[cs];
            float t = -1.0;   // world-units thickness; < 0 = no estimate, term skips
            bool haveT = false;
            float3 T = float3(0.0);
#if OLLIN_RT_SHADOWS
            if (tc.kind == 2) t = rtThickness[cs];
            else
#endif
            if (tc.kind == 1)
                t = transmitThicknessCube(worldPos, n, L.position.xyz, tc.depthA,
                                          tc.texelWorld, shadowCube, (uint)tc.cubeIndex,
                                          shadowCubeSamp);
            else if (tc.linearize.x != 0.0)
                // The 2D map gathers the transmittance over the diffusion's entry
                // footprint (banding treatment; the cube/ray paths keep the single
                // thickness read below).
                haveT = transmitGather2D(worldPos, n, tc.lightViewProjection,
                                         tc.texelWorld, tc.linearize,
                                         mat.scatter, shadowMap, (uint)cs,
                                         shadowCubeSamp, T);
            if (t >= 0.0) {
                // World thickness → profile units: the diffusion kernel spans ±3
                // units over the scattering radius, so both halves share one ruler.
                T = ollin_sss_transmit(t * 3.0 / mat.scatter.w, mat.scatter.xyz);
                haveT = true;
            }
            if (haveT) {
                float E = max(0.3 + dot(-n, toLight), 0.0);
                float kill = (model == 3) ? (1.0 - mat.metallic) * diffKeep : 1.0;
                lit += T * L.color.rgb * base * (E * mat.scatterStrength * atten * kill);
            }
        }
        // Dim only the casting light where this surface is in shadow (ambient stays).
        // A directional/spot caster samples the 2D map; a point caster the cube.
        if (cs >= 0) {
            constant OllinShadowCaster &sc = light.shadowCasters[cs];
            float lit01;
            if (fieldShadow.x >= 0.0) {
                lit01 = fieldShadow[cs];   // a marched field self-shadows (it isn't in the maps)
            } else {
#if OLLIN_RT_SHADOWS
                // kind 2 = ray-traced point caster (computed in the fragment).
                if (sc.kind == 2) lit01 = rtShadow[cs];
                else
#endif
                lit01 = (sc.kind == 1)
                    ? shadowFactorCube(worldPos, n, L.position.xyz, sc.depthA,
                                       sc.texelWorld, shadowCube, (uint)sc.cubeIndex,
                                       shadowCubeSamp)
                    // depthA > 0 = a soft (PCSS) directional/spot caster; 0 = the legacy
                    // hard 3x3 (so `shadowSoftness(0)` is byte-identical to before).
                    : (sc.depthA > 0.0)
                        ? shadowFactorPCSS(worldPos, n, toLight, sc.lightViewProjection,
                                           sc.texelWorld, sc.depthA,
                                           sc.depthB, sc.samples,
                                           shadowMap, (uint)cs, shadowSamp, shadowCubeSamp)
                        : shadowFactor(worldPos, n, toLight, sc.lightViewProjection,
                                       sc.texelWorld, shadowMap, (uint)cs, shadowSamp);
                // The marched fields and the contact march occlude this caster (a 2D caster
                // reads the fields out of its own map layer, so its field channel stays lit).
                lit01 *= meshFieldShadow[cs];
            }
            atten *= mix(1.0, lit01, sc.strength);
        }
        if (!haveKey) { keyToLight = toLight; haveKey = true; }

        // Diffuse N·L, softened by a wrap term (softness 0 = plain max(N·L, 0), so the
        // shading is byte-identical; higher wraps the light a little past the terminator).
        float raw = dot(n, toLight);
        float ndl = max((raw + L.softness) / (1.0 + L.softness), 0.0);
        float3 h = normalize(toLight + viewDir);
        float specRaw = (ndl > 0.0) ? pow(max(dot(n, h), 0.0), specularSharpness) : 0.0;
        // The highlight takes the light's own specular tint (defaults to its diffuse
        // color, so a single-color light is unchanged).
        float3 specCol = L.specular.rgb * (specRaw * specStrength);

        if (model == 1) {
            // Toon: hard cel bands on the diffuse, the specular snapped to a blob.
            float d = ceil(ndl * bands) / bands;
            float spec = (specRaw > 0.5) ? specStrength : 0.0;
            lit += atten * (L.color.rgb * base * d + L.specular.rgb * spec);
        } else if (model == 2) {
            // Gooch tone is set after the loop; each light still adds a highlight.
            lit += atten * specCol;
        } else if (model == 3) {
            // Physically-based: Cook-Torrance microfacet specular + Lambert diffuse, the
            // (1−metallic) diffuse-kill folded once into kD. `base` is the albedo, the
            // light's `color` the (intensity-premultiplied, linear) radiance.
            float NoL = max(raw, 0.0);
            if (NoL > 0.0) {
                float rough = ollin_ndf_filtered(clamp((float)mat.roughness, 0.045, 1.0),
                                                 roughKernel);
                float NoV = max(dot(n, viewDir), 1e-4);
                float NoH = max(dot(n, h), 0.0);
                float VoH = max(dot(viewDir, h), 0.0);
                float3 F0 = mix(float3(mat.f0), base, mat.metallic);
                // Under a coat the base's reflectance re-derives for the film interface.
                if (coat > 0.0) F0 = mix(F0, ollin_pbr_coat_f0(F0), coat);
                float D, Vis;
                if (aniso != 0.0) {
                    // One perceptual roughness split into the two α (the Kulla form).
                    float a = rough * rough;
                    float at = max(a * (1.0 + aniso), 1e-3);
                    float ab = max(a * (1.0 - aniso), 1e-3);
                    float ToH = dot(anisoT, h), BoH = dot(anisoB, h);
                    float ToL = dot(anisoT, toLight), BoL = dot(anisoB, toLight);
                    D   = ollin_pbr_D_GGX_Aniso(ToH, BoH, NoH, at, ab);
                    Vis = ollin_pbr_V_SmithGGX_Aniso(at, ab, anisoToV, anisoBoV,
                                                     ToL, BoL, NoV, NoL);
                } else {
                    D   = ollin_pbr_D_GGX(NoH, rough);
                    Vis = ollin_pbr_V_SmithGGX(NoV, NoL, rough);
                }
                float3 F   = ollin_pbr_F_Schlick(VoH, F0);
                if (interference > 0.0) {
                    F = ollin_pbr_film_F(F, F0, filmNoV, interference,
                                         mat.thinFilmThickness, mat.thinFilmIor);
                }
                float3 spec = D * Vis * F
                            * ollin_pbr_energy_comp(F0, ollin_pbr_ess(iblBRDF, NoV, rough));
                // The body keeps what the lobe does not reflect toward the eye, the share
                // the image-based ambient leaves it too (a film reflects in its own colors).
                float3 F0e = (interference > 0.0)
                    ? ollin_pbr_film_f0(F0, filmNoV, interference,
                                        mat.thinFilmThickness, mat.thinFilmIor)
                    : F0;
                float3 kD   = (float3(1.0) - ollin_pbr_lobe_albedo(iblBRDF, F0e, NoV, rough))
                            * (1.0 - mat.metallic);
                float3 diff = kD * base * (diffKeep / 3.14159265);
                float3 term = diff + spec;
                // Layering order: sheen over the base (the base scaled by 1 - max(tint)·E
                // to conserve energy), then the coat over both, dimming them by its own
                // Fresnel while adding the film's polished highlight.
                if (hasSheen) {
                    term = term * sheenScale
                         + sheenTint * (ollin_pbr_D_Charlie(NoH, sheenRough)
                                        * ollin_pbr_V_Neubelt(NoV, NoL));
                }
                if (coat > 0.0) {
                    float Fc = (0.04 + 0.96 * pow(1.0 - VoH, 5.0)) * coat;
                    term = term * (1.0 - Fc)
                         + ollin_pbr_D_GGX(NoH, coatRough) * ollin_pbr_V_Kelemen(VoH) * Fc;
                }
                lit += term * L.color.rgb * (atten * NoL);
                if (grating > 0.0) {
                    // The grating's rainbow: the half-vector sum's component along the
                    // grooves picks the wavelength each order sends this way, reflected
                    // by the surface's own Fresnel and faded in at the terminator.
                    float u = abs(dot(toLight + viewDir, gratingT));
                    float3 rainbow = ollin_grating_color(u, mat.grating.y, gratingSigma, light);
                    lit += rainbow * F * L.color.rgb
                         * (0.5 * grating * atten * smoothstep(0.0, 0.15, NoL));
                }
            }
        } else {
            // Standard Lambert diffuse + Blinn-Phong specular.
            lit += atten * (L.color.rgb * base * ndl + specCol);
        }
        incoming += atten * L.color.rgb * ndl;

        // Subsurface: the translucent bleed (through-light plus its ambient floor).
        if (wantsSSS) {
            sssAccum += atten * L.color.rgb * ollin_sss_translucency(viewDir, toLight, n);
        }
    }

    // Gooch warm–cool tone from the key light (replaces the ambient + Lambert diffuse).
    // The raw signed dot sends back faces to the cool tone, the lit side to the warm one.
    if (model == 2) {
        float t = dot(n, keyToLight) * 0.5 + 0.5;
        lit += mix(mat.goochCool.rgb, mat.goochWarm.rgb, t) * base;
    }

    // Subsurface glow: a soft translucent bleed in the tint, modulated by the body color.
    if (wantsSSS) {
        lit += mat.subsurfaceColor.a * mat.subsurfaceColor.rgb * base * sssAccum;
    }

    // Iridescent sheen (thin-film-style): a view-angle rainbow that strengthens toward
    // grazing angles, the hue cycling through a cosine palette. It's a reflected-
    // light effect, so it's scaled by the light reaching the surface (with a faint floor
    // so it still reads in shadow), not pure emission. Inert when strength is 0.
    if (mat.iridescence > 0.0) {
        float fres = pow(1.0 - clamp(dot(n, viewDir), 0.0, 1.0), 3.0);
        float irrad = dot(incoming, float3(0.299, 0.587, 0.114));
        if (mat.iridescenceFlow > 0.0) {
            // Soap-film mode: the sheen's color comes from a *film thickness*, the way
            // a real bubble's does, so the marbling falls out of the physics instead
            // of a hue wheel. The thickness field is (a) drainage, gravity stacking
            // the film toward the bottom of the surface (the local "down" read off
            // the normal's y), quadratic so the interference contours crowd into
            // fine bands near the bottom while the upper body stays broad, plus
            // (b) a domain-warped *fractal* drifting swirl in scene-scaled cells:
            // a fbm field displaced by a vector of two more fbm reads (the classic
            // marble warp), so the contours shear into layered wisps across several
            // scales instead of smooth single-octave blobs, advected by the
            // material's own phase clock (no hidden time: exports reproduce).
            // The color is the reflected two-beam interference evaluated per RGB
            // wavelength (rates lambdaR/lambda for ~685/564/472 nm): zero thickness
            // goes dark (the black film of a bubble about to pop), the first orders
            // give the straw/magenta/cyan Newton series, and a broadband coherence
            // rolloff washes thick film toward pale, which is what a real film
            // under white light does. `iridescenceScale` sets how many orders the
            // field spans; `iridescenceFlow` the swirl's share of the thickness.
            float cell = mat.flowDrift.w;
            float3 q = worldPos / cell + mat.flowDrift.xyz;
            float t = mat.iridescencePhase;
            float3 d1 = float3(0.12 * t, -0.30 * t, 0.0);
            float3 d2 = float3(-0.22 * t, -0.50 * t, 0.09 * t);
            // The swirl repeats every 1,280 cells, which its drift is started over by:
            // 1.2 and 2.3 times that are whole periods of the noise.
            float wa = ollin_tiled_fbm(q * 1.2 + d1, 128.0) * 2.0 - 1.0;
            float wb = ollin_tiled_fbm(q * 1.2 + d1 + float3(4.7, 9.1, 2.3), 128.0) * 2.0 - 1.0;
            float wm = ollin_tiled_fbm(q * 2.3 + d2 + float3(wa, wb, 0.5 * (wa - wb)) * 3.2, 128.0) * 2.0 - 1.0;
            float head = 0.5 - 0.5 * clamp(n.y, -1.0, 1.0);      // 0 top ... 1 bottom
            float d = mat.iridescenceScale
                    * max(0.18 + 1.1 * head * head
                              + mat.iridescenceFlow * (0.35 * wa + 0.55 * wm), 0.0);
            float3 rate = float3(1.0, 1.2146, 1.4513);           // lambdaR / lambda(R,G,B)
            float3 wave = 0.5 - 0.5 * cos(6.2831853 * d * rate);
            float coh = exp(-0.18 * d);
            float3 filmC = mix(float3(0.5), wave, coh);
            float body = mix(0.35, 1.0, fres);
            lit += mat.iridescence * body * filmC * (0.15 + 0.85 * irrad);
        } else {
            // The plain finish: a view-angle rim sheen through a cosine palette.
            float phase = fres * mat.iridescenceScale;
            float3 rainbow = 0.5 + 0.5 * cos(6.2831853 * (phase + float3(0.0, 0.3333, 0.6667)));
            lit += mat.iridescence * fres * rainbow * (0.15 + 0.85 * irrad);
        }
    }

    // Sparkle (metallic flake): the surface is peppered with tiny mirror flakes, one
    // per world-space hash cell, each tilted off the surface normal by its cell's
    // random vector. A flake lights up when its tilted normal happens to face the
    // viewer (a sharp power of that alignment), so flecks flash in and out as the
    // view, object, or light moves. Cells are sized from the camera's framing
    // (`sceneScale`, the eye-to-target distance), so the default flake size reads
    // alike at any scene scale. A reflected-light effect like the sheen above,
    // scaled by the light reaching the surface with a faint floor so it still reads
    // in shadow. Inert when strength is 0.
    if (mat.sparkleColor.a > 0.0) {
        float cell = mat.sparkleCells.w;
        float3 q = worldPos / cell + mat.sparklePart.xyz;
        float3 rnd = hash33(ollin_wrapped_cell(floor(q) + mat.sparkleCells.xyz, 1048576.0));
        // Round each flake: fade by the distance from its cell's center, so a chip
        // reads as a paillette instead of a cube-cut square (cells the surface
        // slices far from center lose their flake, which varies the sizes). The
        // edge band narrows as flakes grow: a dust-sized flake wants a soft edge
        // (its whole width is a few pixels), a sequin-sized one a crisp rim.
        float soft = max(0.05, 0.26 / mat.sparkleSize);
        float mask = smoothstep(0.5, 0.5 - soft, length(fract(q) - 0.5));
        float3 flakeN = normalize(n + (rnd * 2.0 - 1.0) * 0.7);
        float align = clamp(dot(flakeN, viewDir), 0.0, 1.0);
        // Two lobes: the sharp flash of a flake facing the viewer, plus a faint wide
        // sheen so the off-flash flakes still read as a field of dim mirrors.
        float flash = pow(align, mat.sparkleSharpness) + 0.18 * pow(align, mat.sparkleSharpness * 0.12);
        float irrad = dot(incoming, float3(0.299, 0.587, 0.114));
        lit += mat.sparkleColor.a * 1.6 * flash * mask * mat.sparkleColor.rgb * (0.15 + 0.85 * irrad);
    }

    // Rim (Fresnel edge) glow: a bright halo at grazing angles in the rim color.
    if (mat.rimColor.a > 0.0) {
        float rim = pow(1.0 - clamp(dot(n, viewDir), 0.0, 1.0), mat.rimSharpness);
        lit += mat.rimColor.a * rim * mat.rimColor.rgb;
    }

    return float4(lit, alpha);
}

// The surface-mapped twin of `meshLitColor`, for the PBR-map pipeline: identical
// except that the base layer's metallic/roughness arrive as the per-pixel values
// the maps resolved (`pxMetal`/`pxRough`, replacing every `mat.metallic`/
// `mat.roughness` read) and the flat ambient terms scale by the occlusion factor
// `pxAO` (indirect light only, the glTF convention). KEPT IN SYNC BY HAND (the
// `ollin_sdf_distance` rule): edit `meshLitColor`, then re-copy the body here and
// re-apply exactly those substitutions; never grow the shipped original, whose
// codegen unmapped frames depend on.
static inline float4 meshLitColorMapped(float3 base, float alpha, float3 normal,
                                  float3 worldPos,
                                  // The per-pixel surface values the maps resolved: the
                                  // composed metallic/roughness (finish x map) and the
                                  // occlusion factor for the indirect (ambient) terms.
                                  float pxMetal, float pxRough, float pxAO,
                                  constant OllinMaterial &mat,
                                  constant OllinLighting &light,
                                  // The lights this fragment shades against: the frame's
                                  // inline set read straight through, or, past
                                  // OLLIN_MAX_LIGHTS, this pixel's own tile of the light
                                  // grid (`ollin_light_set`).
                                  OllinLightSet set,
                                  depth2d_array<float> shadowMap, sampler shadowSamp,
                                  texturecube_array<float> shadowCube, sampler shadowCubeSamp,
                                  // The two LTC lookup tables (fragment textures 8/9),
                                  // read only by the area light kinds.
                                  texture2d<float> ltcMat, texture2d<float> ltcAmp,
                                  // The light-shaping arrays (fragment textures 10/11):
                                  // baked IES profiles + cookie images, read only when
                                  // the frame's gates are up (stand-ins otherwise).
                                  texture2d_array<float> iesProfiles,
                                  texture2d_array<float> cookies,
                                  // The sheen directional-albedo LUT (fragment texture 12),
                                  // read only by a physically-based material with sheen.
                                  texture2d<float> sheenLUT,
                                  // The split-sum BRDF LUT (fragment texture 6), read only
                                  // by a physically-based material to price the energy its
                                  // single-scatter specular lobe drops (`ollin_pbr_ess`).
                                  texture2d<float> iblBRDF
#if OLLIN_RT_SHADOWS
                                  , float4 rtShadow
#endif
                                  // A marched SDF field passes its own self-shadow factors
                                  // (0…1, one per caster slot) here since it isn't in the
                                  // shadow maps; a mesh passes -1 to sample the maps as usual
                                  // (byte-identical). Slot 0 is what tells the two apart.
                                  , float4 fieldShadow
                                  // A mesh receiver also folds in its occlusion by the marched
                                  // SDF fields under a point/RT caster (1.0 = lit / none, the
                                  // byte-identical default; the raymarch caller leaves it 1.0).
                                  , float4 meshFieldShadow = float4(1.0)
                                  // World-units thickness for the scattering transmittance on a
                                  // ray-traced point caster, one per slot, traced by the
                                  // solid/textured fragments (`meshRTThicknessAll`); every other
                                  // carrier leaves the default (a slot is unread unless that
                                  // caster's kind is 2).
                                  , float4 rtThickness = float4(0.0)
                                  // The per-vertex tangent basis (xyz + bitangent
                                  // handedness w) from a pipeline that carries one;
                                  // the zero default derives a stable world frame.
                                  // Read only when the material carries anisotropy.
                                  , float4 tangent = float4(0.0)
                                  // This pixel's normal-distribution filter kernel (α²
                                  // units, `ollin_ndf_filter_kernel`), which widens the
                                  // microfacet roughness by the spread of shading normals
                                  // the pixel covers. The 0 every other carrier passes
                                  // leaves each roughness read below exactly as it was.
                                  , float roughKernel = 0.0
                                  ) {
    float3 n = normalize(normal);
    if (light.enabled == 0) {
        return float4(base, alpha);
    }
    float3 viewDir = normalize(light.cameraPosition.xyz - worldPos);
    float specStrength = mat.specular;
    float specularSharpness = max(mat.specularSharpness, 1.0);
    int model = mat.shadingModel;            // 0 standard, 1 toon, 2 Gooch
    float bands = max(mat.toonBands, 1.0);
    bool wantsSSS = mat.subsurfaceColor.a > 0.0;
    // Real-scattering translucency: the material asked for the diffusion
    // (`Material.scattering`) and the frame has a caster whose depth can say how
    // thick the body is. Field carriers pass their own `fieldShadow` and keep
    // plain shading, so the term is mesh-only like the blur; at strength 0 or with
    // no caster the branch is never taken, byte-identical.
    bool transmits = mat.scatterStrength > 0.0 && mat.scatter.w > 0.0
                  && light.shadowLight >= 0 && fieldShadow.x < 0.0;
    // Transmission swaps the physically-based diffuse body for the transmitted lobe the
    // IBL ambient adds, so the direct lights' diffuse scales down with it. Only when an
    // environment supplies that lobe: with no IBL, transmission is inert (the surface
    // shades as the plain dielectric it would otherwise be), and at transmission 0 the
    // factor is exactly 1 (byte-identical).
    float diffKeep = (model == 3 && light.iblEnabled != 0)
                   ? (1.0 - mat.transmission * (1.0 - pxMetal)) : 1.0;
    // Thin-film interference, resolved once per pixel (see the solid fragment).
    float interference = (model == 3) ? mat.thinFilm : 0.0;
    float filmNoV = (interference > 0.0) ? saturate(dot(n, viewDir)) : 0.0;
    // The layered physically-based lobes, resolved once per pixel: the coat intensity
    // and roughness, and the sheen's directional albedo E (from the baked LUT), which
    // both scales the base down and sets the sheen's own strength. Zero coat and zero
    // sheen skip every new term, so existing materials shade byte-identically.
    float coat = (model == 3) ? mat.clearcoat : 0.0;
    float coatRough = ollin_ndf_filtered(clamp((float)mat.clearcoatRoughness, 0.045, 1.0),
                                         roughKernel);
    float3 sheenTint = mat.sheenColor.rgb;
    bool hasSheen = (model == 3) && (sheenTint.x + sheenTint.y + sheenTint.z > 0.0);
    float sheenRough = 1.0, sheenE = 0.0, sheenScale = 1.0;
    if (hasSheen) {
        constexpr sampler sheenSamp(filter::linear, address::clamp_to_edge);
        sheenRough = clamp((float)mat.sheenColor.w, 0.045, 1.0);
        float sheenNoV = saturate(dot(n, viewDir));
        sheenE = sheenLUT.sample(sheenSamp, float2(sheenNoV, sheenRough)).r;
        sheenScale = 1.0 - max(sheenTint.x, max(sheenTint.y, sheenTint.z)) * sheenE;
    }
    // Anisotropic base lobe: the frame and the view's projections onto it, resolved
    // once per pixel. Strength 0 takes none of this (the loop keeps the isotropic
    // helpers on their exact old arithmetic, so existing materials shade
    // byte-identically).
    float aniso = (model == 3) ? mat.anisotropy.x : 0.0;
    float3 anisoT = float3(0.0), anisoB = float3(0.0);
    float anisoToV = 0.0, anisoBoV = 0.0;
    if (aniso != 0.0) {
        ollin_aniso_frame(n, tangent, mat, anisoT, anisoB);
        anisoToV = dot(anisoT, viewDir);
        anisoBoV = dot(anisoB, viewDir);
    }
    // The hologram grating: its groove direction in the surface frame and the lobe
    // width the roughness gives it, resolved once per pixel. Strength 0 takes none
    // of this (the gate the light loop reads), so every grating-less material
    // shades byte-identically.
    float grating = (model == 3) ? mat.grating.x : 0.0;
    float3 gratingT = float3(0.0);
    float gratingSigma = 0.0;
    if (grating > 0.0) {
        float3 gratingB;
        ollin_surface_frame(n, tangent, mat.grating.z, mat.grating.w, gratingT, gratingB);
        float r = clamp((float)pxRough, 0.045, 1.0);
        gratingSigma = 0.02 + 0.25 * r * r;
    }

    // Gooch sets its own diffuse tone below; the others start from the flat ambient term.
    // A physically-based metal has no diffuse, so its flat ambient is killed by metalness
    // (its environment reflection is the IBL specular term, added once an environment is set).
    float3 lit;
    if (model == 2)      lit = float3(0.0);
    else if (model == 3) lit = (light.iblEnabled != 0)
                             ? float3(0.0)   // the IBL ambient is added by the mesh fragment
                             : light.ambient.rgb * base * ((1.0 - pxMetal) * pxAO);
    else                 lit = light.ambient.rgb * base * pxAO;
    float3 incoming = light.ambient.rgb;     // light reaching the surface (drives the sheen)
    float3 sssAccum = float3(0.0);           // accumulated back-translucency
    float3 keyToLight = float3(0.0, 1.0, 0.0);   // the primary light dir (Gooch tone axis)
    bool haveKey = false;

    for (int k = 0; k < set.count; k++) {
        int i = ollin_light_index(set, k);
        OllinLight L = ollin_light_at(set, light, i);

        // Outside its own reach a light contributes nothing at all: the per-pixel
        // complement of what the grid does per tile, and what keeps a wall of lamps
        // a wall of lamps rather than one flat wash. A light with no reach packs a
        // zero here, never enters the branch, and leaves every value below as it was.
        if (L.position.w > 0.0) {
            float within = ollin_light_reach(length(L.position.xyz - worldPos), L.position.w);
            if (within <= 0.0) continue;
            L.color.rgb *= within;
            L.specular.rgb *= within;
        }

        // Which caster this light is, if any. The slot index is also the layer of the
        // shadow-map array this caster rendered into, and slot 0 is the primary caster.
        // A marched field is in no map, so a field carrier reads the factor it marched
        // for this same slot instead.
        int cs = -1;
        for (int c = 0; c < light.shadowCasterCount; c++) {
            if (light.shadowCasters[c].lightIndex == i) { cs = c; break; }
        }

        // Area kinds (rect / disk / tube) shade through the LTC integrals and skip the
        // whole punctual path below, so a frame with no area light is byte-identical.
        // Gated on the tables being bound (`ltcEnabled`; the loader logs a failure once).
        if (L.kind >= 3) {
            if (light.ltcEnabled == 0) continue;
            float3 toCenter = normalize(L.position.xyz - worldPos);
            if (!haveKey) { keyToLight = toCenter; haveKey = true; }

            // Dim the casting panel where the receiver is occluded, mirroring the
            // punctual casters below: the traced path samples the panel's own surface
            // (shadowKind 2); the 2D path reads the spot-style map from the panel's
            // center through PCSS with the penumbra sized by the panel's extent.
            // Ambient stays; only this light's integrals dim.
            float atten = 1.0;
            if (cs >= 0) {
                constant OllinShadowCaster &sc = light.shadowCasters[cs];
                float lit01;
                if (fieldShadow.x >= 0.0) {
                    lit01 = fieldShadow[cs];   // a marched field self-shadows (it isn't in the maps)
                } else {
#if OLLIN_RT_SHADOWS
                    if (sc.kind == 2) lit01 = rtShadow[cs];
                    else
#endif
                    lit01 = (sc.depthA > 0.0)
                        ? shadowFactorPCSS(worldPos, n, toCenter, sc.lightViewProjection,
                                           sc.texelWorld, sc.depthA,
                                           sc.depthB, sc.samples,
                                           shadowMap, (uint)cs, shadowSamp, shadowCubeSamp)
                        : shadowFactor(worldPos, n, toCenter, sc.lightViewProjection,
                                       sc.texelWorld, shadowMap, (uint)cs, shadowSamp);
                    // The marched fields and the contact march occlude this caster (a 2D
                    // caster reads the fields out of its own map layer instead, so its
                    // field channel stays lit).
                    lit01 *= meshFieldShadow[cs];
                }
                atten = mix(1.0, lit01, sc.strength);
            }

            // The LUT texel for this surface: the physically-based model brings its own
            // perceptual roughness; the Blinn-Phong models map their exponent onto the
            // equivalent GGX lobe width (alpha = sqrt(2/(specularSharpness + 2)), so perceptual
            // roughness is its square root).
            float rough = (model == 3)
                        ? ollin_ndf_filtered(clamp(pxRough, 0.045, 1.0), roughKernel)
                        : clamp(sqrt(sqrt(2.0 / (specularSharpness + 2.0))), 0.045, 1.0);
            float NoV = saturate(dot(n, viewDir));
            float2 ltcUV = ollin_ltc_uv(rough, NoV);
            float4 lt1 = ltcMat.sample(ollinLTCSampler, ltcUV);
            float4 lt2 = ltcAmp.sample(ollinLTCSampler, ltcUV);
            float3x3 Minv = float3x3(float3(lt1.x, 0.0, lt1.y),
                                     float3(0.0,  1.0, 0.0),
                                     float3(lt1.z, 0.0, lt1.w));

            float diffI = 0.0, specI = 0.0;
            ollin_ltc_light(L, n, viewDir, worldPos, Minv, ltcAmp, diffI, specI);
            // The shadow scales both integrals (and `incoming` below picks it up), so
            // every shading model's area term dims consistently; 1.0 with no caster.
            diffI *= atten;
            specI *= atten;

            if (model == 1) {
                // Toon: cel bands on the area diffuse; the highlight stays smooth (a
                // soft light's stretched blob has no hard cel edge to snap to).
                float d = ceil(saturate(diffI) * bands) / bands;
                lit += L.color.rgb * base * d + L.specular.rgb * (specI * lt2.x * specStrength);
            } else if (model == 2) {
                // Gooch: the tone comes from the key axis after the loop; the light
                // still adds its highlight, like the punctual path.
                lit += L.specular.rgb * (specI * lt2.x * specStrength);
            } else if (model == 3) {
                // Physically based: the fitted norm + Fresnel split reconstructs the
                // GGX response (F0 blends the two channels); diffuse is the exact
                // Lambert integral over the shape, with the usual metallic kill. Both
                // are scaled by the light's diffuse color, like the punctual microfacet path.
                float3 F0 = mix(float3(mat.f0), base, pxMetal);
                if (coat > 0.0) F0 = mix(F0, ollin_pbr_coat_f0(F0), coat);
                if (interference > 0.0) {
                    F0 = ollin_pbr_film_f0(F0, filmNoV, interference,
                                           mat.thinFilmThickness, mat.thinFilmIor);
                }
                float3 spec = (F0 * lt2.x + (float3(1.0) - F0) * lt2.y) * specI
                            * ollin_pbr_energy_comp(F0, ollin_pbr_ess(iblBRDF, NoV, rough));
                // The body keeps what the lobe does not reflect toward the eye.
                float3 diff = base * (float3(1.0) - ollin_pbr_lobe_albedo(iblBRDF, F0, NoV, rough))
                            * ((1.0 - pxMetal) * diffI * diffKeep);
                float3 term = diff + spec;
                // Sheen under a panel: the lobe is broad, so its response is its
                // directional albedo times the panel's exact cosine integral.
                if (hasSheen) term = term * sheenScale + sheenTint * (sheenE * diffI);
                if (coat > 0.0) {
                    // The coat runs its own LTC fetch at the coat roughness (a second,
                    // narrower lobe over the same panel); its norm + average-Fresnel
                    // split carries the film's fixed 0.04 reflectance, and the base
                    // dims by the coat's view Fresnel like the punctual path.
                    float2 uvC = ollin_ltc_uv(coatRough, NoV);
                    float4 c1 = ltcMat.sample(ollinLTCSampler, uvC);
                    float4 c2 = ltcAmp.sample(ollinLTCSampler, uvC);
                    float3x3 MinvC = float3x3(float3(c1.x, 0.0, c1.y),
                                              float3(0.0, 1.0, 0.0),
                                              float3(c1.z, 0.0, c1.w));
                    float diffC = 0.0, specC = 0.0;
                    ollin_ltc_light(L, n, viewDir, worldPos, MinvC, ltcAmp, diffC, specC);
                    float Fc = (0.04 + 0.96 * pow(1.0 - NoV, 5.0)) * coat;
                    term = term * (1.0 - Fc)
                         + float3((0.04 * c2.x + 0.96 * c2.y) * (specC * atten) * coat);
                }
                lit += term * L.color.rgb;
            } else {
                // Standard: Lambert diffuse through the exact integral; the highlight
                // takes the norm channel scaled by the material's specular strength
                // (inert at 0, the finish rule) in the light's specular tint.
                lit += L.color.rgb * base * diffI + L.specular.rgb * (specI * lt2.x * specStrength);
            }
            incoming += L.color.rgb * diffI;

            // Subsurface: what the panel pours onto the *back* face, seen through the
            // body. The flipped-normal integral is the area analogue of the punctual
            // wrap term and carries the panel's real falloff with it.
            if (wantsSSS) {
                float back = pow(max(dot(viewDir, -toCenter), 0.0), 3.0);
                float diffBack = 0.0, specBack = 0.0;
                ollin_ltc_light(L, n, viewDir, worldPos, Minv, ltcAmp, diffBack, specBack, true);
                sssAccum += atten * L.color.rgb * (back * diffBack);
            }
            continue;
        }

        float3 toLight;     // unit vector from the surface toward the light
        float atten = 1.0;
        if (L.kind == 0) {
            toLight = L.direction.xyz;            // directional: already the dir to the light
        } else {
            toLight = normalize(L.position.xyz - worldPos);
            if (L.kind == 2) {
                // Spot: gate by the cone. The axis is the light's travel direction,
                // so the direction from the light to this surface is -toLight; its
                // cosine against the axis fades over the inner→outer penumbra.
                float cosA = dot(-toLight, L.direction.xyz);
                atten = smoothstep(L.cosOuter, L.cosInner, cosA);
            }
            // Light shaping: an IES profile scales this light's intensity by the
            // emission angle, a spot cookie tints it by the projected image texel
            // (both on the local copy, so every shading model below picks it up).
            // Gated per frame; a featureless frame never enters.
            if (light.iesEnabled != 0 || light.cookieEnabled != 0) {
                ollin_apply_light_shaping(L, light, toLight, worldPos, iesProfiles, cookies);
            }
        }
        // Transmittance: the light this caster pours onto the body's far side, seen
        // through it (the translucency half of `Material.scattering`; the shadow-map
        // technique, see ATTRIBUTION.md). Only a casting light can say how thick the
        // body is here, so only a caster transmits, each reading its own map layer,
        // its own cube, or its own traced thickness. The term sits *before* the shadow
        // dim on purpose: a backlit surface stands in its own body's shadow, and
        // dimming by that factor would erase exactly the light being transported.
        // It uses the shaped/tinted local light copy and the cone attenuation, and
        // lands ahead of the screen-space blur, which diffuses it together with the
        // reflectance (the published treatment). The reversed-normal irradiance
        // keeps it off lit faces (no double count with the diffuse), its 0.3 wrap
        // easing the handoff across the terminator.
        if (transmits && cs >= 0) {
            constant OllinShadowCaster &tc = light.shadowCasters[cs];
            float t = -1.0;   // world-units thickness; < 0 = no estimate, term skips
            bool haveT = false;
            float3 T = float3(0.0);
#if OLLIN_RT_SHADOWS
            if (tc.kind == 2) t = rtThickness[cs];
            else
#endif
            if (tc.kind == 1)
                t = transmitThicknessCube(worldPos, n, L.position.xyz, tc.depthA,
                                          tc.texelWorld, shadowCube, (uint)tc.cubeIndex,
                                          shadowCubeSamp);
            else if (tc.linearize.x != 0.0)
                // The 2D map gathers the transmittance over the diffusion's entry
                // footprint (banding treatment; the cube/ray paths keep the single
                // thickness read below).
                haveT = transmitGather2D(worldPos, n, tc.lightViewProjection,
                                         tc.texelWorld, tc.linearize,
                                         mat.scatter, shadowMap, (uint)cs,
                                         shadowCubeSamp, T);
            if (t >= 0.0) {
                // World thickness → profile units: the diffusion kernel spans ±3
                // units over the scattering radius, so both halves share one ruler.
                T = ollin_sss_transmit(t * 3.0 / mat.scatter.w, mat.scatter.xyz);
                haveT = true;
            }
            if (haveT) {
                float E = max(0.3 + dot(-n, toLight), 0.0);
                float kill = (model == 3) ? (1.0 - pxMetal) * diffKeep : 1.0;
                lit += T * L.color.rgb * base * (E * mat.scatterStrength * atten * kill);
            }
        }
        // Dim only the casting light where this surface is in shadow (ambient stays).
        // A directional/spot caster samples the 2D map; a point caster the cube.
        if (cs >= 0) {
            constant OllinShadowCaster &sc = light.shadowCasters[cs];
            float lit01;
            if (fieldShadow.x >= 0.0) {
                lit01 = fieldShadow[cs];   // a marched field self-shadows (it isn't in the maps)
            } else {
#if OLLIN_RT_SHADOWS
                // kind 2 = ray-traced point caster (computed in the fragment).
                if (sc.kind == 2) lit01 = rtShadow[cs];
                else
#endif
                lit01 = (sc.kind == 1)
                    ? shadowFactorCube(worldPos, n, L.position.xyz, sc.depthA,
                                       sc.texelWorld, shadowCube, (uint)sc.cubeIndex,
                                       shadowCubeSamp)
                    // depthA > 0 = a soft (PCSS) directional/spot caster; 0 = the legacy
                    // hard 3x3 (so `shadowSoftness(0)` is byte-identical to before).
                    : (sc.depthA > 0.0)
                        ? shadowFactorPCSS(worldPos, n, toLight, sc.lightViewProjection,
                                           sc.texelWorld, sc.depthA,
                                           sc.depthB, sc.samples,
                                           shadowMap, (uint)cs, shadowSamp, shadowCubeSamp)
                        : shadowFactor(worldPos, n, toLight, sc.lightViewProjection,
                                       sc.texelWorld, shadowMap, (uint)cs, shadowSamp);
                // The marched fields and the contact march occlude this caster (a 2D caster
                // reads the fields out of its own map layer, so its field channel stays lit).
                lit01 *= meshFieldShadow[cs];
            }
            atten *= mix(1.0, lit01, sc.strength);
        }
        if (!haveKey) { keyToLight = toLight; haveKey = true; }

        // Diffuse N·L, softened by a wrap term (softness 0 = plain max(N·L, 0), so the
        // shading is byte-identical; higher wraps the light a little past the terminator).
        float raw = dot(n, toLight);
        float ndl = max((raw + L.softness) / (1.0 + L.softness), 0.0);
        float3 h = normalize(toLight + viewDir);
        float specRaw = (ndl > 0.0) ? pow(max(dot(n, h), 0.0), specularSharpness) : 0.0;
        // The highlight takes the light's own specular tint (defaults to its diffuse
        // color, so a single-color light is unchanged).
        float3 specCol = L.specular.rgb * (specRaw * specStrength);

        if (model == 1) {
            // Toon: hard cel bands on the diffuse, the specular snapped to a blob.
            float d = ceil(ndl * bands) / bands;
            float spec = (specRaw > 0.5) ? specStrength : 0.0;
            lit += atten * (L.color.rgb * base * d + L.specular.rgb * spec);
        } else if (model == 2) {
            // Gooch tone is set after the loop; each light still adds a highlight.
            lit += atten * specCol;
        } else if (model == 3) {
            // Physically-based: Cook-Torrance microfacet specular + Lambert diffuse, the
            // (1−metallic) diffuse-kill folded once into kD. `base` is the albedo, the
            // light's `color` the (intensity-premultiplied, linear) radiance.
            float NoL = max(raw, 0.0);
            if (NoL > 0.0) {
                float rough = ollin_ndf_filtered(clamp(pxRough, 0.045, 1.0), roughKernel);
                float NoV = max(dot(n, viewDir), 1e-4);
                float NoH = max(dot(n, h), 0.0);
                float VoH = max(dot(viewDir, h), 0.0);
                float3 F0 = mix(float3(mat.f0), base, pxMetal);
                // Under a coat the base's reflectance re-derives for the film interface.
                if (coat > 0.0) F0 = mix(F0, ollin_pbr_coat_f0(F0), coat);
                float D, Vis;
                if (aniso != 0.0) {
                    // One perceptual roughness split into the two α (the Kulla form).
                    float a = rough * rough;
                    float at = max(a * (1.0 + aniso), 1e-3);
                    float ab = max(a * (1.0 - aniso), 1e-3);
                    float ToH = dot(anisoT, h), BoH = dot(anisoB, h);
                    float ToL = dot(anisoT, toLight), BoL = dot(anisoB, toLight);
                    D   = ollin_pbr_D_GGX_Aniso(ToH, BoH, NoH, at, ab);
                    Vis = ollin_pbr_V_SmithGGX_Aniso(at, ab, anisoToV, anisoBoV,
                                                     ToL, BoL, NoV, NoL);
                } else {
                    D   = ollin_pbr_D_GGX(NoH, rough);
                    Vis = ollin_pbr_V_SmithGGX(NoV, NoL, rough);
                }
                float3 F   = ollin_pbr_F_Schlick(VoH, F0);
                if (interference > 0.0) {
                    F = ollin_pbr_film_F(F, F0, filmNoV, interference,
                                         mat.thinFilmThickness, mat.thinFilmIor);
                }
                float3 spec = D * Vis * F
                            * ollin_pbr_energy_comp(F0, ollin_pbr_ess(iblBRDF, NoV, rough));
                // The body keeps what the lobe does not reflect toward the eye, the share
                // the image-based ambient leaves it too (a film reflects in its own colors).
                float3 F0e = (interference > 0.0)
                    ? ollin_pbr_film_f0(F0, filmNoV, interference,
                                        mat.thinFilmThickness, mat.thinFilmIor)
                    : F0;
                float3 kD   = (float3(1.0) - ollin_pbr_lobe_albedo(iblBRDF, F0e, NoV, rough))
                            * (1.0 - pxMetal);
                float3 diff = kD * base * (diffKeep / 3.14159265);
                float3 term = diff + spec;
                // Layering order: sheen over the base (the base scaled by 1 - max(tint)·E
                // to conserve energy), then the coat over both, dimming them by its own
                // Fresnel while adding the film's polished highlight.
                if (hasSheen) {
                    term = term * sheenScale
                         + sheenTint * (ollin_pbr_D_Charlie(NoH, sheenRough)
                                        * ollin_pbr_V_Neubelt(NoV, NoL));
                }
                if (coat > 0.0) {
                    float Fc = (0.04 + 0.96 * pow(1.0 - VoH, 5.0)) * coat;
                    term = term * (1.0 - Fc)
                         + ollin_pbr_D_GGX(NoH, coatRough) * ollin_pbr_V_Kelemen(VoH) * Fc;
                }
                lit += term * L.color.rgb * (atten * NoL);
                if (grating > 0.0) {
                    // The grating's rainbow: the half-vector sum's component along the
                    // grooves picks the wavelength each order sends this way, reflected
                    // by the surface's own Fresnel and faded in at the terminator.
                    float u = abs(dot(toLight + viewDir, gratingT));
                    float3 rainbow = ollin_grating_color(u, mat.grating.y, gratingSigma, light);
                    lit += rainbow * F * L.color.rgb
                         * (0.5 * grating * atten * smoothstep(0.0, 0.15, NoL));
                }
            }
        } else {
            // Standard Lambert diffuse + Blinn-Phong specular.
            lit += atten * (L.color.rgb * base * ndl + specCol);
        }
        incoming += atten * L.color.rgb * ndl;

        // Subsurface: the translucent bleed (through-light plus its ambient floor).
        if (wantsSSS) {
            sssAccum += atten * L.color.rgb * ollin_sss_translucency(viewDir, toLight, n);
        }
    }

    // Gooch warm–cool tone from the key light (replaces the ambient + Lambert diffuse).
    // The raw signed dot sends back faces to the cool tone, the lit side to the warm one.
    if (model == 2) {
        float t = dot(n, keyToLight) * 0.5 + 0.5;
        lit += mix(mat.goochCool.rgb, mat.goochWarm.rgb, t) * base;
    }

    // Subsurface glow: a soft translucent bleed in the tint, modulated by the body color.
    if (wantsSSS) {
        lit += mat.subsurfaceColor.a * mat.subsurfaceColor.rgb * base * sssAccum;
    }

    // Iridescent sheen (thin-film-style): a view-angle rainbow that strengthens toward
    // grazing angles, the hue cycling through a cosine palette. It's a reflected-
    // light effect, so it's scaled by the light reaching the surface (with a faint floor
    // so it still reads in shadow), not pure emission. Inert when strength is 0.
    if (mat.iridescence > 0.0) {
        float fres = pow(1.0 - clamp(dot(n, viewDir), 0.0, 1.0), 3.0);
        float irrad = dot(incoming, float3(0.299, 0.587, 0.114));
        if (mat.iridescenceFlow > 0.0) {
            // Soap-film mode: the sheen's color comes from a *film thickness*, the way
            // a real bubble's does, so the marbling falls out of the physics instead
            // of a hue wheel. The thickness field is (a) drainage, gravity stacking
            // the film toward the bottom of the surface (the local "down" read off
            // the normal's y), quadratic so the interference contours crowd into
            // fine bands near the bottom while the upper body stays broad, plus
            // (b) a domain-warped *fractal* drifting swirl in scene-scaled cells:
            // a fbm field displaced by a vector of two more fbm reads (the classic
            // marble warp), so the contours shear into layered wisps across several
            // scales instead of smooth single-octave blobs, advected by the
            // material's own phase clock (no hidden time: exports reproduce).
            // The color is the reflected two-beam interference evaluated per RGB
            // wavelength (rates lambdaR/lambda for ~685/564/472 nm): zero thickness
            // goes dark (the black film of a bubble about to pop), the first orders
            // give the straw/magenta/cyan Newton series, and a broadband coherence
            // rolloff washes thick film toward pale, which is what a real film
            // under white light does. `iridescenceScale` sets how many orders the
            // field spans; `iridescenceFlow` the swirl's share of the thickness.
            float cell = mat.flowDrift.w;
            float3 q = worldPos / cell + mat.flowDrift.xyz;
            float t = mat.iridescencePhase;
            float3 d1 = float3(0.12 * t, -0.30 * t, 0.0);
            float3 d2 = float3(-0.22 * t, -0.50 * t, 0.09 * t);
            // The swirl repeats every 1,280 cells, which its drift is started over by:
            // 1.2 and 2.3 times that are whole periods of the noise.
            float wa = ollin_tiled_fbm(q * 1.2 + d1, 128.0) * 2.0 - 1.0;
            float wb = ollin_tiled_fbm(q * 1.2 + d1 + float3(4.7, 9.1, 2.3), 128.0) * 2.0 - 1.0;
            float wm = ollin_tiled_fbm(q * 2.3 + d2 + float3(wa, wb, 0.5 * (wa - wb)) * 3.2, 128.0) * 2.0 - 1.0;
            float head = 0.5 - 0.5 * clamp(n.y, -1.0, 1.0);      // 0 top ... 1 bottom
            float d = mat.iridescenceScale
                    * max(0.18 + 1.1 * head * head
                              + mat.iridescenceFlow * (0.35 * wa + 0.55 * wm), 0.0);
            float3 rate = float3(1.0, 1.2146, 1.4513);           // lambdaR / lambda(R,G,B)
            float3 wave = 0.5 - 0.5 * cos(6.2831853 * d * rate);
            float coh = exp(-0.18 * d);
            float3 filmC = mix(float3(0.5), wave, coh);
            float body = mix(0.35, 1.0, fres);
            lit += mat.iridescence * body * filmC * (0.15 + 0.85 * irrad);
        } else {
            // The plain finish: a view-angle rim sheen through a cosine palette.
            float phase = fres * mat.iridescenceScale;
            float3 rainbow = 0.5 + 0.5 * cos(6.2831853 * (phase + float3(0.0, 0.3333, 0.6667)));
            lit += mat.iridescence * fres * rainbow * (0.15 + 0.85 * irrad);
        }
    }

    // Sparkle (metallic flake): the surface is peppered with tiny mirror flakes, one
    // per world-space hash cell, each tilted off the surface normal by its cell's
    // random vector. A flake lights up when its tilted normal happens to face the
    // viewer (a sharp power of that alignment), so flecks flash in and out as the
    // view, object, or light moves. Cells are sized from the camera's framing
    // (`sceneScale`, the eye-to-target distance), so the default flake size reads
    // alike at any scene scale. A reflected-light effect like the sheen above,
    // scaled by the light reaching the surface with a faint floor so it still reads
    // in shadow. Inert when strength is 0.
    if (mat.sparkleColor.a > 0.0) {
        float cell = mat.sparkleCells.w;
        float3 q = worldPos / cell + mat.sparklePart.xyz;
        float3 rnd = hash33(ollin_wrapped_cell(floor(q) + mat.sparkleCells.xyz, 1048576.0));
        // Round each flake: fade by the distance from its cell's center, so a chip
        // reads as a paillette instead of a cube-cut square (cells the surface
        // slices far from center lose their flake, which varies the sizes). The
        // edge band narrows as flakes grow: a dust-sized flake wants a soft edge
        // (its whole width is a few pixels), a sequin-sized one a crisp rim.
        float soft = max(0.05, 0.26 / mat.sparkleSize);
        float mask = smoothstep(0.5, 0.5 - soft, length(fract(q) - 0.5));
        float3 flakeN = normalize(n + (rnd * 2.0 - 1.0) * 0.7);
        float align = clamp(dot(flakeN, viewDir), 0.0, 1.0);
        // Two lobes: the sharp flash of a flake facing the viewer, plus a faint wide
        // sheen so the off-flash flakes still read as a field of dim mirrors.
        float flash = pow(align, mat.sparkleSharpness) + 0.18 * pow(align, mat.sparkleSharpness * 0.12);
        float irrad = dot(incoming, float3(0.299, 0.587, 0.114));
        lit += mat.sparkleColor.a * 1.6 * flash * mask * mat.sparkleColor.rgb * (0.15 + 0.85 * irrad);
    }

    // Rim (Fresnel edge) glow: a bright halo at grazing angles in the rim color.
    if (mat.rimColor.a > 0.0) {
        float rim = pow(1.0 - clamp(dot(n, viewDir), 0.0, 1.0), mat.rimSharpness);
        lit += mat.rimColor.a * rim * mat.rimColor.rgb;
    }

    return float4(lit, alpha);
}

// Depth-only vertex for the shadow pass: transform a mesh vertex into the caster's
// clip space (the light view-projection bound at index 2). The pipeline has no
// fragment — the pass writes only depth, which the lit mesh fragments above sample.
struct MeshShadowOut {
    float4 position [[position]];
};

vertex MeshShadowOut ollin_mesh_shadow_vertex(uint vid [[vertex_id]],
                                              const device OllinMeshVertex *verts [[buffer(0)]],
                                              constant float4x4 &lightVP [[buffer(2)]]) {
    MeshShadowOut out;
    out.position = lightVP * float4(verts[vid].position.xyz, 1.0);
    return out;
}

// Vertex for the omnidirectional (point) shadow pass: all six cube faces in one pass via
// layered rendering. The geometry is instanced six times: instance `iid` targets cube
// face `iid` through that face's view-projection (the 6-matrix array bound at index 2).
// The maps are a cube array with a cube per point caster, so the face lands at
// `cubeBase + iid` (`render_target_array_index`), where `cubeBase` (index 3) is six times
// this caster's cube. The world position passes through to the fragment, which writes the
// linear distance to the light as the stored depth.
struct MeshCubeShadowOut {
    float4 position [[position]];
    uint   layer [[render_target_array_index]];
    float3 worldPos;
};

vertex MeshCubeShadowOut ollin_mesh_point_shadow_vertex(uint vid [[vertex_id]],
                                                        uint iid [[instance_id]],
                                                        const device OllinMeshVertex *verts [[buffer(0)]],
                                                        constant float4x4 *faceVP [[buffer(2)]],
                                                        constant uint &cubeBase [[buffer(3)]]) {
    MeshCubeShadowOut out;
    float3 wp = verts[vid].position.xyz;
    out.worldPos = wp;
    out.layer = cubeBase + iid;
    out.position = faceVP[iid] * float4(wp, 1.0);
    return out;
}

// Fragment for the point (mid-point) shadow pass: output the occluder's **linear distance
// to the light** (normalized by the far plane) in both R and G. The pass runs this twice
// into an `rg32Float` cube — once MIN-blended writing R (the nearest occluder per
// direction), once MAX-blended writing G (the farthest) — so the lit mesh fragment shadows
// past the midpoint (R+G)/2. `lightPosFar` is xyz = light world position, w = far plane.
fragment float4 ollin_mesh_point_shadow_fragment(MeshCubeShadowOut in [[stage_in]],
                                                 constant float4 &lightPosFar [[buffer(0)]]) {
    float dist = length(in.worldPos - lightPosFar.xyz) / lightPosFar.w;
    return float4(dist, dist, 0.0, 0.0);
}

// MARK: - Instanced meshes (one mesh, many placements)
//
// The instanced sibling of the solid mesh path: the base mesh's vertices arrive
// in LOCAL space (buffer 0, model matrix NOT baked) and each instance carries
// its own local -> world matrix (buffer 4), applied here per vertex, so a field
// of copies is one draw. The output is the solid path's own MeshOut, so the
// instanced pipeline reuses `ollin_mesh_fragment` and shades identically
// (lights, shadows received, IBL, GI, fog). The normal transforms by the
// adjugate of the model's linear part: proportional to the inverse-transpose
// (exact after normalization, non-uniform scale included) without an inverse,
// and computed from the matrix alone so a compute kernel writing instances
// fills only model + color.
//
// The adjugate carries the determinant's sign, which a mirrored placement makes
// negative: taken back out, a mirror image faces out like the copy beside it.
// A placement that flattens leaves the rim's normals no length, and they take
// the side the rest of the copy was flattened onto. The CPU bake answers the
// same way (`simd_float3x3.normal`).
static inline float3 ollin_instance_normal(float3x3 lin, float3 n) {
    float3 yz = cross(lin[1], lin[2]), zx = cross(lin[2], lin[0]), xy = cross(lin[0], lin[1]);
    float3 turned = yz * n.x + zx * n.y + xy * n.z;
    if (dot(turned, turned) == 0.0 && dot(n, n) > 0.0) {
        float a = dot(yz, yz), b = dot(zx, zx), c = dot(xy, xy);
        return a >= b && a >= c ? yz : (b >= c ? zx : xy);
    }
    return dot(lin[0], yz) < 0.0 ? -turned : turned;
}

vertex MeshOut ollin_mesh_instanced_vertex(uint vid [[vertex_id]],
                                           uint iid [[instance_id]],
                                           const device OllinMeshVertex *verts [[buffer(0)]],
                                           const device OllinMeshInstance *instances [[buffer(4)]],
                                           constant Uniforms3D &u [[buffer(2)]],
                                           constant float4 &placesFrom [[buffer(6)]]) {
    OllinMeshVertex v = verts[vid];
    OllinMeshInstance inst = instances[iid];
    float4x4 model = ollin_copy_model(inst, placesFrom);
    float4 wp = model * float4(v.position.xyz, 1.0);
    float3x3 lin = float3x3(model[0].xyz, model[1].xyz, model[2].xyz);
    MeshOut out;
    out.worldPos = wp.xyz;
    out.position = u.projection * (u.view * float4(wp.xyz, 1.0));
    out.normal = normalize(ollin_instance_normal(lin, v.normal.xyz));
    out.color = v.color * inst.color;
    return out;
}

// The MeshField vertex: the instanced vertex with one indirection. A field's
// visible copies are compacted per entry by the cull kernel, and each entry's
// GPU-encoded draw carries its compact-region offset as base_instance, so
// [[instance_id]] lands directly on this draw's slice of `compacted`. The
// field's draw-time matrix (buffer 6) composes ahead of the copy's own, then
// everything shades exactly as the solid path (MeshOut -> ollin_mesh_fragment).
vertex MeshOut ollin_mesh_field_vertex(uint vid [[vertex_id]],
                                       uint iid [[instance_id]],
                                       const device OllinMeshVertex *verts [[buffer(0)]],
                                       const device OllinMeshInstance *instances [[buffer(4)]],
                                       const device uint *compacted [[buffer(5)]],
                                       constant float4x4 &fieldModel [[buffer(6)]],
                                       constant Uniforms3D &u [[buffer(2)]]) {
    OllinMeshVertex v = verts[vid];
    OllinMeshInstance inst = instances[compacted[iid]];
    float4x4 model = fieldModel * inst.model;
    float4 wp = model * float4(v.position.xyz, 1.0);
    float3x3 lin = float3x3(model[0].xyz, model[1].xyz, model[2].xyz);
    MeshOut out;
    out.worldPos = wp.xyz;
    out.position = u.projection * (u.view * float4(wp.xyz, 1.0));
    out.normal = normalize(ollin_instance_normal(lin, v.normal.xyz));
    out.color = v.color * inst.color;
    return out;
}

// Depth-only instanced vertex for the directional/spot shadow pass: the
// instance's model matrix, then the caster's clip space (the `ollin_mesh_shadow_vertex`
// contract), so instanced copies cast into the 2D map like any solid mesh.
vertex MeshShadowOut ollin_mesh_instanced_shadow_vertex(uint vid [[vertex_id]],
                                                        uint iid [[instance_id]],
                                                        const device OllinMeshVertex *verts [[buffer(0)]],
                                                        const device OllinMeshInstance *instances [[buffer(4)]],
                                                        constant float4x4 &lightVP [[buffer(2)]],
                                                        constant float4 &placesFrom [[buffer(6)]]) {
    MeshShadowOut out;
    float4 wp = ollin_copy_model(instances[iid], placesFrom) * float4(verts[vid].position.xyz, 1.0);
    out.position = lightVP * wp;
    return out;
}

// The MeshField shadow vertices. A field casts independently of the CAMERA
// frustum (a copy behind the camera still throws its shadow into view); the 2D
// (directional/spot) pass instead culls against the LIGHT's own frustum, whose
// compacted set + GPU-written indirect draws arrive exactly like the main
// pass's (base_instance = the entry's compact region, so `compacted[iid]`
// lands on this draw's slice). The field's draw-time matrix composes ahead.
vertex MeshShadowOut ollin_mesh_field_shadow_vertex(uint vid [[vertex_id]],
                                                    uint iid [[instance_id]],
                                                    const device OllinMeshVertex *verts [[buffer(0)]],
                                                    const device OllinMeshInstance *instances [[buffer(4)]],
                                                    const device uint *compacted [[buffer(5)]],
                                                    constant float4x4 &lightVP [[buffer(2)]],
                                                    constant float4x4 &fieldModel [[buffer(6)]]) {
    MeshShadowOut out;
    float4 wp = fieldModel * (instances[compacted[iid]].model * float4(verts[vid].position.xyz, 1.0));
    out.position = lightVP * wp;
    return out;
}

vertex MeshCubeShadowOut ollin_mesh_field_point_shadow_vertex(uint vid [[vertex_id]],
                                                              uint iid [[instance_id]],
                                                              const device OllinMeshVertex *verts [[buffer(0)]],
                                                              const device OllinMeshInstance *instances [[buffer(4)]],
                                                              constant float4x4 *faceVP [[buffer(2)]],
                                                              constant uint &cubeBase [[buffer(3)]],
                                                              constant float4x4 &fieldModel [[buffer(6)]]) {
    uint face = iid % 6;
    uint inst = iid / 6;
    MeshCubeShadowOut out;
    float4 wp = fieldModel * (instances[inst].model * float4(verts[vid].position.xyz, 1.0));
    out.worldPos = wp.xyz;
    out.layer = cubeBase + face;
    out.position = faceVP[face] * float4(wp.xyz, 1.0);
    return out;
}

// The omnidirectional (point) shadow pass's instanced vertex: the draw is
// instanced `6 * copies` times, face `iid % 6` picking the cube layer and
// `iid / 6` the mesh instance, so all copies land on all six faces in the one
// layered pass (the `ollin_mesh_point_shadow_vertex` contract otherwise).
vertex MeshCubeShadowOut ollin_mesh_instanced_point_shadow_vertex(uint vid [[vertex_id]],
                                                                  uint iid [[instance_id]],
                                                                  const device OllinMeshVertex *verts [[buffer(0)]],
                                                                  const device OllinMeshInstance *instances [[buffer(4)]],
                                                                  constant float4x4 *faceVP [[buffer(2)]],
                                                                  constant uint &cubeBase [[buffer(3)]],
                                                                  constant float4 &placesFrom [[buffer(6)]]) {
    uint face = iid % 6;
    uint inst = iid / 6;
    MeshCubeShadowOut out;
    float4 wp = ollin_copy_model(instances[inst], placesFrom) * float4(verts[vid].position.xyz, 1.0);
    out.worldPos = wp.xyz;
    out.layer = cubeBase + face;
    out.position = faceVP[face] * float4(wp.xyz, 1.0);
    return out;
}

// The environment seen *through* a transmissive physically-based surface: real-time
// refraction against the environment map, the base path every GPU gets (the ray-traced
// walk above upgrades it to the actual scene). Refract the view ray at the entry
// interface; a solid body (thickness > 0) marches the analytic interior span and
// refracts back out through a curvature-blended exit normal (an approximation of the
// far interface a rasterizer can't see), while a thin wall (thickness 0) exits parallel
// to the view ray, leaving only the microfacet blur and the tint. The transmitted
// sample reuses the GGX-prefiltered mips, so frosting follows the same lod ramp as
// reflection gloss; as the IOR nears 1 the microfacets stop deflecting rays, so the
// blur roughness fades to sharp independent of the surface's own roughness. A solid
// absorbs along the interior span by Beer-Lambert (`mat.attenuation`: what white
// becomes after w units of travel). Written from the published technique (README
// Techniques list).
static inline float3 ollin_env_refraction_at(float3 n, float3 viewDir,
                                             constant OllinMaterial &mat, float ior,
                                             constant OllinLighting &light,
                                             texturecube<float> prefilterTex,
                                             sampler cubeSamp, float3x3 rot) {
    float etaIR = 1.0 / ior;
    float rough = clamp((float)mat.roughness, 0.0, 1.0);
    rough = mix(rough, 0.0, saturate(etaIR * 3.0 - 2.0));
    float3 dir;
    float span = 0.0;
    if (mat.thickness > 0.0) {
        float3 rr = refract(-viewDir, n, etaIR);
        float NoR = dot(n, rr);                        // negative heading in
        span = mat.thickness * -NoR;                   // the analytic interior span
        float3 n1 = normalize(NoR * rr - n * 0.5);     // curvature-blended exit normal
        dir = refract(rr, n1, ior);
        if (length_squared(dir) < 1e-6) dir = rr;      // total internal reflection: carry on
    } else {
        dir = -viewDir;                                // thin wall: exit parallel to the view
    }
    float3 t = prefilterTex.sample(cubeSamp, rot * dir, level(rough * light.iblMaxMip)).rgb;
    if (span > 0.0 && mat.attenuation.w > 0.0)
        t *= pow(mat.attenuation.rgb, span / mat.attenuation.w);
    return t;
}

// Dispersion (`Material.dispersion`, 0…1): the index each channel refracts at. Glass
// bends blue more than red, so the red read takes a lower index and the blue a
// higher one, spread by 3% of the index either way at full strength: the caustics
// pass's own model, which is what makes a body's fringe and the light it throws
// agree. All three equal at 0, and every transmission path below tests that before
// it does anything, so a dispersion-free frame is byte-identical.
static inline float3 ollin_channel_iors(constant OllinMaterial &mat) {
    return mat.ior * (1.0 + 0.03 * mat.dispersion * float3(-1.0, 0.0, 1.0));
}

static inline float3 ollin_env_refraction(float3 n, float3 viewDir,
                                          constant OllinMaterial &mat,
                                          constant OllinLighting &light,
                                          texturecube<float> prefilterTex,
                                          sampler cubeSamp, float3x3 rot) {
    if (mat.dispersion <= 0.0)
        return ollin_env_refraction_at(n, viewDir, mat, mat.ior, light, prefilterTex, cubeSamp, rot);
    // A prism: one read per channel, each along its own exit ray.
    float3 iors = ollin_channel_iors(mat);
    return float3(ollin_env_refraction_at(n, viewDir, mat, iors.r, light, prefilterTex, cubeSamp, rot).r,
                  ollin_env_refraction_at(n, viewDir, mat, iors.g, light, prefilterTex, cubeSamp, rot).g,
                  ollin_env_refraction_at(n, viewDir, mat, iors.b, light, prefilterTex, cubeSamp, rot).b);
}

// The *scene* seen through a transmissive surface on a GPU that cannot trace it
// (`sceneThroughGlass()`): the renderer draws the frame once more with every
// transmissive surface taken out, and this reads that layer where the refracted view
// ray meets the scene. The walk is the environment one above, step for step (the same
// entry refraction, the same interior span, the same exit refraction through the
// far side, the same roughness fade as the IOR nears 1), so a body reads the same
// shape whichever backdrop it ends up sampling; only the last step differs. Instead
// of sampling a direction in a cube, it follows the exiting ray to the scene the
// layer's own depth describes and reads the pixel there. Returns the linear radiance
// in rgb and how much of it to trust in a: 1 well inside the frame, easing to 0 across
// `light.sceneBehind.z` of the border, at once behind the camera, and at once where
// the read lands on something standing in *front* of the surface (the one thing a
// screen-space read can get wrong, so it hands that pixel back to the environment
// rather than printing the foreground inside the glass). Roughness indexes the layer's
// own mip chain, so frosting blurs the scene the way the prefiltered cube blurs the
// environment. Written from the published screen-space transmission technique and
// the image-space refraction of nearby geometry (README Techniques list).
//
// The lens: a solid body (thickness > 0) leaves through its far side, and the ray
// keeps bending there, so where it meets the scene is not the exit point's own pixel.
// `ollin_scene_march` below finds it: the exiting ray is walked across the layer's
// depth, pixel by pixel toward its vanishing point, until it meets what the frame
// drew. Past the body's focus the rays have crossed, so the picture inside it turns
// over, the way a ball lens turns a room over. A thin wall (thickness 0) leaves
// parallel to the view, so its exit point is the fragment's own and every point
// along its ray projects to that same pixel: it shows what stands behind it,
// undistorted, which is what a pane of window glass does, and it never reads the
// depth.
/// The row that turns a scene-behind layer pixel and its stored depth into one over
/// its view depth, for `ollin_layer_inverse_depth`. The view depth of a point is its
/// clip w, and sending an unprojected point back through the forward matrix gives
/// one over the w the unprojection left it, so the last row of the layer's inverse
/// view projection is the whole of it; this folds the step from a pixel to clip
/// space into that row. `inverseW` is the row, `invSize` one over the layer's size.
static inline float4 ollin_layer_unproject_row(float4 inverseW, float2 invSize) {
    return float4(inverseW.x * 2.0 * invSize.x, -inverseW.y * 2.0 * invSize.y, inverseW.z,
                  inverseW.w + inverseW.x * (invSize.x - 1.0) + inverseW.y * (1.0 - invSize.y));
}

/// One over the view depth of a scene-behind layer pixel, zero for a depth that
/// unprojects to nothing finite (an infinite far plane). The lens walk works in
/// this measure throughout: it is linear along a ray's screen path and linear
/// across a flat surface, so the walk divides nothing, and nearer is larger.
static inline float ollin_layer_inverse_depth(uint2 px, float4 unprojectRow,
                                              depth2d<float> sceneDepthTex) {
    return max(dot(unprojectRow, float4(float2(px), sceneDepthTex.read(px), 1.0)), 0.0);
}

/// Where the layer is read for a ray that met it in the pixel `px`, as a uv. The
/// color in a pixel is the mean of what covers it, so it is the surface's own only
/// where the surface covers it whole:
///
/// - a pixel the surface partly covers (`code`, from `ollin_scene_depth_spans`)
///   holds a blend with what stands behind, and the read moves to the middle of
///   the neighbor further onto the surface;
/// - a point whose four nearest pixels are not all the one surface (one of them
///   partly covered, or its depth more than 2% from this pixel's) would blend
///   across an outline, and the read takes this pixel's middle alone;
/// - anywhere else it is the point itself, `at` in pixels, between the pixels
///   around it.
static inline float2 ollin_scene_meeting_read(uint2 px, float2 at, float w, float code,
                                              uint2 dims, float4 unprojectRow,
                                              depth2d<float> sceneDepthTex,
                                              texture2d<float> sceneSpanTex) {
    float2 invSize = 1.0 / float2(dims);
    if (code > 0.5) {
        float turn = (code - 1.0) * (M_PI_F / 4.0);
        int2 to = int2(px) + int2(round(float2(cos(turn), sin(turn))));
        to = clamp(to, int2(0), int2(dims) - 1);
        return (float2(to) + 0.5) * invSize;
    }
    float2 middle = (float2(px) + 0.5) * invSize;
    // The four pixels a read at `at` stands between, in the order a gather gives
    // them (from the lower left, counter-clockwise), `px` among them.
    constexpr sampler around(filter::nearest, address::clamp_to_edge);
    float2 uv = at * invSize;
    float4 depths = sceneDepthTex.gather(around, uv);
    float4 codes = sceneSpanTex.gather(around, uv, int2(0), component::y);
    float2 first = floor(at - 0.5);
    float4 there = max(float4(dot(unprojectRow, float4(first + float2(0.0, 1.0), depths.x, 1.0)),
                              dot(unprojectRow, float4(first + float2(1.0, 1.0), depths.y, 1.0)),
                              dot(unprojectRow, float4(first + float2(1.0, 0.0), depths.z, 1.0)),
                              dot(unprojectRow, float4(first, depths.w, 1.0))), 0.0);
    if (any(abs(there - w) > 0.02 * w) || any(codes > 0.5)) return middle;
    return uv;
}

/// Walks a solid body's exiting ray through the scene-behind layer to the first
/// point where it meets what the frame drew, in the layer's own pixels: the screen
/// path runs from the exit point's pixel toward the vanishing point of the ray's
/// direction, one pixel at a time along its longer axis, so no pixel the ray
/// crosses goes untested. (A walk that samples the path every so many pixels
/// misses a ray that dips behind a surface and comes out again between two
/// samples, which happens along the edge of everything seen through the body, and
/// that edge comes out ragged.) One over the depth is linear along the path, so
/// every step is perspective-exact. At each pixel the ray covers a span of depth,
/// from where it enters the pixel to where it leaves:
///
/// - leaving in front of the layer, the ray is still in the open, and this is the
///   last pixel it was seen in front of;
/// - leaving behind the pixel's nearest point, having entered no deeper than the
///   surface in the pixel runs, the ray has met that surface. The layer's depth
///   is one number a pixel, the nearest sample, and that is the whole surface
///   only where it faces the camera: one seen along its length (the side of a
///   box, a floor toward the horizon) falls away by several percent inside the
///   pixel. `sceneSpanTex` holds how far (`ollin_scene_depth_spans`, measured from
///   the layer's depth samples before they were resolved to one);
/// - entering deeper than that, the ray has still met the surface where it
///   carries on from the pixel before, in front of which the ray still was: the
///   two pixels hold one surface when the far end of this one stands within 2%
///   of that one's depth;
/// - entering deeper than all of that, the ray has passed *behind* a silhouette,
///   and it carries on, meeting nothing, until a pixel finds it in front again.
///
/// What the ray shows where it met the layer is `ollin_scene_meeting_read`'s to
/// say: the point itself where the pixels around it are one surface, and a whole
/// pixel of that surface where they are not.
///
/// The far plane is a surface like any other, so a ray that reaches it reads the
/// frame's own backdrop, the way a thin wall does. A ray that goes behind something
/// and never comes out again ends hidden from the camera, so it reads the last
/// pixel it was still in front of, the nearest thing the frame knows, at that
/// pixel's center (a point off the center on a silhouette would blend the occluder
/// in). Two refusals, returned as w = 0 (the environment shows instead): a pixel
/// on the path nearer than the glass fragment itself, which the ray cannot have
/// reached, and a ray that leaves the frame with nothing met. Something between
/// the surface and the exit (a figure inside a snow globe) is accepted at the exit
/// pixel, where the exit point already saw it. Returns (uv, 0, 1) on a read.
///
/// Reading every pixel of a long path would cost a read a pixel, so the walk
/// carries a table (`sceneBoundsTex`, `ollin_scene_depth_bounds`): for each block
/// of pixels, and each region of blocks, a plane no pixel of it stands nearer
/// than, and the depth of its farthest pixel. A ray in the open is in front of
/// every pixel for as long as it is in front of that plane, and both are straight
/// lines along the path, so one read says how many steps of the block the walk can
/// pass over: all of them, or the ones before the ray reaches the plane. A ray
/// behind something passes over a block it enters already farther than everything
/// in it. A region is asked first, then its blocks, then the pixels of a block
/// that could not be passed over. The table only ever saves reads: the walk
/// decides what the pixel-by-pixel walk decides (`light.sceneBehind.w` switches
/// the table off, and a test draws the two side by side). The comparisons lean a
/// hundred thousandth toward looking closer, so a depth that rounds differently in
/// the table than in the walk cannot pass a pixel over. `OLLIN_SCENE_WALK_READS`
/// bounds the reads; a ray that spends them reads the last pixel it stood in
/// front of.
static inline float4 ollin_scene_march(float2 uv0, float zExit, float4 vanishClip, float3 worldPos,
                                       constant OllinLighting &light,
                                       depth2d<float> sceneDepthTex,
                                       texture2d<float> sceneBoundsTex,
                                       texture2d<float> sceneSpanTex) {
    // One over a depth, everywhere below: the glass fragment's, the exit point's.
    float wFront = 1.0 / (light.sceneViewProjection * float4(worldPos, 1.0)).w;
    float w0 = 1.0 / zExit;
    uint2 dims = uint2(sceneDepthTex.get_width(), sceneDepthTex.get_height());
    float2 size = float2(dims);
    float2 invSize = 1.0 / size;
    float4x4 inv = light.sceneInverseViewProjection;
    float4 unprojectRow = ollin_layer_unproject_row(
        float4(inv[0][3], inv[1][3], inv[2][3], inv[3][3]), invSize);

    // The exit point's own pixel.
    float2 P0 = uv0 * size;
    if (any(P0 < 0.0) || any(P0 >= size)) return float4(0.0);   // off the frame: nothing to read
    float wHere = ollin_layer_inverse_depth(uint2(P0), unprojectRow, sceneDepthTex);
    if (wHere > wFront) return float4(0.0);                   // in front of the glass: unknown
    if (wHere > w0) return float4(uv0, 0.0, 1.0);             // inside the body: the exit's own read

    float2 uvV = float2(vanishClip.x / vanishClip.w * 0.5 + 0.5,
                        0.5 - vanishClip.y / vanishClip.w * 0.5);
    float2 path = (uvV - uv0) * size;                         // to the vanishing point, in pixels
    float major = max(abs(path.x), abs(path.y));
    // A ray heading straight away from the camera never leaves the exit pixel: it
    // meets whatever that pixel holds.
    if (!(major >= 1.0)) return float4(uv0, 0.0, 1.0);
    float2 stepPx = path / major;                             // one step: a pixel on the longer axis
    float2 Pend = P0 + path;
    int last = int(min(ceil(major), 1e9));                    // the step that sits at infinity
    float wStep = w0 / major;                                 // what a step takes off the ray's 1/depth
    // The way out of a cell, in steps: the wall ahead on each axis over the step.
    float2 ahead = step(0.0, stepPx);
    float2 perStep = float2(stepPx.x != 0.0 ? 1.0 / stepPx.x : 0.0,
                            stepPx.y != 0.0 ? 1.0 / stepPx.y : 0.0);

    bool skips = light.sceneBehind.w == 0.0;
    int reads = skips ? OLLIN_SCENE_WALK_READS : 4096;
    uint blockRows = (dims.y + OLLIN_SCENE_BLOCK - 1) / OLLIN_SCENE_BLOCK;
    float2 askedRegion = float2(-1.0), askedBlock = float2(-1.0);   // looked into already
    float2 lastFront = uv0;
    float wPrev = wHere;                                      // the layer at the pixel before
    bool prevKnown = true;
    bool behind = false;                                      // traveling behind something it passed
    int i = 1;
    for (int read = 0; read < reads; ++read) {
        if (i > last) return float4(lastFront, 0.0, 1.0);     // past the vanishing point, hidden
        float at = float(i);
        float2 P = i < last ? P0 + stepPx * at : Pend;
        if (any(P < 0.0) || any(P >= size)) return float4(0.0);   // left the frame with nothing met
        // The ray's 1/depth where it leaves this pixel, half a step on.
        float wLeaving = max(w0 - (at + 0.5) * wStep, 0.0);

        // A region or a block this pixel opens, not yet looked into: how much of
        // it can the ray pass over?
        float2 region = floor(P * (1.0 / float(OLLIN_SCENE_REGION)));
        float2 block = floor(P * (1.0 / float(OLLIN_SCENE_BLOCK)));
        // (Never for the step at infinity, which stands off the path's even steps
        // and is always read as a pixel.)
        bool asks = skips && i < last;
        bool asksRegion = asks && any(region != askedRegion);
        if (asksRegion || (asks && any(block != askedBlock))) {
            float side = asksRegion ? float(OLLIN_SCENE_REGION) : float(OLLIN_SCENE_BLOCK);
            float2 cell = asksRegion ? region : block;
            // The last step still inside the cell: the path's way out of it, in
            // steps, checked against the cell so rounding cannot reach past it.
            float2 toWall = ((cell + ahead) * side - P0) * perStep;
            if (stepPx.x == 0.0) toWall.x = 1e30;
            if (stepPx.y == 0.0) toWall.y = 1e30;
            int through = max(int(min(min(toWall.x, toWall.y), float(last - 1))), i);
            if (through > i && any(floor((P0 + stepPx * float(through)) / side) != cell)) through -= 1;
            // (a, b, c): no pixel of the cell is nearer than a x + b y + c, in
            // 1/depth, x and y counted from the cell's first pixel. w: its farthest.
            float4 bound = sceneBoundsTex.read(uint2(uint(cell.x),
                                                     uint(cell.y) + (asksRegion ? blockRows : 0u)));
            float lean = abs(bound.x) + abs(bound.y);
            bool spent = true;                                // nothing more to ask of this cell
            if (!behind) {
                // In front of the plane where it leaves each pixel, for as many
                // steps as that holds. The plane is read anywhere in a pixel, so
                // it is raised by what it can gain across half of one.
                float2 local = P - (cell * side + 0.5);
                float plane = dot(bound.xy, local) + bound.z + 0.5 * lean
                    + 1e-5 * (abs(bound.z) + side * lean);
                float clear = wLeaving - plane;               // at this step
                float loses = wStep + dot(bound.xy, stepPx);  // what a step takes off it
                if (clear >= 0.0) {
                    int to = through;
                    if (loses > 0.0) to = min(through, i + int(min(clear / loses, 1e9)));
                    if (to > i && clear - float(to - i) * loses < 0.0) to -= 1;
                    spent = to < through;
                    lastFront = (floor(P0 + stepPx * float(to)) + 0.5) * invSize;
                    prevKnown = false;
                    i = to + 1;
                }
            } else {
                // Behind everything in the cell on the way into it, and nothing in
                // the cell stands in front of the glass.
                float nearest = bound.z + (side - 1.0) * (max(bound.x, 0.0) + max(bound.y, 0.0));
                if (wLeaving * 1.00001 < bound.w && nearest <= wFront) {
                    spent = false;
                    i = through + 1;
                }
            }
            if (spent) {
                if (asksRegion) askedRegion = region; else askedBlock = block;
            }
            continue;
        }

        // This pixel, and the span of depth the ray covers across it.
        uint2 px = uint2(P);
        float w = ollin_layer_inverse_depth(px, unprojectRow, sceneDepthTex);
        if (w > wFront) return float4(0.0);                   // in front of the glass: unknown
        if (wLeaving >= w) {
            lastFront = (float2(px) + 0.5) * invSize;
            behind = false;
        } else if (!behind) {
            // Leaving behind the pixel's nearest point. The ray has met the surface
            // if it entered no deeper than the surface itself runs in the pixel
            // (`own.x`, the share of its 1/depth the pixel's surface spans: next
            // to nothing for a face seen square on, several percent for one seen
            // along its length).
            float wEntering = w0 - (at - 0.5) * wStep;
            float2 own = sceneSpanTex.read(px).rg;
            float ends = w * (1.0 - own.x);
            bool met = wEntering >= ends;
            if (!met) {
                // Deeper than that, it has still met the surface where the surface
                // carries on from the pixel before, the ray having been in front of
                // that one: the far end here within 2% of the depth there. A jump
                // between the two is a silhouette the ray passed behind.
                if (!prevKnown) {
                    wPrev = ollin_layer_inverse_depth(uint2(P0 + stepPx * (at - 1.0)),
                                                      unprojectRow, sceneDepthTex);
                }
                met = wPrev >= 0.98 * ends;
            }
            if (met) {
                // The point along the span where the ray is at the layer's depth,
                // or the point it entered at for a ray that came in under it.
                float at0 = clamp((1.0 - w * zExit) * major, at - 0.5, min(at + 0.5, major));
                return float4(ollin_scene_meeting_read(px, P0 + stepPx * at0, w, own.y, dims,
                                                       unprojectRow, sceneDepthTex, sceneSpanTex),
                              0.0, 1.0);
            }
            behind = true;
        }
        wPrev = w;
        prevKnown = true;
        i += 1;
    }
    return float4(lastFront, 0.0, 1.0);
}

static inline float4 ollin_scene_refraction_at(float3 worldPos, float3 n, float3 viewDir,
                                               constant OllinMaterial &mat, float ior,
                                               constant OllinLighting &light,
                                               texture2d<float> sceneTex,
                                               depth2d<float> sceneDepthTex,
                                               texture2d<float> sceneBoundsTex,
                                               texture2d<float> sceneSpanTex) {
    constexpr sampler sceneSamp(filter::linear, mip_filter::linear, address::clamp_to_edge);
    float etaIR = 1.0 / ior;
    float rough = clamp((float)mat.roughness, 0.0, 1.0);
    rough = mix(rough, 0.0, saturate(etaIR * 3.0 - 2.0));
    float3 exitPos = worldPos;
    float3 dir = -viewDir;                             // thin wall: exit parallel to the view
    float span = 0.0;
    if (mat.thickness > 0.0) {
        float3 rr = refract(-viewDir, n, etaIR);
        float NoR = dot(n, rr);                        // negative heading in
        span = mat.thickness * -NoR;                   // the analytic interior span
        exitPos = worldPos + rr * span;                // where that walk leaves the body
        float3 n1 = normalize(NoR * rr - n * 0.5);     // curvature-blended exit normal
        dir = refract(rr, n1, ior);                    // the second bend, on the way out
        if (length_squared(dir) < 1e-6) dir = rr;      // total internal reflection: carry on
    }
    float4 clip = light.sceneViewProjection * float4(exitPos, 1.0);
    if (clip.w <= 0.0) return float4(0.0);             // behind the camera: nothing to read
    float2 uv = float2(clip.x / clip.w * 0.5 + 0.5, 0.5 - clip.y / clip.w * 0.5);
    if (mat.thickness > 0.0) {
        // `clip.w` is the view depth under a perspective projection, and the same
        // product on a direction is that direction's rate of view depth per unit
        // traveled. A ray running across the view (or an orthographic camera, whose
        // w is 1 everywhere) has no rate to divide by and keeps the exit point's read.
        float zExit = clip.w;
        float4 vc = light.sceneViewProjection * float4(dir, 0.0);
        float rate = vc.w;
        if (rate > 1e-4) {
            float4 r = ollin_scene_march(uv, zExit, vc, worldPos, light, sceneDepthTex, sceneBoundsTex,
                                         sceneSpanTex);
            if (r.w <= 0.0) return float4(0.0);
            uv = r.xy;
        }
    }
    // How much of the frame the read is inside: full in the middle, easing away across
    // the border band, zero outside. `smoothstep` on the distance to the nearest edge.
    float edge = max(light.sceneBehind.z, 1e-4);
    float2 d = min(uv, 1.0 - uv);
    float coverage = smoothstep(0.0, edge, min(d.x, d.y));
    if (coverage <= 0.0) return float4(0.0);
    float3 t = sceneTex.sample(sceneSamp, saturate(uv), level(rough * light.sceneBehind.y)).rgb;
    if (span > 0.0 && mat.attenuation.w > 0.0)
        t *= pow(mat.attenuation.rgb, span / mat.attenuation.w);
    return float4(t, coverage);
}

static inline float4 ollin_scene_refraction(float3 worldPos, float3 n, float3 viewDir,
                                            constant OllinMaterial &mat,
                                            constant OllinLighting &light,
                                            texture2d<float> sceneTex,
                                            depth2d<float> sceneDepthTex,
                                            texture2d<float> sceneBoundsTex,
                                            texture2d<float> sceneSpanTex) {
    if (mat.dispersion <= 0.0)
        return ollin_scene_refraction_at(worldPos, n, viewDir, mat, mat.ior, light,
                                         sceneTex, sceneDepthTex, sceneBoundsTex, sceneSpanTex);
    // A prism: one march per channel, each along its own exit ray. The middle of the
    // spectrum decides whether the read stands at all (its coverage is the pixel's),
    // and a side channel whose own ray was refused reads where the green one did,
    // so a fringe never punches a hole in the body.
    float3 iors = ollin_channel_iors(mat);
    float4 g = ollin_scene_refraction_at(worldPos, n, viewDir, mat, iors.g, light,
                                         sceneTex, sceneDepthTex, sceneBoundsTex, sceneSpanTex);
    if (g.w <= 0.0) return float4(0.0);
    float4 r = ollin_scene_refraction_at(worldPos, n, viewDir, mat, iors.r, light,
                                         sceneTex, sceneDepthTex, sceneBoundsTex, sceneSpanTex);
    float4 b = ollin_scene_refraction_at(worldPos, n, viewDir, mat, iors.b, light,
                                         sceneTex, sceneDepthTex, sceneBoundsTex, sceneSpanTex);
    return float4(r.w > 0.0 ? r.r : g.r, g.g, b.w > 0.0 ? b.b : g.b, g.w);
}

// MARK: - Global illumination probes
//
// Real-time bounce light (`globalIllumination()`, ray-tracing devices): a uniform 3D grid
// of irradiance probes over the scene, each storing its spherical incoming light in a small
// octahedrally-mapped tile of a shared atlas (fragment texture 13) beside a matching
// mean-distance / mean-squared-distance tile (texture 14, at higher angular resolution)
// that makes the lookup visibility-aware. The renderer re-traces the probes every frame
// (`ollin_gi_trace`/`ollin_gi_blend_*` in ShaderGI.metal); the lit carriers sample them
// here. Written from the published probe-field technique (Techniques list); the sampling
// weights below are its four terms: trilinear cage x soft backface x a Chebyshev
// variance-shadow visibility test taken from a self-shadow-biased point, with small
// combined weights perceptually crushed so a barely-trusted probe cannot tint a leak in.
//
// Units: an irradiance texel stores (E/pi)^(1/5), the perceptual encoding that makes the
// hysteresis converge visually linearly; sampling decodes pow 2.5 per probe (leaving a
// gamma-2 tail so the weighted blend stays roughly perceptual) and squares the blended
// result back to linear. E/pi is the same convention as the IBL irradiance cube, so the
// sampled value drops into `diffuse = irradiance * base` unchanged. The texel's alpha is
// the probe's dimming slope in that direction (`ollin_gi_probe_slope`), which carries a
// read back from where it stands to the surface it lights.

// Octahedral mapping, unit sphere <-> unit square: fold the lower hemisphere's pyramid
// out over the upper one's corners. The equal-ish-area parameterization the probe tiles
// store their spherical data in (simpler seams than a cube map).
static inline float2 ollin_gi_oct_encode(float3 v) {
    float2 p = v.xy * (1.0 / (abs(v.x) + abs(v.y) + abs(v.z)));
    if (v.z < 0.0) {
        p = (1.0 - abs(p.yx)) * float2(p.x >= 0.0 ? 1.0 : -1.0, p.y >= 0.0 ? 1.0 : -1.0);
    }
    return p * 0.5 + 0.5;
}

static inline float3 ollin_gi_oct_decode(float2 uv) {
    float2 p = uv * 2.0 - 1.0;
    float3 v = float3(p.x, p.y, 1.0 - abs(p.x) - abs(p.y));
    if (v.z < 0.0) {
        v.xy = (1.0 - abs(v.yx)) * float2(v.x >= 0.0 ? 1.0 : -1.0, v.y >= 0.0 ? 1.0 : -1.0);
    }
    return normalize(v);
}

// The atlas UV of `dir` inside probe `probeIndex`'s tile. `interior` is the tile's
// payload width (8 irradiance / 16 depth); each tile adds a 1-texel gutter on every side
// whose texels the blend passes fill with the octahedrally-wrapped interior values, so
// this plain bilinear sample filters correctly across tile seams. The tiles-per-row
// derives from the atlas's own width (the layout constant lives nowhere else).
static inline float2 ollin_gi_atlas_uv(int probeIndex, float3 dir, int interior,
                                       texture2d<float> atlas) {
    int tile = interior + 2;
    int perRow = max(int(atlas.get_width()) / tile, 1);
    float2 corner = float2((probeIndex % perRow) * tile, (probeIndex / perRow) * tile);
    float2 inTile = ollin_gi_oct_encode(dir) * float(interior) + 1.0;
    return (corner + inTile) / float2(atlas.get_width(), atlas.get_height());
}

// One read of a probe volume at a lit surface point: the eight surrounding probes, each
// weighted by trilinear position x soft backface (a wrap term, never zero, so the cage
// can't collapse) x the Chebyshev visibility test against the probe's stored distance
// moments. The visibility query runs from a point offset off the surface along the
// normal and toward the viewer (`bias`, the precomputed self-shadow bias) because the
// variance is largest exactly at the surface. `phase` is the infinite-scroll wrap of a
// camera cascade: grid coordinate g stores into physical tile (g + phase) mod counts
// inside the `probeBase` atlas slot, so a stationary world lattice point keeps its texel
// as the window scrolls (zero for the scene-fitted volume). Returns E/pi un-scaled by the
// intensity dial, plus where the read stands (the probes' positions under the same
// weights, which is where a field changing linearly would give the value read), the
// share of the cage's trilinear weight whose probes see the point (`open`), and the
// probes' dimming slopes under the same weights (`slope`, the irradiance atlas's alpha;
// see `ollin_gi_sample_volume`).
struct OllinGIGather {
    float3 irradiance;
    float3 at;
    float weight;
    float open;
    float slope;
};

static inline OllinGIGather ollin_gi_gather(float3 worldPos, float3 n, float3 viewDir,
                                            float3 origin, float3 spacing, int3 counts,
                                            int3 phase, int probeBase, float bias,
                                            texture2d<float> giIrradiance,
                                            texture2d<float> giDepth,
                                            texture2d<float> giProbeOffsets) {
    constexpr sampler giSamp(filter::linear, address::clamp_to_edge);
    float3 biased = worldPos + (n * 0.2 + viewDir * 0.8) * bias;
    float3 grid = (biased - origin) / spacing;
    int3 base = clamp(int3(floor(grid)), int3(0), max(counts - 2, int3(0)));
    float3 t = clamp(grid - float3(base), 0.0, 1.0);
    float3 sum = float3(0.0);
    float3 at = float3(0.0);
    float wsum = 0.0;
    float open = 0.0;
    float slope = 0.0;
    for (int i = 0; i < 8; i++) {
        int3 off = int3(i & 1, (i >> 1) & 1, (i >> 2) & 1);
        int3 g = min(base + off, counts - 1);
        int3 wrapped = (g + phase) % counts;
        int probe = probeBase + wrapped.x + wrapped.y * counts.x
                  + wrapped.z * counts.x * counts.y;
        // The cage and trilinear come from the unmoved grid; the probe's world
        // position (for the direction, backface, and visibility terms) honors its
        // relocation offset, matching where its rays were actually traced from.
        float3 probePos = origin + float3(g) * spacing
                        + giProbeOffsets.read(uint2(uint(probe), 0u)).xyz;
        // Soft backface: a probe behind the tangent plane fades, never to zero.
        float wrap = (dot(normalize(probePos - worldPos), n) + 1.0) * 0.5;
        float w = wrap * wrap + 0.2;
        // Chebyshev visibility from the biased point (variance shadow mapping over the
        // probe's mean / mean-squared distance in this direction), cubed to sharpen,
        // floored at 0.05 so a fully "shadowed" probe still steadies the blend.
        float3 toBiased = biased - probePos;
        float dist = length(toBiased);
        float2 moments = giDepth.sample(giSamp,
            ollin_gi_atlas_uv(probe, toBiased / max(dist, 1e-6), 16, giDepth)).rg;
        float seen = 1.0;
        if (dist > moments.x) {
            float variance = abs(moments.y - moments.x * moments.x) + 1e-6;
            float delta = dist - moments.x;
            float cheb = variance / (variance + delta * delta);
            seen = cheb * cheb * cheb;
            w *= max(seen, 0.05);
        }
        w = max(w, 1e-6);
        // Perceptually crush small weights before the trilinear term: a barely-trusted
        // probe's residual leak is far more visible than the energy it carries.
        const float crush = 0.2;
        if (w < crush) { w *= (w * w) / (crush * crush); }
        float3 tri = mix(1.0 - float3(off), float3(off), t);
        float cage = tri.x * tri.y * tri.z;
        w *= max(cage, 1e-5);
        float4 probeIrr = giIrradiance.sample(giSamp,
            ollin_gi_atlas_uv(probe, n, 8, giIrradiance));
        sum += w * pow(probeIrr.rgb, 2.5);
        slope += w * probeIrr.a;
        at += w * probePos;
        wsum += w;
        open += cage * seen;
    }
    OllinGIGather r;
    r.weight = wsum;
    r.open = open;
    r.slope = wsum > 1e-6 ? slope / wsum : 0.0;
    if (wsum <= 1e-6) {
        r.irradiance = float3(0.0);
        r.at = worldPos;
        return r;
    }
    float3 irr = sum / wsum;
    r.irradiance = irr * irr;
    r.at = at / wsum;
    return r;
}

// How much dimmer the light is behind probe `p` than at it, per unit of distance along
// `n`, which a surface the probe stands in front of reads from it (zero or less; the
// irradiance blend stores it in the atlas's alpha beside each texel's light). The field
// is read a second time a cell further along `n` from the probe, and the change from the
// probe's own light `la` to that read is carried back: a first-order translational
// gradient (the irradiance-gradient technique, Techniques list) taken as a difference of
// two reads of the field rather than from one probe's rays. Only a dimming, since the
// bias it corrects runs one way (the weights favor the probes that see the room), and
// in reciprocal light, where a fall like the inverse square (from a lamp, or from a lit
// patch of any size) is convex, so the straight extension of the chord stops short of
// the true value instead of passing it. The second read is trusted only while the open
// run the probe sees along `n` (`reach`, its stored mean distance) reaches it, and while
// every probe around it sees it: one that stands past an occluder (above a table,
// beyond a glowing slab) measures the light of another space.
static inline float ollin_gi_probe_slope(float3 p, float3 n, float la, float reach,
                                         float3 origin, float3 spacing, int3 counts,
                                         int3 phase, int probeBase, float bias,
                                         texture2d<float> giIrradiance,
                                         texture2d<float> giDepth,
                                         texture2d<float> giProbeOffsets) {
    spacing = max(spacing, float3(1e-6));
    // One cell along the normal, measured in the grid's own units.
    float cell = 1.0 / length(n / spacing);
    OllinGIGather b = ollin_gi_gather(p + n * cell, n, n, origin, spacing, counts,
                                      phase, probeBase, bias,
                                      giIrradiance, giDepth, giProbeOffsets);
    // A second read that did not rise (clamped at the volume's edge, or pulled back by
    // its own weights) measures no slope.
    float rise = dot(b.at - p, n);
    float lb = dot(b.irradiance, float3(0.2126, 0.7152, 0.0722));
    if (b.weight <= 1e-6 || rise < 0.25 * cell || lb <= 1e-8) { return 0.0; }
    float trust = saturate((reach - rise) / (0.25 * cell) + 1.0)
                * saturate((b.open - 0.75) / 0.2);
    return trust * (min(la / lb, 1.0) - 1.0) / rise;
}

// A probe volume read at the surface itself. The weights that keep light from leaking
// through a wall also pull a read off the surface it lights: beside a wall, a floor, or
// a ceiling, the probes past it are weighed out, so the read stands at the row inside,
// up to a cell in front of the surface and nearer the room's light (left there, a ceiling
// reads 1.12 to 1.21 of a deep path trace). So the read is carried back the distance the
// surface lies behind where it stood, along the normal, by the probes' own dimming
// slopes (`ollin_gi_probe_slope`) under the read's weights. Only the normal's share of
// the offset is carried, since that is the share the weights bias (an offset along the
// surface is the cage's own, centered, error), and the dimming is at most half.
static inline float3 ollin_gi_sample_volume(float3 worldPos, float3 n, float3 viewDir,
                                            float3 origin, float3 spacing, int3 counts,
                                            int3 phase, int probeBase, float bias,
                                            texture2d<float> giIrradiance,
                                            texture2d<float> giDepth,
                                            texture2d<float> giProbeOffsets) {
    spacing = max(spacing, float3(1e-6));
    OllinGIGather a = ollin_gi_gather(worldPos, n, viewDir, origin, spacing, counts,
                                      phase, probeBase, bias,
                                      giIrradiance, giDepth, giProbeOffsets);
    float cell = 1.0 / length(n / spacing);
    float behind = clamp(dot(worldPos - a.at, n), -cell, 0.0);
    return a.irradiance / (1.0 + clamp(behind * a.slope, 0.0, 1.0));
}

// Sample the scene-fitted probe field at a lit surface point (the single-volume read
// every room-scale scene takes), scaled by the sketch's GI intensity; the caller
// multiplies by albedo.
static inline float3 ollin_gi_sample(float3 worldPos, float3 n, float3 viewDir,
                                     constant OllinLighting &light,
                                     texture2d<float> giIrradiance,
                                     texture2d<float> giDepth,
                                     texture2d<float> giProbeOffsets) {
    return ollin_gi_sample_volume(worldPos, n, viewDir, light.giOrigin.xyz,
                                  light.giSpacing.xyz, int3(light.giCounts.xyz),
                                  int3(0), 0, light.giCounts.w,
                                  giIrradiance, giDepth, giProbeOffsets)
         * light.giSpacing.w;
}

// A cascade table entry's scroll phase, unpacked from its base-32 float.
static inline int3 ollin_gi_unpack_phase(float packed) {
    int p = int(packed + 0.5);
    return int3(p % 32, (p / 32) % 32, p / 1024);
}

// Sample the cascaded probe field: the finest camera cascade covering the point
// wins, fading over its outermost cell into the next coarser one (the ladder is
// nested by construction, so the blend partner always covers the band), with the
// scene-fitted volume (cascade 0, the `light.giOrigin` fields) the outermost
// fallback that covers every shaded point. While no camera cascades exist
// (`giCascadeInfo.x` <= 1, every room-scale scene) this is `ollin_gi_sample`.
static inline float3 ollin_gi_sample_cascaded(float3 worldPos, float3 n, float3 viewDir,
                                              constant OllinLighting &light,
                                              texture2d<float> giIrradiance,
                                              texture2d<float> giDepth,
                                              texture2d<float> giProbeOffsets) {
    int cascadeCount = int(light.giCascadeInfo.x);
    if (cascadeCount <= 1) {
        return ollin_gi_sample(worldPos, n, viewDir, light,
                               giIrradiance, giDepth, giProbeOffsets);
    }
    for (int c = cascadeCount - 2; c >= 0; c--) {
        constant OllinGICascade &cas = light.giCascades[c];
        float spacing = cas.spacingBase.x;
        float3 lo = cas.originBias.xyz;
        float3 span = (cas.countsPhase.xyz - 1.0) * spacing;
        // Inset from the window's nearest face in spacings: >= 1 well inside, 0 at
        // the face. The outermost cell is the blend band toward the next cascade.
        float3 inset = min(worldPos - lo, lo + span - worldPos) / spacing;
        float w = clamp(min(inset.x, min(inset.y, inset.z)), 0.0, 1.0);
        if (w <= 0.0) { continue; }
        float3 fine = ollin_gi_sample_volume(worldPos, n, viewDir, lo, float3(spacing),
                                             int3(cas.countsPhase.xyz),
                                             ollin_gi_unpack_phase(cas.countsPhase.w),
                                             int(cas.spacingBase.y), cas.originBias.w,
                                             giIrradiance, giDepth, giProbeOffsets);
        if (w >= 1.0) { return fine * light.giSpacing.w; }
        float3 coarse;
        if (c > 0) {
            constant OllinGICascade &next = light.giCascades[c - 1];
            coarse = ollin_gi_sample_volume(worldPos, n, viewDir, next.originBias.xyz,
                                            float3(next.spacingBase.x),
                                            int3(next.countsPhase.xyz),
                                            ollin_gi_unpack_phase(next.countsPhase.w),
                                            int(next.spacingBase.y), next.originBias.w,
                                            giIrradiance, giDepth, giProbeOffsets);
        } else {
            coarse = ollin_gi_sample_volume(worldPos, n, viewDir, light.giOrigin.xyz,
                                            light.giSpacing.xyz, int3(light.giCounts.xyz),
                                            int3(0), 0, light.giCounts.w,
                                            giIrradiance, giDepth, giProbeOffsets);
        }
        return mix(coarse, fine, w) * light.giSpacing.w;
    }
    return ollin_gi_sample_volume(worldPos, n, viewDir, light.giOrigin.xyz,
                                  light.giSpacing.xyz, int3(light.giCounts.xyz),
                                  int3(0), 0, light.giCounts.w,
                                  giIrradiance, giDepth, giProbeOffsets)
         * light.giSpacing.w;
}

// The image-based-lighting ambient for a physically-based surface: the split-sum
// approximation (Karis), gathering the environment's diffuse irradiance and its
// GGX-prefiltered specular reflection, recombined through the BRDF integration LUT. Added
// by the lit mesh fragments on top of `meshLitColor`'s direct lighting when an environment
// is set (`light.iblEnabled`) and the material is physically-based (shading model 3). The
// three textures are the baked irradiance cube, the prefiltered specular mip-cube, and the
// 2D BRDF LUT. `base` is the linear albedo. A transmissive material swaps its diffuse
// term for the refracted view through the body (`ollin_env_refraction`, upgraded to the
// traced scene under ray-traced reflections), tinted by the albedo and weighted by the
// energy the specular lobe leaves over. With the probe field active (`light.giOrigin.w`),
// the diffuse irradiance comes from the probes instead of the environment cube: the
// probes already integrate the environment through their miss rays, occlusion included,
// so the swap is strictly more correct (the specular prefilter is untouched, GI being
// diffuse-only). Written from the published technique (README Techniques list).
static inline float3 ollin_pbr_ibl_ambient(float3 base, float3 n, float3 viewDir,
                                           constant OllinMaterial &mat,
                                           constant OllinLighting &light,
                                           texturecube<float> irradianceTex,
                                           texturecube<float> prefilterTex,
                                           texture2d<float> brdfTex,
                                           // The sheen directional-albedo LUT (texture 12),
                                           // read only when the material carries sheen.
                                           texture2d<float> sheenLUT
#if OLLIN_RT_SHADOWS
                                           // The reflection trace's inputs (see ollin_rt_reflection):
                                           // the world position + the caster accel + the flat mesh
                                           // buffer + its per-geometry base-vertex offsets. Inert
                                           // unless `light.rtReflections != 0`. `deferredReflection`
                                           // is the pre-traced screen-space sample (premultiplied
                                           // radiance, alpha = hit coverage) the caller read when
                                           // `light.rtReflectionDeferred` is set; zero otherwise.
                                           // `ltcAmp` feeds the hit shade's exact area-light diffuse.
                                           , float3 worldPos,
                                           instance_acceleration_structure reflAccel,
                                           thread OllinRayQuery &q,
                                           const device OllinMeshVertex *meshVerts,
                                           const device uint *meshGeoOffsets,
                                           float4 deferredReflection,
                                           texture2d<float> ltcAmp,
                                           // The light-shaping arrays, so a shaped light's
                                           // pattern survives into the inline hit shade.
                                           texture2d_array<float> iesProfiles,
                                           texture2d_array<float> cookies,
                                           // The probe-sampled bounce irradiance (display-
                                           // linear), pre-sampled by the carrier; replaces
                                           // the irradiance-cube diffuse when the probe
                                           // field is active (`light.giOrigin.w`).
                                           float3 giIrradiance,
                                           // The probe atlases themselves, for the traced
                                           // reflection/refraction hit shades (a surface
                                           // seen in a mirror samples the field at the
                                           // *hit*, not at this fragment). Never sampled
                                           // while the field is inactive.
                                           texture2d<float> giIrradianceTex,
                                           texture2d<float> giDepthTex,
                                           texture2d<float> giOffsetsTex
#endif
                                           // The per-vertex tangent basis (xyz +
                                           // handedness w) from a pipeline that has
                                           // one; zero derives a stable world frame.
                                           // Read only under anisotropy.
                                           , float4 tangent = float4(0.0)
#if OLLIN_RT_SHADOWS
                                           // A caller whose body the acceleration structure
                                           // doesn't hold (a marched field) supplies its own
                                           // far interface for the transmission walk; see
                                           // `ollin_rt_refraction`. Zero on every mesh path,
                                           // which traces its exit as before.
                                           , float4 bodyExit = float4(0.0)
                                           , float3 bodyExitNormal = float3(0.0)
#endif
                                           // The screen-space read of the scene behind a
                                           // transmissive surface (`sceneThroughGlass()`), taken
                                           // by the caller because only it holds this fragment's
                                           // world position on every GPU: rgb = the linear
                                           // radiance found there, a = how much of it to trust
                                           // (0 outside the frame, and 0 whenever the feature is
                                           // off, which leaves the environment path untouched).
                                           , float4 sceneBehind = float4(0.0)
                                           // This pixel's normal-distribution filter
                                           // kernel (α² units); 0 leaves the environment
                                           // reads below exactly as they were.
                                           , float roughKernel = 0.0
                                           ) {
    constexpr sampler cubeSamp(filter::linear, mip_filter::linear, address::clamp_to_edge);
    constexpr sampler lutSamp(filter::linear, address::clamp_to_edge);
    float NoV = max(dot(n, viewDir), 1e-4);
    float rough = ollin_ndf_filtered(clamp((float)mat.roughness, 0.045, 1.0), roughKernel);
    float3 R = reflect(-viewDir, n);
    // Anisotropy bends the base lobe's gather direction toward the surface's tangent
    // plane (the bent-normal trick), so the stretched highlight reads the environment
    // the way the streak reflects it. Only the base lobe follows: the coat and sheen
    // keep the plain mirror direction below (`Rmirror`), their lobes being isotropic,
    // though under ray-traced reflections the coat reuses the traced (bent) radiance,
    // the same single-trace tradeoff it already takes on roughness. Strength 0 never
    // enters, and `Rmirror == R` keeps every non-anisotropic frame byte-identical.
    float3 Rmirror = R;
    if (mat.anisotropy.x != 0.0) {
        float3 anT, anB;
        ollin_aniso_frame(n, tangent, mat, anT, anB);
        float3 dir = (mat.anisotropy.x >= 0.0) ? anB : anT;
        float3 bentT = cross(dir, viewDir);
        float3 bentN = cross(bentT, dir);
        float bend = abs(mat.anisotropy.x) * saturate(5.0 * rough);
        R = reflect(-viewDir, normalize(mix(n, normalize(bentN), bend)));
    }
    // Spin the sample directions about Y by the environment rotation.
    float cs = cos(light.iblRotation), sn = sin(light.iblRotation);
    float3x3 rot = float3x3(float3(cs, 0.0, -sn), float3(0.0, 1.0, 0.0), float3(sn, 0.0, cs));
    // Normal-incidence reflectance comes packed from the material's IOR (bit-equal to
    // the old hard-coded 0.04 at the default 1.5). Under a clear coat the base's
    // reflectance re-derives for the film interface, blended by the coat intensity.
    float3 F0 = mix(float3(mat.f0), base, mat.metallic);
    if (mat.clearcoat > 0.0) F0 = mix(F0, ollin_pbr_coat_f0(F0), mat.clearcoat);
    // A thin film reflects the surroundings in its own colors, so the whole lobe (and
    // the energy it leaves for the body under it) uses the film's reflectance here.
    if (mat.thinFilm > 0.0) {
        F0 = ollin_pbr_film_f0(F0, NoV, mat.thinFilm, mat.thinFilmThickness, mat.thinFilmIor);
    }
    float3 irradiance = irradianceTex.sample(cubeSamp, rot * n).rgb;
#if OLLIN_RT_SHADOWS
    // Probe-field bounce light stands in for the environment's diffuse irradiance (the
    // probes integrate that environment themselves, with the scene's occlusion and its
    // bounced light on top). Pre-divided by the IBL exposure because this whole ambient
    // scales by it on return; the probes store display-linear radiance.
    if (light.giOrigin.w > 0.0) { irradiance = giIrradiance / max(light.iblIntensity, 1e-3); }
#endif
    float3 diffuse = irradiance * base;
    float3 prefiltered = prefilterTex.sample(cubeSamp, rot * R, level(rough * light.iblMaxMip)).rgb;
#if OLLIN_RT_SHADOWS
    // Trade the environment reflection for a traced reflection of the actual scene (the
    // environment remains the miss fallback) when ray-traced reflections are on. The
    // deferred form composites the pre-traced screen-space sample: premultiplied hit
    // radiance over the environment by the accumulated hit coverage, so a temporally
    // converged reflection edge blends smoothly between scene and sky, then the same
    // primary-roughness glossy blend as the inline path (identical when coverage is 0/1).
    if (ollin_rt_reflects(light)) {
        if (light.rtReflectionDeferred != 0) {
            float3 hit = deferredReflection.rgb + prefiltered * (1.0 - deferredReflection.a);
            // A lobe-traced layer already carries the spread this surface's roughness
            // calls for, so it stands on its own up to the ceiling the sketch asked for
            // and hands over to the environment across the last fifth of the way there.
            // Without one, a single ray cannot blur, so the mirror has to fade out early.
            if (light.rtReflectionGloss > 0.0) {
                float g = light.rtReflectionGloss;
                prefiltered = mix(hit, prefiltered, smoothstep(g * 0.8, g, rough));
            } else {
                prefiltered = mix(hit, prefiltered, smoothstep(0.12, 0.55, rough));
            }
        } else {
            prefiltered = ollin_rt_reflection(worldPos, n, R, rough, reflAccel, q, meshVerts,
                                              meshGeoOffsets, light, irradianceTex, prefilterTex,
                                              cubeSamp, rot, prefiltered, ltcAmp,
                                              iesProfiles, cookies, sheenLUT,
                                              giIrradianceTex, giDepthTex, giOffsetsTex);
        }
    }
#endif
    float2 brdf = brdfTex.sample(lutSamp, float2(NoV, rough)).rg;
    // Multiple scattering: the split-sum product is the single-scatter lobe alone,
    // which drops the light that bounces across more than one microfacet, so rough
    // metal darkens (a white-furnace probe kept 36% at roughness 1). The dropped
    // share Ems comes back through the cosine-weighted irradiance rather than the
    // mirror gather: light that has struck several microfacets leaves in a wide
    // lobe, not along R. Favg is the Fresnel averaged across those bounces, so a
    // colored metal saturates as it recovers. Exact in a uniform surround
    // (FssEss + FmsEms = 1 at F0 = 1), vanishing for smooth surfaces, and within a
    // hair of nothing for dielectrics. Written from the published technique
    // (README Techniques list).
    float3 FssEss = F0 * brdf.x + brdf.y;
    float Ems = 1.0 - saturate(brdf.x + brdf.y);
    float3 Favg = F0 + (float3(1.0) - F0) * (1.0 / 21.0);
    float3 FmsEms = Ems * FssEss * Favg / (float3(1.0) - Favg * Ems);
    float3 specular = prefiltered * FssEss + FmsEms * irradiance;
    // The body keeps what the lobe does not reflect: one minus the lobe's albedo at
    // this view, its multiple-scattering share included, so in a uniform field the
    // two shares sum to one at every angle and roughness (the published split, and
    // the transmission branch's weight below). Metals keep no body.
    float3 E = FssEss + FmsEms;
    float3 kD = (float3(1.0) - E) * (1.0 - mat.metallic);
    float3 diffusePart = kD * diffuse;
    // Transmission swaps the diffuse body for the view through it: the refracted
    // environment (or the traced scene), tinted by the albedo and weighted by the
    // energy the specular lobe leaves over. Metals transmit nothing. Inert at 0.
    float trans = mat.transmission * (1.0 - mat.metallic);
    if (trans > 0.0) {
        float3 Ft = ollin_env_refraction(n, viewDir, mat, light, prefilterTex, cubeSamp, rot);
        bool traced = false;
#if OLLIN_RT_SHADOWS
        if (ollin_rt_reflects(light)) {
            if (mat.dispersion > 0.0) {
                // A prism: one traced walk per channel, each at its own index.
                float3 iors = ollin_channel_iors(mat);
                float3 Fr = ollin_rt_refraction(worldPos, n, viewDir, mat, reflAccel, q, meshVerts,
                                                meshGeoOffsets, light, irradianceTex, prefilterTex,
                                                cubeSamp, rot, Ft, ltcAmp, iesProfiles, cookies, sheenLUT,
                                                giIrradianceTex, giDepthTex, giOffsetsTex,
                                                bodyExit, bodyExitNormal, iors.r);
                float3 Fg = ollin_rt_refraction(worldPos, n, viewDir, mat, reflAccel, q, meshVerts,
                                                meshGeoOffsets, light, irradianceTex, prefilterTex,
                                                cubeSamp, rot, Ft, ltcAmp, iesProfiles, cookies, sheenLUT,
                                                giIrradianceTex, giDepthTex, giOffsetsTex,
                                                bodyExit, bodyExitNormal, iors.g);
                float3 Fb = ollin_rt_refraction(worldPos, n, viewDir, mat, reflAccel, q, meshVerts,
                                                meshGeoOffsets, light, irradianceTex, prefilterTex,
                                                cubeSamp, rot, Ft, ltcAmp, iesProfiles, cookies, sheenLUT,
                                                giIrradianceTex, giDepthTex, giOffsetsTex,
                                                bodyExit, bodyExitNormal, iors.b);
                Ft = float3(Fr.r, Fg.g, Fb.b);
            } else {
                Ft = ollin_rt_refraction(worldPos, n, viewDir, mat, reflAccel, q, meshVerts,
                                         meshGeoOffsets, light, irradianceTex, prefilterTex,
                                         cubeSamp, rot, Ft, ltcAmp, iesProfiles, cookies, sheenLUT,
                                         giIrradianceTex, giDepthTex, giOffsetsTex,
                                         bodyExit, bodyExitNormal);
            }
            traced = true;
        }
#endif
        // Where the scene was not traced, the screen-space read of it stands in
        // (`sceneThroughGlass()`, every GPU), fading back into the refracted environment
        // wherever the lookup leaves the frame. A zero alpha (the feature off, or the
        // exit point off screen) leaves the environment exactly as it was. The read is
        // the frame's finished light, and this whole ambient is scaled by the
        // environment's intensity on the way out, so the read is divided by it first,
        // as the traced walk divides its own light.
        if (!traced && sceneBehind.a > 0.0)
            Ft = mix(Ft, sceneBehind.rgb / max(light.iblIntensity, 1e-3), sceneBehind.a);
        diffusePart = mix(diffusePart, Ft * (float3(1.0) - E) * base, trans);
    }
    float3 color = diffusePart + specular;
    // Sheen: its own broad prefiltered gather at the sheen roughness, weighted by the
    // directional albedo E, with the base scaled down by 1 - max(tint)·E to conserve
    // energy. The sheen lobe keeps the environment sample even under ray-traced
    // reflections: it's wide enough that the prefiltered env is the honest integral.
    float3 sheenTint = mat.sheenColor.rgb;
    if (sheenTint.x + sheenTint.y + sheenTint.z > 0.0) {
        float sheenRough = clamp((float)mat.sheenColor.w, 0.045, 1.0);
        float sheenE = sheenLUT.sample(lutSamp, float2(NoV, sheenRough)).r;
        float3 sheenRad = prefilterTex.sample(cubeSamp, rot * Rmirror,
                                              level(sheenRough * light.iblMaxMip)).rgb;
        color = color * (1.0 - max(sheenTint.x, max(sheenTint.y, sheenTint.z)) * sheenE)
              + sheenTint * (sheenE * sheenRad);
    }
    // Clear coat: a second, smoother gather along the same reflection ray, added by the
    // coat's view Fresnel, with everything beneath dimmed by what the coat reflected
    // away. Under ray-traced reflections the coat reuses the traced radiance (the same
    // mirror direction; the coat is usually the smoother lobe, so the traced scene is
    // the better answer than a second prefiltered env sample would be).
    if (mat.clearcoat > 0.0) {
        float coatRough = ollin_ndf_filtered(clamp((float)mat.clearcoatRoughness, 0.045, 1.0),
                                             roughKernel);
        float Fc = (0.04 + 0.96 * pow(1.0 - NoV, 5.0)) * mat.clearcoat;
#if OLLIN_RT_SHADOWS
        float3 coatRad = (ollin_rt_reflects(light))
            ? prefiltered
            : prefilterTex.sample(cubeSamp, rot * Rmirror, level(coatRough * light.iblMaxMip)).rgb;
#else
        float3 coatRad = prefilterTex.sample(cubeSamp, rot * Rmirror,
                                             level(coatRough * light.iblMaxMip)).rgb;
#endif
        color = color * (1.0 - Fc) + coatRad * Fc;
    }
    return color * light.iblIntensity;
}

// The surface-mapped twin of `ollin_pbr_ibl_ambient`: identical except the
// per-pixel `pxMetal`/`pxRough` replace every `mat.metallic`/`mat.roughness`
// read (the coat and sheen keep their own fields). The caller scales the whole
// returned ambient by the occlusion factor. KEPT IN SYNC BY HAND, like
// `meshLitColorMapped` above: edit the original, re-copy, re-substitute.
static inline float3 ollin_pbr_ibl_ambient_mapped(float3 base, float3 n, float3 viewDir,
                                           // Per-pixel metallic/roughness (finish x map).
                                           float pxMetal, float pxRough,
                                           constant OllinMaterial &mat,
                                           constant OllinLighting &light,
                                           texturecube<float> irradianceTex,
                                           texturecube<float> prefilterTex,
                                           texture2d<float> brdfTex,
                                           // The sheen directional-albedo LUT (texture 12),
                                           // read only when the material carries sheen.
                                           texture2d<float> sheenLUT
#if OLLIN_RT_SHADOWS
                                           // The reflection trace's inputs (see ollin_rt_reflection):
                                           // the world position + the caster accel + the flat mesh
                                           // buffer + its per-geometry base-vertex offsets. Inert
                                           // unless `light.rtReflections != 0`. `deferredReflection`
                                           // is the pre-traced screen-space sample (premultiplied
                                           // radiance, alpha = hit coverage) the caller read when
                                           // `light.rtReflectionDeferred` is set; zero otherwise.
                                           // `ltcAmp` feeds the hit shade's exact area-light diffuse.
                                           , float3 worldPos,
                                           instance_acceleration_structure reflAccel,
                                           thread OllinRayQuery &q,
                                           const device OllinMeshVertex *meshVerts,
                                           const device uint *meshGeoOffsets,
                                           float4 deferredReflection,
                                           texture2d<float> ltcAmp,
                                           // The light-shaping arrays, so a shaped light's
                                           // pattern survives into the inline hit shade.
                                           texture2d_array<float> iesProfiles,
                                           texture2d_array<float> cookies,
                                           // The probe-sampled bounce irradiance (display-
                                           // linear), pre-sampled by the carrier; replaces
                                           // the irradiance-cube diffuse when the probe
                                           // field is active (`light.giOrigin.w`).
                                           float3 giIrradiance,
                                           // The probe atlases themselves, for the traced
                                           // reflection/refraction hit shades (a surface
                                           // seen in a mirror samples the field at the
                                           // *hit*, not at this fragment). Never sampled
                                           // while the field is inactive.
                                           texture2d<float> giIrradianceTex,
                                           texture2d<float> giDepthTex,
                                           texture2d<float> giOffsetsTex
#endif
                                           // The per-vertex tangent basis (xyz +
                                           // handedness w) from a pipeline that has
                                           // one; zero derives a stable world frame.
                                           // Read only under anisotropy.
                                           , float4 tangent = float4(0.0)
#if OLLIN_RT_SHADOWS
                                           // A caller whose body the acceleration structure
                                           // doesn't hold (a marched field) supplies its own
                                           // far interface for the transmission walk; see
                                           // `ollin_rt_refraction`. Zero on every mesh path,
                                           // which traces its exit as before.
                                           , float4 bodyExit = float4(0.0)
                                           , float3 bodyExitNormal = float3(0.0)
#endif
                                           // The screen-space read of the scene behind a
                                           // transmissive surface (`sceneThroughGlass()`), taken
                                           // by the caller because only it holds this fragment's
                                           // world position on every GPU: rgb = the linear
                                           // radiance found there, a = how much of it to trust
                                           // (0 outside the frame, and 0 whenever the feature is
                                           // off, which leaves the environment path untouched).
                                           , float4 sceneBehind = float4(0.0)
                                           // This pixel's normal-distribution filter
                                           // kernel (α² units); 0 leaves the environment
                                           // reads below exactly as they were.
                                           , float roughKernel = 0.0
                                           ) {
    constexpr sampler cubeSamp(filter::linear, mip_filter::linear, address::clamp_to_edge);
    constexpr sampler lutSamp(filter::linear, address::clamp_to_edge);
    float NoV = max(dot(n, viewDir), 1e-4);
    float rough = ollin_ndf_filtered(clamp(pxRough, 0.045, 1.0), roughKernel);
    float3 R = reflect(-viewDir, n);
    // Anisotropy bends the base lobe's gather direction toward the surface's tangent
    // plane (the bent-normal trick), so the stretched highlight reads the environment
    // the way the streak reflects it. Only the base lobe follows: the coat and sheen
    // keep the plain mirror direction below (`Rmirror`), their lobes being isotropic,
    // though under ray-traced reflections the coat reuses the traced (bent) radiance,
    // the same single-trace tradeoff it already takes on roughness. Strength 0 never
    // enters, and `Rmirror == R` keeps every non-anisotropic frame byte-identical.
    float3 Rmirror = R;
    if (mat.anisotropy.x != 0.0) {
        float3 anT, anB;
        ollin_aniso_frame(n, tangent, mat, anT, anB);
        float3 dir = (mat.anisotropy.x >= 0.0) ? anB : anT;
        float3 bentT = cross(dir, viewDir);
        float3 bentN = cross(bentT, dir);
        float bend = abs(mat.anisotropy.x) * saturate(5.0 * rough);
        R = reflect(-viewDir, normalize(mix(n, normalize(bentN), bend)));
    }
    // Spin the sample directions about Y by the environment rotation.
    float cs = cos(light.iblRotation), sn = sin(light.iblRotation);
    float3x3 rot = float3x3(float3(cs, 0.0, -sn), float3(0.0, 1.0, 0.0), float3(sn, 0.0, cs));
    // Normal-incidence reflectance comes packed from the material's IOR (bit-equal to
    // the old hard-coded 0.04 at the default 1.5). Under a clear coat the base's
    // reflectance re-derives for the film interface, blended by the coat intensity.
    float3 F0 = mix(float3(mat.f0), base, pxMetal);
    if (mat.clearcoat > 0.0) F0 = mix(F0, ollin_pbr_coat_f0(F0), mat.clearcoat);
    // The film colors what the surroundings reflect off this surface (see the solid form).
    if (mat.thinFilm > 0.0) {
        F0 = ollin_pbr_film_f0(F0, NoV, mat.thinFilm, mat.thinFilmThickness, mat.thinFilmIor);
    }
    float3 irradiance = irradianceTex.sample(cubeSamp, rot * n).rgb;
#if OLLIN_RT_SHADOWS
    // Probe-field bounce light stands in for the environment's diffuse irradiance (the
    // probes integrate that environment themselves, with the scene's occlusion and its
    // bounced light on top). Pre-divided by the IBL exposure because this whole ambient
    // scales by it on return; the probes store display-linear radiance.
    if (light.giOrigin.w > 0.0) { irradiance = giIrradiance / max(light.iblIntensity, 1e-3); }
#endif
    float3 diffuse = irradiance * base;
    float3 prefiltered = prefilterTex.sample(cubeSamp, rot * R, level(rough * light.iblMaxMip)).rgb;
#if OLLIN_RT_SHADOWS
    // Trade the environment reflection for a traced reflection of the actual scene (the
    // environment remains the miss fallback) when ray-traced reflections are on. The
    // deferred form composites the pre-traced screen-space sample: premultiplied hit
    // radiance over the environment by the accumulated hit coverage, so a temporally
    // converged reflection edge blends smoothly between scene and sky, then the same
    // primary-roughness glossy blend as the inline path (identical when coverage is 0/1).
    if (ollin_rt_reflects(light)) {
        if (light.rtReflectionDeferred != 0) {
            float3 hit = deferredReflection.rgb + prefiltered * (1.0 - deferredReflection.a);
            // A lobe-traced layer already carries the spread this surface's roughness
            // calls for, so it stands on its own up to the ceiling the sketch asked for
            // and hands over to the environment across the last fifth of the way there.
            // Without one, a single ray cannot blur, so the mirror has to fade out early.
            if (light.rtReflectionGloss > 0.0) {
                float g = light.rtReflectionGloss;
                prefiltered = mix(hit, prefiltered, smoothstep(g * 0.8, g, rough));
            } else {
                prefiltered = mix(hit, prefiltered, smoothstep(0.12, 0.55, rough));
            }
        } else {
            prefiltered = ollin_rt_reflection(worldPos, n, R, rough, reflAccel, q, meshVerts,
                                              meshGeoOffsets, light, irradianceTex, prefilterTex,
                                              cubeSamp, rot, prefiltered, ltcAmp,
                                              iesProfiles, cookies, sheenLUT,
                                              giIrradianceTex, giDepthTex, giOffsetsTex);
        }
    }
#endif
    float2 brdf = brdfTex.sample(lutSamp, float2(NoV, rough)).rg;
    // Multiple scattering: the split-sum product is the single-scatter lobe alone,
    // which drops the light that bounces across more than one microfacet, so rough
    // metal darkens (a white-furnace probe kept 36% at roughness 1). The dropped
    // share Ems comes back through the cosine-weighted irradiance rather than the
    // mirror gather: light that has struck several microfacets leaves in a wide
    // lobe, not along R. Favg is the Fresnel averaged across those bounces, so a
    // colored metal saturates as it recovers. Exact in a uniform surround
    // (FssEss + FmsEms = 1 at F0 = 1), vanishing for smooth surfaces, and within a
    // hair of nothing for dielectrics. Written from the published technique
    // (README Techniques list).
    float3 FssEss = F0 * brdf.x + brdf.y;
    float Ems = 1.0 - saturate(brdf.x + brdf.y);
    float3 Favg = F0 + (float3(1.0) - F0) * (1.0 / 21.0);
    float3 FmsEms = Ems * FssEss * Favg / (float3(1.0) - Favg * Ems);
    float3 specular = prefiltered * FssEss + FmsEms * irradiance;
    // The body keeps what the lobe does not reflect: one minus the lobe's albedo at
    // this view, its multiple-scattering share included, so in a uniform field the
    // two shares sum to one at every angle and roughness (the published split, and
    // the transmission branch's weight below). Metals keep no body.
    float3 E = FssEss + FmsEms;
    float3 kD = (float3(1.0) - E) * (1.0 - pxMetal);
    float3 diffusePart = kD * diffuse;
    // Transmission swaps the diffuse body for the view through it: the refracted
    // environment (or the traced scene), tinted by the albedo and weighted by the
    // energy the specular lobe leaves over. Metals transmit nothing. Inert at 0.
    float trans = mat.transmission * (1.0 - pxMetal);
    if (trans > 0.0) {
        float3 Ft = ollin_env_refraction(n, viewDir, mat, light, prefilterTex, cubeSamp, rot);
        bool traced = false;
#if OLLIN_RT_SHADOWS
        if (ollin_rt_reflects(light)) {
            if (mat.dispersion > 0.0) {
                // A prism: one traced walk per channel, each at its own index.
                float3 iors = ollin_channel_iors(mat);
                float3 Fr = ollin_rt_refraction(worldPos, n, viewDir, mat, reflAccel, q, meshVerts,
                                                meshGeoOffsets, light, irradianceTex, prefilterTex,
                                                cubeSamp, rot, Ft, ltcAmp, iesProfiles, cookies, sheenLUT,
                                                giIrradianceTex, giDepthTex, giOffsetsTex,
                                                bodyExit, bodyExitNormal, iors.r);
                float3 Fg = ollin_rt_refraction(worldPos, n, viewDir, mat, reflAccel, q, meshVerts,
                                                meshGeoOffsets, light, irradianceTex, prefilterTex,
                                                cubeSamp, rot, Ft, ltcAmp, iesProfiles, cookies, sheenLUT,
                                                giIrradianceTex, giDepthTex, giOffsetsTex,
                                                bodyExit, bodyExitNormal, iors.g);
                float3 Fb = ollin_rt_refraction(worldPos, n, viewDir, mat, reflAccel, q, meshVerts,
                                                meshGeoOffsets, light, irradianceTex, prefilterTex,
                                                cubeSamp, rot, Ft, ltcAmp, iesProfiles, cookies, sheenLUT,
                                                giIrradianceTex, giDepthTex, giOffsetsTex,
                                                bodyExit, bodyExitNormal, iors.b);
                Ft = float3(Fr.r, Fg.g, Fb.b);
            } else {
                Ft = ollin_rt_refraction(worldPos, n, viewDir, mat, reflAccel, q, meshVerts,
                                         meshGeoOffsets, light, irradianceTex, prefilterTex,
                                         cubeSamp, rot, Ft, ltcAmp, iesProfiles, cookies, sheenLUT,
                                         giIrradianceTex, giDepthTex, giOffsetsTex,
                                         bodyExit, bodyExitNormal);
            }
            traced = true;
        }
#endif
        // Where the scene was not traced, the screen-space read of it stands in
        // (`sceneThroughGlass()`, every GPU), fading back into the refracted environment
        // wherever the lookup leaves the frame. A zero alpha (the feature off, or the
        // exit point off screen) leaves the environment exactly as it was. The read is
        // the frame's finished light, and this whole ambient is scaled by the
        // environment's intensity on the way out, so the read is divided by it first,
        // as the traced walk divides its own light.
        if (!traced && sceneBehind.a > 0.0)
            Ft = mix(Ft, sceneBehind.rgb / max(light.iblIntensity, 1e-3), sceneBehind.a);
        diffusePart = mix(diffusePart, Ft * (float3(1.0) - E) * base, trans);
    }
    float3 color = diffusePart + specular;
    // Sheen: its own broad prefiltered gather at the sheen roughness, weighted by the
    // directional albedo E, with the base scaled down by 1 - max(tint)·E to conserve
    // energy. The sheen lobe keeps the environment sample even under ray-traced
    // reflections: it's wide enough that the prefiltered env is the honest integral.
    float3 sheenTint = mat.sheenColor.rgb;
    if (sheenTint.x + sheenTint.y + sheenTint.z > 0.0) {
        float sheenRough = clamp((float)mat.sheenColor.w, 0.045, 1.0);
        float sheenE = sheenLUT.sample(lutSamp, float2(NoV, sheenRough)).r;
        float3 sheenRad = prefilterTex.sample(cubeSamp, rot * Rmirror,
                                              level(sheenRough * light.iblMaxMip)).rgb;
        color = color * (1.0 - max(sheenTint.x, max(sheenTint.y, sheenTint.z)) * sheenE)
              + sheenTint * (sheenE * sheenRad);
    }
    // Clear coat: a second, smoother gather along the same reflection ray, added by the
    // coat's view Fresnel, with everything beneath dimmed by what the coat reflected
    // away. Under ray-traced reflections the coat reuses the traced radiance (the same
    // mirror direction; the coat is usually the smoother lobe, so the traced scene is
    // the better answer than a second prefiltered env sample would be).
    if (mat.clearcoat > 0.0) {
        float coatRough = ollin_ndf_filtered(clamp((float)mat.clearcoatRoughness, 0.045, 1.0),
                                             roughKernel);
        float Fc = (0.04 + 0.96 * pow(1.0 - NoV, 5.0)) * mat.clearcoat;
#if OLLIN_RT_SHADOWS
        float3 coatRad = (ollin_rt_reflects(light))
            ? prefiltered
            : prefilterTex.sample(cubeSamp, rot * Rmirror, level(coatRough * light.iblMaxMip)).rgb;
#else
        float3 coatRad = prefilterTex.sample(cubeSamp, rot * Rmirror,
                                             level(coatRough * light.iblMaxMip)).rgb;
#endif
        color = color * (1.0 - Fc) + coatRad * Fc;
    }
    return color * light.iblIntensity;
}

// Environment ambient for the non-physically-based materials (standard/toon): the
// diffuse irradiance stands in for the flat ambient, so `environment(_:)` alone
// lights every material rather than only the metallic-roughness one. (Under the
// `.auto` rig an environment zeroes the flat ambient and the light list, which
// otherwise left these materials rendering black against the skybox.) Gooch keeps
// its own light-independent tone ramp and takes no ambient, as before.
static inline float3 ollin_ibl_flat_ambient(float3 base, float3 n,
                                            constant OllinLighting &light,
                                            texturecube<float> irradianceTex) {
    constexpr sampler cubeSamp(filter::linear, mip_filter::linear, address::clamp_to_edge);
    float cs = cos(light.iblRotation), sn = sin(light.iblRotation);
    float3x3 rot = float3x3(float3(cs, 0.0, -sn), float3(0.0, 1.0, 0.0), float3(sn, 0.0, cs));
    return base * irradianceTex.sample(cubeSamp, rot * n).rgb * light.iblIntensity;
}

#if OLLIN_RT_SHADOWS
// The resolved caustics layer (`caustics()`), added to a lit surface by screen
// position (the fieldShadowScale rule). The layer already holds outgoing
// radiance shaded with the receiver's own G-buffer attributes, so the carriers
// add it as-is, before the atmosphere dims the surface. `causticsEnabled` 0
// leaves the branch untaken and the frame byte-identical.
static inline float3 ollin_caustics_add(float2 fragXY, constant OllinLighting &light,
                                        texture2d<float> causticsTex) {
    if (light.causticsEnabled == 0) return float3(0.0);
    constexpr sampler cs(filter::linear, address::clamp_to_edge);
    float2 ts = float2(causticsTex.get_width(), causticsTex.get_height());
    return causticsTex.sample(cs, fragXY * light.causticsScale / max(ts, float2(1.0))).rgb;
}

// The pre-traced reflection layer, read at this fragment's screen position (position.xy
// * scale / texture size, the fieldShadowScale rule).
//
// At full size that is one linear tap, and it is the right one: the layer and the
// picture share a grid, so a pixel reads its own texel. A half-size layer does not
// share it, and each of the four taps under a pixel can belong to a different
// surface. Blending them then hands a mirror whatever its neighbor reflects, and a
// tap with no reflecting surface behind it (the sky past a mirror's edge, a rough
// floor beside it) carries nothing at all, so the read falls part of the way back to
// the plain environment, up or down. Measured on the reflections example at half
// size: over the pixels where the filter has a choice to make, a flat blend runs 11%
// brighter than the full-size picture it stands in for.
//
// So the four taps are weighted by the reflection G-buffer's own coverage and normal,
// the joint-bilateral shape: a tap that is not this fragment's surface loses its vote,
// and if none of them is, the flat blend stands rather than nothing. Four agreeing
// taps give that same flat blend back, so only the edges move.
//
// The guide is the surface normal rather than the depth on purpose. A relative depth
// test reads a floor running away from the camera as a discontinuity at every step,
// which turns the whole grazing half of a mirror floor blocky; what the question is
// really about is which surface a texel sits on, and the normal answers that directly.
static inline float4 ollin_rt_reflection_read(texture2d<float> layer,
                                              texture2d<float> guide,
                                              float2 fragXY, float3 fragNormal,
                                              constant OllinLighting &light) {
    constexpr sampler reflSamp(filter::linear, address::clamp_to_edge);
    float2 rts = max(float2(layer.get_width(), layer.get_height()), float2(1.0));
    float2 uv = fragXY * light.rtReflectionScale / rts;
    if (light.rtReflectionScale >= 0.999) return layer.sample(reflSamp, uv);

    constexpr sampler tapSamp(filter::nearest, address::clamp_to_edge);
    float2 tc = uv * rts - 0.5;              // the four texels under this pixel
    float2 base = floor(tc);
    float2 f = tc - base;
    float3 n = normalize(fragNormal);
    float weight[4], agree[4];
    float lost = 0.0, keptWeight = 0.0;
    for (int k = 0; k < 4; k++) {
        float2 o = float2(float(k & 1), float(k >> 1));
        float4 g = guide.sample(tapSamp, (base + o + 0.5) / rts, level(0));
        weight[k] = mix(1.0 - f.x, f.x, o.x) * mix(1.0 - f.y, f.y, o.y);
        // Coverage first: an empty texel has no surface to agree with, and its zero
        // vector would not normalize.
        agree[k] = g.a < 0.5 ? 0.0 : smoothstep(0.72, 0.94, dot(normalize(g.xyz), n));
        lost += weight[k] * (1.0 - agree[k]);
        keptWeight += weight[k] * agree[k];
    }
    // Every tap that carries any weight belongs here, which is most of the picture: the
    // weighted average is then the flat blend exactly, so take the flat blend and leave
    // the three extra reads unmade.
    if (lost < 1e-3) return layer.sample(reflSamp, uv);
    float4 flatRead = float4(0.0), kept = float4(0.0);
    for (int k = 0; k < 4; k++) {
        float2 o = float2(float(k & 1), float(k >> 1));
        float4 c = layer.sample(tapSamp, (base + o + 0.5) / rts, level(0));
        flatRead += weight[k] * c;
        kept += (weight[k] * agree[k]) * c;
    }
    // Nothing under this pixel is its own surface: rather than nothing, the flat blend.
    return keptWeight > 1e-3 ? kept / keptWeight : flatRead;
}
#endif

fragment float4 ollin_mesh_fragment(MeshOut in [[stage_in]],
                                    constant OllinLighting &light [[buffer(0)]],
                                    constant OllinMaterial &mat [[buffer(1)]],
                                    depth2d_array<float> shadowMap [[texture(1)]],
                                    sampler shadowSamp [[sampler(1)]],
                                    texturecube_array<float> shadowCube [[texture(2)]],
                                    sampler shadowCubeSamp [[sampler(2)]],
                                    const device SDF3DGroupInstance *fields [[buffer(4)]],
                                    const device SDFNode3D *fieldNodes [[buffer(5)]],
                                    // The frame's whole light set and the per-tile lists the
                                    // cull wrote (buffers 8/9), read only past OLLIN_MAX_LIGHTS
                                    // (`light.sceneLightCount` gates it); one-element stand-ins
                                    // otherwise, so an ordinary frame never touches them.
                                    const device OllinLight *sceneLights [[buffer(8)]],
                                    const device uint *lightTiles [[buffer(9)]],
                                    texture2d<float> fieldShadowTex [[texture(3)]],
                                    // The volumes casting a shadow onto this pass's solids (buffer 11), read
                                    // only while `light.volumeShadowCount` is set; one zero entry otherwise.
                                    constant OllinVolumeShadow *volumeShadows [[buffer(11)]],
                                    texturecube<float> iblIrradiance [[texture(4)]],
                                    texturecube<float> iblPrefilter [[texture(5)]],
                                    texture2d<float> iblBRDF [[texture(6)]],
                                    texture2d<float> ltcMat [[texture(8)]],
                                    texture2d<float> ltcAmp [[texture(9)]],
                                    texture2d_array<float> iesProfiles [[texture(10)]],
                                    texture2d_array<float> cookies [[texture(11)]],
                                    texture2d<float> sheenLUT [[texture(12)]],
                                    texture2d<float> contactShadowTex [[texture(16)]],
                                    // The frame drawn once more with the glass taken out
                                    // (`sceneThroughGlass()`, tex 27), read along a
                                    // transmissive surface's own refracted direction; a
                                    // never-sampled stand-in when off (`sceneBehind.x` gates).
                                    texture2d<float> sceneBehindTex [[texture(27)]],
                                    // Its resolved depth (tex 28), the lens walk's ground; the same stand-in
                                    // rule.
                                    depth2d<float> sceneBehindDepthTex [[texture(28)]],
                                    // The lens walk's skip table (tex 30): the layer's nearest and farthest
                                    // depth by block and by region; the same stand-in rule.
                                    texture2d<float> sceneBehindBoundsTex [[texture(30)]],
                                    // How far each pixel's own surface runs on in depth (tex 31), which the
                                    // walk reads where a ray goes under one; the same stand-in rule.
                                    texture2d<float> sceneBehindSpanTex [[texture(31)]],
                                    constant OllinPeel &peel [[buffer(10), function_constant(kOllinPeel)]],
                                    depth2d<float> peelDepth [[texture(29), function_constant(kOllinPeel)]]
#if OLLIN_RT_SHADOWS
                                    , instance_acceleration_structure shadowAccel [[buffer(3)]]
                                    // The flat mesh buffer + its per-geometry base-vertex offsets, so a
                                    // physically-based fragment can fetch a reflection hit's triangle.
                                    , const device OllinMeshVertex *meshVerts [[buffer(6)]]
                                    , const device uint *meshGeoOffsets [[buffer(7)]]
                                    // The pre-traced reflection (jittered + temporally accumulated
                                    // live, supersampled on export), sampled by screen position when
                                    // `light.rtReflectionDeferred` is set; a never-sampled stand-in
                                    // otherwise.
                                    , texture2d<float> rtReflectionTex [[texture(7)]]
                                    // The reflection G-buffer's world normal + coverage: the guide a
                                    // coarser layer's four taps are weighted by (tex 26); the same
                                    // never-sampled stand-in otherwise.
                                    , texture2d<float> rtReflectionGuideTex [[texture(26)]]
                                    // The GI probe atlases (irradiance + distance moments);
                                    // never-sampled stand-ins unless `light.giOrigin.w` is set.
                                    , texture2d<float> giIrradianceTex [[texture(13)]]
                                    , texture2d<float> giDepthTex [[texture(14)]]
                                    , texture2d<float> giOffsetsTex [[texture(15)]]
                                    // The resolved caustics layer, added by screen position
                                    // when `light.causticsEnabled`; a stand-in otherwise.
                                    , texture2d<float> causticsTex [[texture(25)]]
#endif
                                    ) {
    // The hidden layer keeps only what lies behind the first layer, and never a
    // face turned away from the eye (the inside of a closed shape).
    if (kOllinPeel && ollin_peel_rejects(in.position.xy, in.position.z,
            dot(normalize(in.normal), normalize(light.cameraPosition.xyz - in.worldPos)),
            peelDepth, peel)) {
        discard_fragment();
    }
    // Linearize the surface color so the present pass's sRGB re-encode lands the
    // on-screen pixel at the fill color, then shade + shadow it through the shared
    // tail (which returns it flat unchanged when no light is set).
    float3 base = srgbToLinear(in.color.rgb);
    // The spread of shading normals this pixel covers, as roughness to add to the
    // microfacet lobes below (`specularAntialiasing()`). Taken at the top of the
    // fragment because the derivatives read the neighboring pixels of the same quad,
    // which asks for control flow every pixel of it takes together. Zero while the
    // frame is not filtering, and every read below is then what it always was.
    float roughKernel = ollin_ndf_filter_kernel(normalize(in.normal), light.specularFilter);
    // Which lights this pixel shades against: the frame's inline set (an ordinary
    // frame, unchanged), or this pixel's own tile of the light grid.
    OllinLightSet lightSet = ollin_light_set(light, sceneLights, lightTiles, in.position.xy);
    float4 meshFieldShadow = ollin_resolve_mesh_field_shadow(in.position.xy, in.worldPos, in.normal,
                                                             light, fields, fieldNodes, fieldShadowTex);
    // Contact shadows: the pre-marched screen-space visibility toward each caster,
    // sampled by screen position (the fieldShadowScale rule) and folded into the
    // same per-caster dimmer the marched fields use, so each one lands in its own
    // `lit01` at both shadow sites with no shading-tail change. x == 0 leaves the
    // branch untaken.
    if (light.contactShadow.x > 0.0) {
        constexpr sampler contactSamp(filter::linear, address::clamp_to_edge);
        float2 cts = float2(contactShadowTex.get_width(), contactShadowTex.get_height());
        meshFieldShadow *= contactShadowTex.sample(contactSamp,
            in.position.xy * light.contactShadow.y / max(cts, float2(1.0)));
    }
    // A cloud's shadow (`drawVolume` under `castShadows()`): each volume's light
    // transmittance toward each caster, folded into the same per-caster dimmer.
    // A count of 0 leaves the branch untaken, byte-identical.
    if (light.volumeShadowCount > 0) {
        meshFieldShadow *= ollin_resolve_volume_shadow(in.worldPos, light, volumeShadows);
    }
#if OLLIN_RT_SHADOWS
    // This fragment's one ray query, handed to everything below that traces.
    OllinRayQuery rtQuery;
    float4 rtShadow = meshRTShadowAll(in.worldPos, in.normal, light, shadowAccel, rtQuery);
    // The transmittance thickness on each traced point caster: one closest-hit ray
    // apiece, gated exactly like the term itself so a non-scattering surface never
    // traces, and a frame with one caster walks exactly once.
    float4 rtThickness = float4(0.0);
    if (mat.scatterStrength > 0.0 && mat.scatter.w > 0.0) {
        rtThickness = meshRTThicknessAll(in.worldPos, in.normal, light, shadowAccel, rtQuery);
    }
    float4 c = meshLitColor(base, in.color.a, in.normal,
                            in.worldPos, mat, light, lightSet, shadowMap, shadowSamp,
                            shadowCube, shadowCubeSamp, ltcMat, ltcAmp,
                            iesProfiles, cookies, sheenLUT, iblBRDF,
                            rtShadow, float4(-1.0), meshFieldShadow, rtThickness,
                            float4(0.0), roughKernel);   // no per-vertex tangent here
#else
    float4 c = meshLitColor(base, in.color.a, in.normal,
                            in.worldPos, mat, light, lightSet, shadowMap, shadowSamp,
                            shadowCube, shadowCubeSamp, ltcMat, ltcAmp,
                            iesProfiles, cookies, sheenLUT, iblBRDF,
                            float4(-1.0), meshFieldShadow, float4(0.0), float4(0.0),
                            roughKernel);
#endif
    // Physically-based surfaces gather their ambient + reflections from the environment;
    // the other lit materials take the diffuse irradiance as their ambient (Gooch excepted).
#if OLLIN_RT_SHADOWS
    // Probe-field bounce light, sampled once per fragment while active: it stands in
    // for the environment's diffuse irradiance below, or is the whole ambient when no
    // environment is set. Gooch keeps its own light-independent tone ramp.
    float3 gi = float3(0.0);
    if (light.giOrigin.w > 0.0 && mat.shadingModel != 2) {
        float3 giView = normalize(light.cameraPosition.xyz - in.worldPos);
        gi = ollin_gi_sample_cascaded(in.worldPos, normalize(in.normal), giView, light,
                             giIrradianceTex, giDepthTex, giOffsetsTex);
    }
#endif
    if (mat.shadingModel == 3 && light.iblEnabled != 0) {
        float3 viewDir = normalize(light.cameraPosition.xyz - in.worldPos);
#if OLLIN_RT_SHADOWS
        // Deferred reflections: read the pre-traced sample at this fragment's screen
        // position, guided by the surface where the layer is coarser than the
        // picture, and handed to the ambient below.
        float4 deferredRefl = float4(0.0);
        if (ollin_rt_reflects(light) && light.rtReflectionDeferred != 0) {
            deferredRefl = ollin_rt_reflection_read(rtReflectionTex, rtReflectionGuideTex,
                                                    in.position.xy, in.normal, light);
        }
#endif
        // The scene standing behind this surface, read where its own refracted view ray
        // leaves the body (`sceneThroughGlass()`). Taken here rather than inside the
        // ambient because only the fragment holds a world position on every GPU. The
        // gate is off unless the renderer bound the layer, so every other frame is
        // byte-identical.
        float4 sceneBehind = float4(0.0);
        if (light.sceneBehind.x > 0.0 && mat.transmission > 0.0) {
            sceneBehind = ollin_scene_refraction(in.worldPos, normalize(in.normal), viewDir,
                                                 mat, light, sceneBehindTex, sceneBehindDepthTex,
                                                 sceneBehindBoundsTex, sceneBehindSpanTex);
        }
        c.rgb += ollin_pbr_ibl_ambient(base, normalize(in.normal), viewDir, mat, light,
                                       iblIrradiance, iblPrefilter, iblBRDF, sheenLUT
#if OLLIN_RT_SHADOWS
                                       , in.worldPos, shadowAccel, rtQuery, meshVerts, meshGeoOffsets,
                                       deferredRefl, ltcAmp, iesProfiles, cookies, gi,
                                       giIrradianceTex, giDepthTex, giOffsetsTex
#endif
                                       , float4(0.0)   // no per-vertex tangent here
#if OLLIN_RT_SHADOWS
                                       , float4(0.0), float3(0.0)   // a mesh traces its own exit
#endif
                                       , sceneBehind, roughKernel);
    } else if (light.iblEnabled != 0 && mat.shadingModel != 2) {
#if OLLIN_RT_SHADOWS
        if (light.giOrigin.w > 0.0) {
            // The probes integrate the environment themselves (occlusion included), so
            // their sample replaces the flat env ambient rather than adding to it.
            c.rgb += gi * base;
        } else {
            c.rgb += ollin_ibl_flat_ambient(base, normalize(in.normal), light, iblIrradiance);
        }
#else
        c.rgb += ollin_ibl_flat_ambient(base, normalize(in.normal), light, iblIrradiance);
#endif
    }
#if OLLIN_RT_SHADOWS
    else if (light.giOrigin.w > 0.0 && mat.shadingModel != 2) {
        // No environment: the probes' bounce is the scene's ambient, on top of whatever
        // flat ambient the sketch set (a PBR metal keeps no diffuse, per its model).
        c.rgb += gi * base * (mat.shadingModel == 3 ? (1.0 - mat.metallic) : 1.0);
    }
#endif
#if OLLIN_RT_SHADOWS
    // Branched at the call site (the fog/GI discipline): with caustics off the
    // branch is untaken and the fragment executes exactly the prior instructions,
    // which is what keeps a caustics-free frame byte-identical under fast math.
    if (light.causticsEnabled != 0) {
        c.rgb += ollin_caustics_add(in.position.xy, light, causticsTex);
    }
#endif
    // Atmosphere last: fog dims the fully shaded surface (reflections and ambient
    // included) along the eye path, then the marched in-scatter adds the air's glow.
    if (light.fogColor.w > 0.0) {
        c.rgb = (light.fogColor.w > 1.5)
            ? ollin_apply_aerial(c.rgb, in.worldPos, in.position.xy, light,
                                 shadowMap, shadowSamp, iesProfiles, cookies)
            : ollin_apply_fog(c.rgb, in.worldPos, in.position.xy, light,
                              shadowMap, shadowSamp, iesProfiles, cookies);
    }
    return ollin_blend_ready(c);
}

// MARK: - Ground grid (live host chrome)
//
// Per-scale grid-line coverage: the anti-aliased infinite-grid line function, reimplemented
// from the published technique (not ported). The anti-aliasing width is `lineAA`: the screen-space derivative
// of the *base* world uv divided by this scale, computed ONCE per fragment and passed in. That
// distinction is load-bearing. Never take `dfdx(P / cell)` of the pre-scaled uv: `cell` jumps
// by a decade across adjacent pixels at every LOD level boundary, so a derivative taken there
// spikes and shatters the line into a crawling dotted band (the exact artifact this avoids).
// Deriving from the base uv and dividing by the scale keeps the AA smooth across level changes.
// Per-axis (`float2`): a line grazing toward the horizon (huge derivative on its own axis)
// widens into a soft wash the distance fade removes, while the perpendicular lines stay sharp,
// so there's no grazing-angle dotting either. `widthPx` is the line width in screen pixels;
// below 1px the coverage scales by `saturate(widthPx)` (ink conservation) so a thinning line
// dims out instead of flooring at a 1px hatch, which keeps the division density steady on zoom.
static inline float ollin_grid_lines(float2 uv, float2 lineAA, float widthPx) {
    float2 gridUV = 1.0 - abs(fract(uv) * 2.0 - 1.0);        // 0 at a line, 1 mid-cell
    // Half-coverage at gridUV = widthPx·lineAA, with ±1.5·lineAA (≈ ±0.75px) of smoothstep AA.
    float2 g2 = 1.0 - smoothstep((widthPx - 1.5) * lineAA, (widthPx + 1.5) * lineAA, gridUV);
    return saturate(g2.x + g2.y) * saturate(widthPx);
}

// A shader-drawn reference floor at y=0, sharing the mesh vertex stage so the plane's
// interpolated world XZ + a depth that z-tests against the scene come for free.
//
// The grid auto-subdivides with a smooth level of detail (the infinite-grid LOD technique,
// reimplemented, not ported): it samples three decade-spaced scales (A finest, B, C) and
// cross-fades them by `fract(log10(...))`, so the on-screen division density holds steady
// as the camera dollies instead of popping between fixed cell sizes. Every 10th line is a
// "major" line, distinguished by extra WIDTH in the same single line color (not a brighter
// color): each scale fades by the one shared rule (its line thinning below a pixel), so the
// levels converge and fall off together toward the horizon instead of reading as stacked
// planes. The X (z=0) and Z (x=0) world axes take their own colors, and the whole thing fades radially from the camera
// so the finite plane reads as infinite. Anti-aliased per pixel, so lines stay crisp at any
// grazing angle. Unlit, alpha-blended, depth-tested but not depth-writing (the scene occludes
// it; its transparent gaps occlude nothing). Live host chrome: preview only, never exported.
// Where a level's lines stand from the frame's origin, in its own cells: the origin
// is handed over as whole base cells and a part of one, so a level of 10^level of
// them takes the whole ones' remainder exactly, however far out the origin is.
static inline float2 ollin_grid_phase(constant OllinGridParams &g, float level) {
    float2 part = g.originPart.xy;
    if (level < 0.0) return fract(part * round(pow(10.0, -level)));
    if (level <= 9.0) {
        uint d = uint(round(pow(10.0, level)));
        return (float2(g.originCells.xy % d) + part) / float(d);
    }
    // Past 10^9 cells a level's lines repeat in the upper digit, and the lower one
    // is under a ten-millionth of a line apart.
    float2 lower = (float2(g.originCells.xy) + part) * 1e-9;
    if (level <= 18.0) {
        uint d = uint(round(pow(10.0, level - 9.0)));
        return (float2(g.originCells.zw % d) + lower) / float(d);
    }
    // Past 10^18 the count of 10^18 cells (`originPart.zw`) joins in.
    float s = pow(10.0, level - 18.0);
    return fract(g.originPart.zw / s + (float2(g.originCells.zw) + lower) / (s * 1e9));
}

fragment float4 ollin_grid_fragment(MeshOut in [[stage_in]],
                                    constant OllinGridParams &g [[buffer(0)]]) {
    float2 P = in.worldPos.xz;
    float base = max(g.cellSize, 1e-4);          // the finest division reference, world units
    const float DIV = 10.0;                       // lines between successive major lines
    const float MINOR_PX = 72.0;                  // target on-screen size of a minor cell, px

    // Per-axis L2 screen footprint of the BASE world uv (P), computed once: every scale's AA
    // width is this divided by that scale, never a derivative of the pre-scaled uv (the base-uv
    // rule, see ollin_grid_lines). Also drives the LOD's world-units-per-pixel.
    float2 ddxP = dfdx(P);
    float2 ddyP = dfdy(P);
    float2 uvLength = max(float2(length(float2(ddxP.x, ddyP.x)),
                                 length(float2(ddxP.y, ddyP.y))), float2(1e-6));

    // Smooth LOD: choose the minor cell so it holds ~MINOR_PX on screen, with a fractional
    // blend across each decade so nothing pops. A = finest (fades out as you zoom out),
    // B = the stable middle scale, C = the coarsest (fades in).
    float pix = max(uvLength.x, uvLength.y);      // world units per pixel
    float lod = log10(max(pix * MINOR_PX / base, 1e-6));
    float level = floor(lod);
    float f = lod - level;                        // 0…1 within the decade
    float cellA = base * pow(DIV, level);
    float cellB = cellA * DIV;
    float cellC = cellB * DIV;

    // Canonical infinite-grid LOD: "major" is expressed as line WIDTH only, in a single line
    // color, so every scale fades by the same rule (a line thinning below a pixel) and
    // neighboring scales hand off seamlessly. Giving majors a brighter color or a separate
    // per-class fade instead makes the levels vanish at different depths and read as stacked
    // planes at different heights, so keep it width-only. Three widths span the decade: the
    // finest (A) thins to nothing as it densifies, the middle (B) hands off from major width
    // down to minor width, and the coarsest (C) grows in at major width to become the next
    // major. ollin_grid_lines folds in the sub-pixel ink fade (saturate(widthPx)), so a
    // thinning width IS the fade: one mechanism, shared by every line.
    const float MAJOR_WIDTH_MULT = 2.0;                       // majors are this many × thicker
    float minorW = g.lineWidthPixels;
    float majorW = g.lineWidthPixels * MAJOR_WIDTH_MULT;
    float widthA = minorW * (1.0 - f);
    float widthB = mix(majorW, minorW, f);
    float widthC = majorW * f;
    float2 from = g.worldOrigin.xz;
    float covA = ollin_grid_lines(P / cellA + ollin_grid_phase(g, level), uvLength / cellA, widthA);
    float covB = ollin_grid_lines(P / cellB + ollin_grid_phase(g, level + 1.0), uvLength / cellB, widthB);
    float covC = ollin_grid_lines(P / cellC + ollin_grid_phase(g, level + 2.0), uvLength / cellC, widthC);
    float grid = saturate(covA + max(covB, covC));           // one composited grid, one fade

    // Crisp colored world axes (X along x at z=0, Z along z at x=0). A single line each (no
    // fract), so the per-axis base derivative is the right pixel measure and there's no aliasing.
    float xAxisCov = 1.0 - smoothstep(0.5 * g.lineWidthPixels, 0.5 * g.lineWidthPixels + 1.0, abs(P.y + from.y) / uvLength.y);
    float zAxisCov = 1.0 - smoothstep(0.5 * g.lineWidthPixels, 0.5 * g.lineWidthPixels + 1.0, abs(P.x + from.x) / uvLength.x);

    // Radial distance fade so the finite plane reads as infinite (no hard edge). One uniform
    // fade over the whole composited grid, so major and minor lines fall off together.
    float dist = length(P - g.cameraPos.xz);
    float t = smoothstep(g.fadeStart, g.fadeEnd, dist);   // 0 near the camera … 1 at the fade edge

    // Compose in linear light: one grid color for every line, colored axes on top.
    float3 color = srgbToLinear(g.lineColor.rgb);
    float coverage = grid * g.lineColor.a;
    color = mix(color, srgbToLinear(g.zAxisColor.rgb), zAxisCov);
    color = mix(color, srgbToLinear(g.xAxisColor.rgb), xAxisCov);
    coverage = max(coverage, max(zAxisCov * g.zAxisColor.a, xAxisCov * g.xAxisColor.a));

    coverage *= 1.0 - t;

    return ollin_blend_ready(float4(color, coverage));
}

// MARK: - Textured 3D mesh
//
// Same camera + Blinn-Phong model as the solid mesh, but the surface (diffuse)
// color is a base-color texture sampled at the vertex UVs, tinted by the baked
// vertex color (fill × material base color). The shading tail is shared with the
// solid mesh through `meshLitColor`, so the two stay in step.

struct MeshTexturedOut {
    float4 position [[position]];
    float3 normal;
    float3 worldPos;
    float4 color;
    float2 uv;
};

vertex MeshTexturedOut ollin_mesh_textured_vertex(uint vid [[vertex_id]],
                                                  const device OllinMeshVertex *verts [[buffer(0)]],
                                                  constant Uniforms3D &u [[buffer(2)]]) {
    OllinMeshVertex v = verts[vid];
    MeshTexturedOut out;
    out.worldPos = v.position.xyz;
    out.position = u.projection * (u.view * float4(v.position.xyz, 1.0));
    out.normal = v.normal.xyz;
    out.color = v.color;
    out.uv = v.uv;
    return out;
}

// MARK: - The material's own address mode

// What a texture does outside the 0…1 uv square, from `OllinMaterial.uvWrap`
// (0 clamp, 1 repeat, 2 mirrored repeat). A sampler is a compile-time object in
// MSL, so the choice is a select between three `constexpr` ones rather than
// sampler state carried with the batch: the branch is uniform across a draw, and the
// bound sampler is the clamp case itself, so an unstated material samples through
// exactly the path it always did. One answer serves every map a material carries,
// since a surface that tiles tiles all of its maps together.
static inline float4 ollin_sample_wrapped(texture2d<float> tex, sampler clampSamp,
                                          float2 uv, float wrap) {
    // The two written-here samplers carry the mip setting the bound one (the
    // clamp case) already has, and the same count of readings along the long axis
    // of the footprint, or a floor would stop crawling and stay soft only until it
    // was told to tile.
    constexpr sampler tileSamp(filter::linear, mip_filter::linear, address::repeat,
                               max_anisotropy(16));
    constexpr sampler mirrorSamp(filter::linear, mip_filter::linear,
                                 address::mirrored_repeat, max_anisotropy(16));
    if (wrap >= 1.5) { return tex.sample(mirrorSamp, uv); }
    if (wrap >= 0.5) { return tex.sample(tileSamp, uv); }
    return tex.sample(clampSamp, uv);
}

// The same choice again, reading a footprint handed in rather than worked out
// here. A parallax read lands at a uv the eye ray found step by step, and that uv
// jumps between one pixel and the next wherever the relief steps, so a sampler
// left to derive the footprint from it resolves a long smear that says nothing
// about how much of the picture the pixel actually covers. What the pixel covers
// is what the *surface* covers, so the march hands over the plain uv's own
// gradients and every map reads through those.
static inline float4 ollin_sample_wrapped_grad(texture2d<float> tex, sampler clampSamp,
                                               float2 uv, float wrap,
                                               float2 dPdx, float2 dPdy) {
    constexpr sampler tileSamp(filter::linear, mip_filter::linear, address::repeat,
                               max_anisotropy(16));
    constexpr sampler mirrorSamp(filter::linear, mip_filter::linear,
                                 address::mirrored_repeat, max_anisotropy(16));
    if (wrap >= 1.5) { return tex.sample(mirrorSamp, uv, gradient2d(dPdx, dPdy)); }
    if (wrap >= 0.5) { return tex.sample(tileSamp, uv, gradient2d(dPdx, dPdy)); }
    return tex.sample(clampSamp, uv, gradient2d(dPdx, dPdy));
}

// One map read for the pipeline that carries them all: through the surface's own
// footprint once the uv has been marched, and through the sampler's own reading
// otherwise, which is the reading a batch with no height map takes.
static inline float4 ollin_sample_map(texture2d<float> tex, sampler clampSamp,
                                      float2 uv, float wrap,
                                      bool marched, float2 dPdx, float2 dPdy) {
    if (marched) { return ollin_sample_wrapped_grad(tex, clampSamp, uv, wrap, dPdx, dPdy); }
    return ollin_sample_wrapped(tex, clampSamp, uv, wrap);
}

// The same choice at an explicit level 0, for the parallax march (whose loop exit
// varies per pixel, so implicit derivatives are undefined there).
static inline float4 ollin_sample_wrapped_level0(texture2d<float> tex, float2 uv, float wrap) {
    constexpr sampler clampSamp(filter::linear, address::clamp_to_edge);
    constexpr sampler tileSamp(filter::linear, address::repeat);
    constexpr sampler mirrorSamp(filter::linear, address::mirrored_repeat);
    if (wrap >= 1.5) { return tex.sample(mirrorSamp, uv, level(0.0)); }
    if (wrap >= 0.5) { return tex.sample(tileSamp, uv, level(0.0)); }
    return tex.sample(clampSamp, uv, level(0.0));
}

fragment float4 ollin_mesh_textured_fragment(MeshTexturedOut in [[stage_in]],
                                             constant OllinLighting &light [[buffer(0)]],
                                             constant OllinMaterial &mat [[buffer(1)]],
                                             texture2d<float> baseColorTex [[texture(0)]],
                                             sampler samp [[sampler(0)]],
                                             depth2d_array<float> shadowMap [[texture(1)]],
                                             sampler shadowSamp [[sampler(1)]],
                                             texturecube_array<float> shadowCube [[texture(2)]],
                                             sampler shadowCubeSamp [[sampler(2)]],
                                             const device SDF3DGroupInstance *fields [[buffer(4)]],
                                             const device SDFNode3D *fieldNodes [[buffer(5)]],
                                             // The frame's whole light set and the per-tile lists the
                                             // cull wrote (buffers 8/9), read only past OLLIN_MAX_LIGHTS
                                             // (`light.sceneLightCount` gates it); one-element stand-ins
                                             // otherwise, so an ordinary frame never touches them.
                                             const device OllinLight *sceneLights [[buffer(8)]],
                                             const device uint *lightTiles [[buffer(9)]],
                                             texture2d<float> fieldShadowTex [[texture(3)]],
                                             // The volumes casting a shadow onto this pass's solids (buffer 11), read
                                             // only while `light.volumeShadowCount` is set; one zero entry otherwise.
                                             constant OllinVolumeShadow *volumeShadows [[buffer(11)]],
                                             texturecube<float> iblIrradiance [[texture(4)]],
                                             texturecube<float> iblPrefilter [[texture(5)]],
                                             texture2d<float> iblBRDF [[texture(6)]],
                                             texture2d<float> ltcMat [[texture(8)]],
                                             texture2d<float> ltcAmp [[texture(9)]],
                                             texture2d_array<float> iesProfiles [[texture(10)]],
                                             texture2d_array<float> cookies [[texture(11)]],
                                             texture2d<float> sheenLUT [[texture(12)]],
                                             texture2d<float> contactShadowTex [[texture(16)]],
                                             // The frame drawn once more with the glass taken out
                                             // (`sceneThroughGlass()`, tex 27), read along a
                                             // transmissive surface's own refracted direction; a
                                             // never-sampled stand-in when off (`sceneBehind.x` gates).
                                             texture2d<float> sceneBehindTex [[texture(27)]],
                                             // Its resolved depth (tex 28), the lens walk's ground; the same stand-in
                                             // rule.
                                             depth2d<float> sceneBehindDepthTex [[texture(28)]],
                                             // The lens walk's skip table (tex 30): the layer's nearest and farthest
                                             // depth by block and by region; the same stand-in rule.
                                             texture2d<float> sceneBehindBoundsTex [[texture(30)]],
                                             // How far each pixel's own surface runs on in depth (tex 31), which the
                                             // walk reads where a ray goes under one; the same stand-in rule.
                                             texture2d<float> sceneBehindSpanTex [[texture(31)]],
                                             constant OllinPeel &peel [[buffer(10), function_constant(kOllinPeel)]],
                                             depth2d<float> peelDepth [[texture(29), function_constant(kOllinPeel)]]
#if OLLIN_RT_SHADOWS
                                             , instance_acceleration_structure shadowAccel [[buffer(3)]]
                                             , const device OllinMeshVertex *meshVerts [[buffer(6)]]
                                             , const device uint *meshGeoOffsets [[buffer(7)]]
                                             , texture2d<float> rtReflectionTex [[texture(7)]]
                                             // The reflection G-buffer's world normal + coverage: the guide a
                                             // coarser layer's four taps are weighted by (tex 26); the same
                                             // never-sampled stand-in otherwise.
                                             , texture2d<float> rtReflectionGuideTex [[texture(26)]]
                                             , texture2d<float> giIrradianceTex [[texture(13)]]
                                             , texture2d<float> giDepthTex [[texture(14)]]
                                             , texture2d<float> giOffsetsTex [[texture(15)]]
                                             , texture2d<float> causticsTex [[texture(25)]]
#endif
                                             ) {
    // The hidden layer keeps only what lies behind the first layer, and never a
    // face turned away from the eye (the inside of a closed shape).
    if (kOllinPeel && ollin_peel_rejects(in.position.xy, in.position.z,
            dot(normalize(in.normal), normalize(light.cameraPosition.xyz - in.worldPos)),
            peelDepth, peel)) {
        discard_fragment();
    }
    // The base-color texture is sRGB, so the sample comes back already linear and
    // premultiplied. The milestone contract is opaque textures, so rgb is the
    // straight base color; tint it by the linearized baked vertex color
    // (fill × material base color).
    float4 tex = ollin_sample_wrapped(baseColorTex, samp, in.uv, mat.uvWrap);
    float3 base = tex.rgb * srgbToLinear(in.color.rgb);
    float alpha = in.color.a * tex.a;
    // The normal spread under this pixel, taken at the top of the fragment as on the
    // solid path (`specularAntialiasing()`; zero while the frame is not filtering).
    float roughKernel = ollin_ndf_filter_kernel(normalize(in.normal), light.specularFilter);
    // Which lights this pixel shades against: the frame's inline set (an ordinary
    // frame, unchanged), or this pixel's own tile of the light grid.
    OllinLightSet lightSet = ollin_light_set(light, sceneLights, lightTiles, in.position.xy);
    float4 meshFieldShadow = ollin_resolve_mesh_field_shadow(in.position.xy, in.worldPos, in.normal,
                                                             light, fields, fieldNodes, fieldShadowTex);
    // Contact shadows, folded into the caster dimmer exactly as on the solid path.
    if (light.contactShadow.x > 0.0) {
        constexpr sampler contactSamp(filter::linear, address::clamp_to_edge);
        float2 cts = float2(contactShadowTex.get_width(), contactShadowTex.get_height());
        meshFieldShadow *= contactShadowTex.sample(contactSamp,
            in.position.xy * light.contactShadow.y / max(cts, float2(1.0)));
    }
    // A cloud's shadow (`drawVolume` under `castShadows()`): each volume's light
    // transmittance toward each caster, folded into the same per-caster dimmer.
    // A count of 0 leaves the branch untaken, byte-identical.
    if (light.volumeShadowCount > 0) {
        meshFieldShadow *= ollin_resolve_volume_shadow(in.worldPos, light, volumeShadows);
    }
#if OLLIN_RT_SHADOWS
    // This fragment's one ray query, handed to everything below that traces.
    OllinRayQuery rtQuery;
    float4 rtShadow = meshRTShadowAll(in.worldPos, in.normal, light, shadowAccel, rtQuery);
    // The traced transmittance thickness per caster, gated as on the solid path.
    float4 rtThickness = float4(0.0);
    if (mat.scatterStrength > 0.0 && mat.scatter.w > 0.0) {
        rtThickness = meshRTThicknessAll(in.worldPos, in.normal, light, shadowAccel, rtQuery);
    }
    float4 c = meshLitColor(base, alpha, in.normal, in.worldPos, mat, light, lightSet,
                            shadowMap, shadowSamp, shadowCube, shadowCubeSamp,
                            ltcMat, ltcAmp, iesProfiles, cookies, sheenLUT, iblBRDF,
                            rtShadow, float4(-1.0), meshFieldShadow, rtThickness,
                            float4(0.0), roughKernel);   // no per-vertex tangent here
#else
    float4 c = meshLitColor(base, alpha, in.normal, in.worldPos, mat, light, lightSet,
                            shadowMap, shadowSamp, shadowCube, shadowCubeSamp,
                            ltcMat, ltcAmp, iesProfiles, cookies, sheenLUT, iblBRDF,
                            float4(-1.0), meshFieldShadow, float4(0.0), float4(0.0),
                            roughKernel);
#endif
#if OLLIN_RT_SHADOWS
    // Probe-field bounce light, as on the solid path.
    float3 gi = float3(0.0);
    if (light.giOrigin.w > 0.0 && mat.shadingModel != 2) {
        float3 giView = normalize(light.cameraPosition.xyz - in.worldPos);
        gi = ollin_gi_sample_cascaded(in.worldPos, normalize(in.normal), giView, light,
                             giIrradianceTex, giDepthTex, giOffsetsTex);
    }
#endif
    if (mat.shadingModel == 3 && light.iblEnabled != 0) {
        float3 viewDir = normalize(light.cameraPosition.xyz - in.worldPos);
#if OLLIN_RT_SHADOWS
        // Deferred reflections: same screen-position read as the solid fragment.
        float4 deferredRefl = float4(0.0);
        if (ollin_rt_reflects(light) && light.rtReflectionDeferred != 0) {
            deferredRefl = ollin_rt_reflection_read(rtReflectionTex, rtReflectionGuideTex,
                                                    in.position.xy, in.normal, light);
        }
#endif
        // The scene standing behind this surface, read where its own refracted view ray
        // leaves the body (`sceneThroughGlass()`). Taken here rather than inside the
        // ambient because only the fragment holds a world position on every GPU. The
        // gate is off unless the renderer bound the layer, so every other frame is
        // byte-identical.
        float4 sceneBehind = float4(0.0);
        if (light.sceneBehind.x > 0.0 && mat.transmission > 0.0) {
            sceneBehind = ollin_scene_refraction(in.worldPos, normalize(in.normal), viewDir,
                                                 mat, light, sceneBehindTex, sceneBehindDepthTex,
                                                 sceneBehindBoundsTex, sceneBehindSpanTex);
        }
        c.rgb += ollin_pbr_ibl_ambient(base, normalize(in.normal), viewDir, mat, light,
                                       iblIrradiance, iblPrefilter, iblBRDF, sheenLUT
#if OLLIN_RT_SHADOWS
                                       , in.worldPos, shadowAccel, rtQuery, meshVerts, meshGeoOffsets,
                                       deferredRefl, ltcAmp, iesProfiles, cookies, gi,
                                       giIrradianceTex, giDepthTex, giOffsetsTex
#endif
                                       , float4(0.0)   // no per-vertex tangent here
#if OLLIN_RT_SHADOWS
                                       , float4(0.0), float3(0.0)   // a mesh traces its own exit
#endif
                                       , sceneBehind, roughKernel);
    } else if (light.iblEnabled != 0 && mat.shadingModel != 2) {
#if OLLIN_RT_SHADOWS
        if (light.giOrigin.w > 0.0) {
            c.rgb += gi * base;
        } else {
            c.rgb += ollin_ibl_flat_ambient(base, normalize(in.normal), light, iblIrradiance);
        }
#else
        c.rgb += ollin_ibl_flat_ambient(base, normalize(in.normal), light, iblIrradiance);
#endif
    }
#if OLLIN_RT_SHADOWS
    else if (light.giOrigin.w > 0.0 && mat.shadingModel != 2) {
        c.rgb += gi * base * (mat.shadingModel == 3 ? (1.0 - mat.metallic) : 1.0);
    }
#endif
    // Atmosphere last, as on the solid path.
#if OLLIN_RT_SHADOWS
    // Branched at the call site (the fog/GI discipline): with caustics off the
    // branch is untaken and the fragment executes exactly the prior instructions,
    // which is what keeps a caustics-free frame byte-identical under fast math.
    if (light.causticsEnabled != 0) {
        c.rgb += ollin_caustics_add(in.position.xy, light, causticsTex);
    }
#endif
    if (light.fogColor.w > 0.0) {
        c.rgb = (light.fogColor.w > 1.5)
            ? ollin_apply_aerial(c.rgb, in.worldPos, in.position.xy, light,
                                 shadowMap, shadowSamp, iesProfiles, cookies)
            : ollin_apply_fog(c.rgb, in.worldPos, in.position.xy, light,
                              shadowMap, shadowSamp, iesProfiles, cookies);
    }
    return ollin_blend_ready(c);
}

// MARK: - Normal-mapped textured 3D mesh
//
// The textured path's twin for meshes carrying a tangent-space normal map: the
// vertex passes the packed world tangent through, and the fragment bends the
// lighting normal by the sampled map before the shared shading tail. A separate
// function pair rather than a branch in the shipped textured fragment, so
// unmapped frames keep their exact codegen (the verbatim-plus-twin rule).
//
// The transform follows the tangent-space reference the generator defines: the
// *interpolated, unnormalized* tangent/normal, the bitangent rebuilt per pixel
// as sign * cross(N, T), and one normalize of the bent result, the exact
// inverse of what a MikkTSpace-targeting baker does, so a baked map lights
// without seams. Shading uses the bent normal; the ray/offset machinery (field
// shadows, traced shadows, transmittance thickness) keeps the geometric one, a
// map being surface *detail*, not surface *position*.

struct MeshTexturedNMOut {
    float4 position [[position]];
    float3 normal;
    float3 worldPos;
    float4 color;
    float2 uv;
    float4 tangent;   // world tangent xyz + bitangent handedness w
};

vertex MeshTexturedNMOut ollin_mesh_nm_vertex(uint vid [[vertex_id]],
                                              const device OllinMeshVertex *verts [[buffer(0)]],
                                              constant Uniforms3D &u [[buffer(2)]]) {
    OllinMeshVertex v = verts[vid];
    MeshTexturedNMOut out;
    out.worldPos = v.position.xyz;
    out.position = u.projection * (u.view * float4(v.position.xyz, 1.0));
    out.normal = v.normal.xyz;
    out.color = v.color;
    out.uv = v.uv;
    out.tangent = float4(v.tangent);
    return out;
}

fragment float4 ollin_mesh_nm_fragment(MeshTexturedNMOut in [[stage_in]],
                                       constant OllinLighting &light [[buffer(0)]],
                                       constant OllinMaterial &mat [[buffer(1)]],
                                       texture2d<float> baseColorTex [[texture(0)]],
                                       sampler samp [[sampler(0)]],
                                       depth2d_array<float> shadowMap [[texture(1)]],
                                       sampler shadowSamp [[sampler(1)]],
                                       texturecube_array<float> shadowCube [[texture(2)]],
                                       sampler shadowCubeSamp [[sampler(2)]],
                                       const device SDF3DGroupInstance *fields [[buffer(4)]],
                                       const device SDFNode3D *fieldNodes [[buffer(5)]],
                                       // The frame's whole light set and the per-tile lists the
                                       // cull wrote (buffers 8/9), read only past OLLIN_MAX_LIGHTS
                                       // (`light.sceneLightCount` gates it); one-element stand-ins
                                       // otherwise, so an ordinary frame never touches them.
                                       const device OllinLight *sceneLights [[buffer(8)]],
                                       const device uint *lightTiles [[buffer(9)]],
                                       texture2d<float> fieldShadowTex [[texture(3)]],
                                       // The volumes casting a shadow onto this pass's solids (buffer 11), read
                                       // only while `light.volumeShadowCount` is set; one zero entry otherwise.
                                       constant OllinVolumeShadow *volumeShadows [[buffer(11)]],
                                       texturecube<float> iblIrradiance [[texture(4)]],
                                       texturecube<float> iblPrefilter [[texture(5)]],
                                       texture2d<float> iblBRDF [[texture(6)]],
                                       texture2d<float> ltcMat [[texture(8)]],
                                       texture2d<float> ltcAmp [[texture(9)]],
                                       texture2d_array<float> iesProfiles [[texture(10)]],
                                       texture2d_array<float> cookies [[texture(11)]],
                                       texture2d<float> sheenLUT [[texture(12)]],
                                       texture2d<float> contactShadowTex [[texture(16)]],
                                       // The frame drawn once more with the glass taken out
                                       // (`sceneThroughGlass()`, tex 27), read along a
                                       // transmissive surface's own refracted direction; a
                                       // never-sampled stand-in when off (`sceneBehind.x` gates).
                                       texture2d<float> sceneBehindTex [[texture(27)]],
                                       // Its resolved depth (tex 28), the lens walk's ground; the same stand-in
                                       // rule.
                                       depth2d<float> sceneBehindDepthTex [[texture(28)]],
                                       // The lens walk's skip table (tex 30): the layer's nearest and farthest
                                       // depth by block and by region; the same stand-in rule.
                                       texture2d<float> sceneBehindBoundsTex [[texture(30)]],
                                       // How far each pixel's own surface runs on in depth (tex 31), which the
                                       // walk reads where a ray goes under one; the same stand-in rule.
                                       texture2d<float> sceneBehindSpanTex [[texture(31)]],
                                       constant OllinPeel &peel [[buffer(10), function_constant(kOllinPeel)]],
                                       depth2d<float> peelDepth [[texture(29), function_constant(kOllinPeel)]],
                                       texture2d<float> normalMapTex [[texture(17)]]
#if OLLIN_RT_SHADOWS
                                       , instance_acceleration_structure shadowAccel [[buffer(3)]]
                                       , const device OllinMeshVertex *meshVerts [[buffer(6)]]
                                       , const device uint *meshGeoOffsets [[buffer(7)]]
                                       , texture2d<float> rtReflectionTex [[texture(7)]]
                                       // The reflection G-buffer's world normal + coverage: the guide a
                                       // coarser layer's four taps are weighted by (tex 26); the same
                                       // never-sampled stand-in otherwise.
                                       , texture2d<float> rtReflectionGuideTex [[texture(26)]]
                                       , texture2d<float> giIrradianceTex [[texture(13)]]
                                       , texture2d<float> giDepthTex [[texture(14)]]
                                       , texture2d<float> giOffsetsTex [[texture(15)]]
                                       , texture2d<float> causticsTex [[texture(25)]]
#endif
                                       ) {
    // The hidden layer keeps only what lies behind the first layer, and never a
    // face turned away from the eye (the inside of a closed shape).
    if (kOllinPeel && ollin_peel_rejects(in.position.xy, in.position.z,
            dot(normalize(in.normal), normalize(light.cameraPosition.xyz - in.worldPos)),
            peelDepth, peel)) {
        discard_fragment();
    }
    float4 tex = ollin_sample_wrapped(baseColorTex, samp, in.uv, mat.uvWrap);
    float3 base = tex.rgb * srgbToLinear(in.color.rgb);
    float alpha = in.color.a * tex.a;
    // Bend the shading normal by the map: raw data (the texture is non-sRGB),
    // decoded 2c-1, x/y scaled by the map strength (glTF's scale convention),
    // pushed through the interpolated frame. A degenerate frame (a seam's
    // zero-length tangent) falls back to the geometric normal.
    float3 gn = in.normal;
    float3 t = in.tangent.xyz;
    float3 b = cross(gn, t) * in.tangent.w;
    float3 nmS = ollin_sample_wrapped(normalMapTex, samp, in.uv, mat.uvWrap).xyz * 2.0 - 1.0;
    nmS.xy *= mat.normalScale;
    float3 bent = t * nmS.x + b * nmS.y + gn * nmS.z;
    float bentLen = length(bent);
    float3 N = (bentLen > 1e-6) ? bent / bentLen : normalize(gn);
    // The spread of shading normals under this pixel, measured on the *mapped* normal:
    // a map is what turns the surface fastest, so this is the path the widening was
    // written for (`specularAntialiasing()`; zero while the frame is not filtering).
    float roughKernel = ollin_ndf_filter_kernel(N, light.specularFilter);
    // Which lights this pixel shades against: the frame's inline set (an ordinary
    // frame, unchanged), or this pixel's own tile of the light grid.
    OllinLightSet lightSet = ollin_light_set(light, sceneLights, lightTiles, in.position.xy);
    float4 meshFieldShadow = ollin_resolve_mesh_field_shadow(in.position.xy, in.worldPos, in.normal,
                                                             light, fields, fieldNodes, fieldShadowTex);
    if (light.contactShadow.x > 0.0) {
        constexpr sampler contactSamp(filter::linear, address::clamp_to_edge);
        float2 cts = float2(contactShadowTex.get_width(), contactShadowTex.get_height());
        meshFieldShadow *= contactShadowTex.sample(contactSamp,
            in.position.xy * light.contactShadow.y / max(cts, float2(1.0)));
    }
    // A cloud's shadow (`drawVolume` under `castShadows()`): each volume's light
    // transmittance toward each caster, folded into the same per-caster dimmer.
    // A count of 0 leaves the branch untaken, byte-identical.
    if (light.volumeShadowCount > 0) {
        meshFieldShadow *= ollin_resolve_volume_shadow(in.worldPos, light, volumeShadows);
    }
#if OLLIN_RT_SHADOWS
    // This fragment's one ray query, handed to everything below that traces.
    OllinRayQuery rtQuery;
    float4 rtShadow = meshRTShadowAll(in.worldPos, in.normal, light, shadowAccel, rtQuery);
    float4 rtThickness = float4(0.0);
    if (mat.scatterStrength > 0.0 && mat.scatter.w > 0.0) {
        rtThickness = meshRTThicknessAll(in.worldPos, in.normal, light, shadowAccel, rtQuery);
    }
    float4 c = meshLitColor(base, alpha, N, in.worldPos, mat, light, lightSet,
                            shadowMap, shadowSamp, shadowCube, shadowCubeSamp,
                            ltcMat, ltcAmp, iesProfiles, cookies, sheenLUT, iblBRDF,
                            rtShadow, float4(-1.0), meshFieldShadow, rtThickness, in.tangent,
                            roughKernel);
#else
    float4 c = meshLitColor(base, alpha, N, in.worldPos, mat, light, lightSet,
                            shadowMap, shadowSamp, shadowCube, shadowCubeSamp,
                            ltcMat, ltcAmp, iesProfiles, cookies, sheenLUT, iblBRDF,
                            float4(-1.0), meshFieldShadow, float4(0.0), in.tangent, roughKernel);
#endif
#if OLLIN_RT_SHADOWS
    float3 gi = float3(0.0);
    if (light.giOrigin.w > 0.0 && mat.shadingModel != 2) {
        float3 giView = normalize(light.cameraPosition.xyz - in.worldPos);
        gi = ollin_gi_sample_cascaded(in.worldPos, N, giView, light,
                             giIrradianceTex, giDepthTex, giOffsetsTex);
    }
#endif
    if (mat.shadingModel == 3 && light.iblEnabled != 0) {
        float3 viewDir = normalize(light.cameraPosition.xyz - in.worldPos);
#if OLLIN_RT_SHADOWS
        float4 deferredRefl = float4(0.0);
        if (ollin_rt_reflects(light) && light.rtReflectionDeferred != 0) {
            deferredRefl = ollin_rt_reflection_read(rtReflectionTex, rtReflectionGuideTex,
                                                    in.position.xy, in.normal, light);
        }
#endif
        // The scene standing behind this surface, read where its own refracted view ray
        // leaves the body (`sceneThroughGlass()`). Taken here rather than inside the
        // ambient because only the fragment holds a world position on every GPU. The
        // gate is off unless the renderer bound the layer, so every other frame is
        // byte-identical.
        float4 sceneBehind = float4(0.0);
        if (light.sceneBehind.x > 0.0 && mat.transmission > 0.0) {
            sceneBehind = ollin_scene_refraction(in.worldPos, N, viewDir,
                                                 mat, light, sceneBehindTex, sceneBehindDepthTex,
                                                 sceneBehindBoundsTex, sceneBehindSpanTex);
        }
        c.rgb += ollin_pbr_ibl_ambient(base, N, viewDir, mat, light,
                                       iblIrradiance, iblPrefilter, iblBRDF, sheenLUT
#if OLLIN_RT_SHADOWS
                                       , in.worldPos, shadowAccel, rtQuery, meshVerts, meshGeoOffsets,
                                       deferredRefl, ltcAmp, iesProfiles, cookies, gi,
                                       giIrradianceTex, giDepthTex, giOffsetsTex
#endif
                                       , in.tangent
#if OLLIN_RT_SHADOWS
                                       , float4(0.0), float3(0.0)   // a mesh traces its own exit
#endif
                                       , sceneBehind, roughKernel);
    } else if (light.iblEnabled != 0 && mat.shadingModel != 2) {
#if OLLIN_RT_SHADOWS
        if (light.giOrigin.w > 0.0) {
            c.rgb += gi * base;
        } else {
            c.rgb += ollin_ibl_flat_ambient(base, N, light, iblIrradiance);
        }
#else
        c.rgb += ollin_ibl_flat_ambient(base, N, light, iblIrradiance);
#endif
    }
#if OLLIN_RT_SHADOWS
    else if (light.giOrigin.w > 0.0 && mat.shadingModel != 2) {
        c.rgb += gi * base * (mat.shadingModel == 3 ? (1.0 - mat.metallic) : 1.0);
    }
#endif
#if OLLIN_RT_SHADOWS
    // Branched at the call site (the fog/GI discipline): with caustics off the
    // branch is untaken and the fragment executes exactly the prior instructions,
    // which is what keeps a caustics-free frame byte-identical under fast math.
    if (light.causticsEnabled != 0) {
        c.rgb += ollin_caustics_add(in.position.xy, light, causticsTex);
    }
#endif
    if (light.fogColor.w > 0.0) {
        c.rgb = (light.fogColor.w > 1.5)
            ? ollin_apply_aerial(c.rgb, in.worldPos, in.position.xy, light,
                                 shadowMap, shadowSamp, iesProfiles, cookies)
            : ollin_apply_fog(c.rgb, in.worldPos, in.position.xy, light,
                              shadowMap, shadowSamp, iesProfiles, cookies);
    }
    return ollin_blend_ready(c);
}

// MARK: - Surface-mapped textured 3D mesh
//
// The textured path's second twin, for meshes carrying any of the PBR map set:
// a metallic-roughness map (glTF packing: roughness in g, metallic in b), an
// occlusion map (r), an emissive map, or a constant emissive factor, with the
// normal-map bend folded in behind its own gate so one pipeline serves every
// combination. A triplanar projection (texture for meshes with no uvs) is handled
// here too, behind its own gate. New code, so it may branch freely; the
// shipped textured/nm fragments stay verbatim and unmapped frames keep their
// exact codegen (the verbatim-plus-twin rule).
//
// The sampled channels compose with the per-batch finish: metallic/roughness
// multiply the finish's own values (`mat.metallic`/`mat.roughness` arrive
// carrying the composed factors), occlusion dims only the *indirect* terms
// (flat ambient, IBL ambient, GI bounce; direct light is untouched, the glTF
// convention), and emissive adds the surface's own light after shading, before
// the atmosphere. The metallic-roughness and occlusion maps are data (non-sRGB
// texture views); the emissive map is color (sRGB, sampled back linear).
// Per-pixel metallic/roughness reach the shading tail through the hand-synced
// twins `meshLitColorMapped` / `ollin_pbr_ibl_ambient_mapped`.
// A height map (also data) adds parallax occlusion: the fragment marches the
// eye ray through the map's relief and shifts the uv every other map reads,
// so a flat triangle reads as carved. Shading only, by construction: depth,
// silhouettes, shadow rays, and reflections all keep the flat surface.

// The parallax march. The height map's r channel is height (1 = the surface
// plane, darker = carved in); the ray descends the normalized relief volume,
// depth 0 at the plane to 1 at the deepest point, `scale` being that full
// depth as a fraction of the uv tile. A linear search finds the first sample
// below the height field, then one secant step (treating the field between
// the last two samples as a straight line) lands the crossing.
//
// The uv step per unit depth projects the eye ray onto the tangent frame.
// With e = (V·T, V·B, V·N), one unit of depth moves the visible surface point
// by scale/e.z tangent units: u against the eye (content deeper in a recess
// appears from the far side, so the sample shifts away from the camera), and
// the v component with the *opposite* sign because the frame's bitangent
// (w · cross(N, T), the stored glTF handedness) points up the map image while
// v grows down it. Same basis as the normal-map bend; the sign was measured
// there, not assumed.
static inline float2 ollin_parallax_uv(float2 uv, float3 worldPos, float3 rawNormal,
                                       float4 rawTangent, float3 cameraPos,
                                       float scale, texture2d<float> heightTex,
                                       float wrap) {
    float3 N = normalize(rawNormal);
    float3 T = rawTangent.xyz;
    float tLen = length(T);
    float3 V = normalize(cameraPos - worldPos);
    float cosView = dot(V, N);
    // A degenerate frame (a seam's zero-length tangent) or a ray at/behind the
    // surface's own plane has nothing to march.
    if (tLen < 1e-6 || cosView <= 0.0) { return uv; }
    T /= tLen;
    float3 B = normalize(cross(N, T)) * rawTangent.w;
    float3 e = float3(dot(V, T), dot(V, B), cosView);
    // The divide is floored so a grazing ray stretches boundedly instead of
    // smearing without limit (the technique's known silhouette envelope).
    float2 stepUV = scale * float2(-e.x, e.y) / max(e.z, 0.1);
    // More layers at grazing angles, where each step crosses more texels.
    float layers = mix(32.0, 8.0, saturate(e.z));
    float layer = 1.0 / layers;
    float2 delta = stepUV * layer;
    // Explicit lod: the loop's exit varies per pixel, where implicit
    // derivatives are undefined. The march reads the map at its full size.
    float2 cur = uv;
    float surf = 1.0 - ollin_sample_wrapped_level0(heightTex, cur, wrap).r;
    if (surf <= 0.0) { return uv; }   // the plane itself: nothing carved here
    float depth = 0.0;
    float prevSurf = surf;
    for (int i = 0; i < 32 && depth < surf; ++i) {
        cur += delta;
        depth += layer;
        prevSurf = surf;
        surf = 1.0 - ollin_sample_wrapped_level0(heightTex, cur, wrap).r;
    }
    float after = surf - depth;                  // <= 0: how far below the field the ray ended
    if (after > 0.0) { return cur; }             // no crossing within the march (depth 1 bounds it)
    float before = prevSurf - (depth - layer);   // > 0: the previous sample's clearance
    float w = saturate(after / (after - before));
    return mix(cur, cur - delta, w);
}

// Triplanar projection, for meshes with no uvs at all (a marched isosurface or
// metaball skin, a grown or reconstructed shell): the base texture is projected
// flat along each of the three world axes and the three reads blend by how
// squarely the surface faces each axis, so any shape is covered with no unwrap
// and no seam line. `tiles` is 1 / the tile's world size; the weights sharpen
// by a fixed fourth power so a glancing projection (whose texture smears into
// streaks) hands over to the facing ones quickly; each axis flips its u with
// the surface's side so the picture reads unmirrored from either direction.
// The projection is anchored to the *world* (the vertex positions arrive with
// the model transform baked in, so the fragment has no other space): abutting
// meshes continue each other's pattern, and a mesh animated through the
// transform stack slides through it, the documented envelope.
static inline float3 ollin_triplanar_weights(float3 g) {
    float3 w = g * g;
    w *= w;
    return w / max(w.x + w.y + w.z, 1e-8);
}

struct TriplanarSurface {
    float4 color;    // the blended base-texture read
    float3 normal;   // the world-space shading normal (bent when a map is bound)
};

static inline TriplanarSurface ollin_triplanar_surface(float3 worldPos, float3 phase,
                                                       float3 rawNormal,
                                                       float tiles, float normalScale,
                                                       texture2d<float> baseTex,
                                                       texture2d<float> normalTex) {
    // The same settings the uv-mapped path reads through: the smaller copies, and
    // sixteen readings along the long axis of the footprint. A projected surface
    // is the one most likely to be a floor running away from the camera, so
    // leaving them off here is exactly where they are missed most.
    constexpr sampler tri(filter::linear, mip_filter::linear, address::repeat,
                          max_anisotropy(16));
    float3 g = normalize(rawNormal);
    float3 w = ollin_triplanar_weights(g);
    float3 s = sign(g);
    // The picture repeats every whole tile, so the origin brings only its part of
    // one (`OllinMaterial.triplanarPhase`).
    float3 p = worldPos * tiles + phase;
    // One frame per axis: u along the frame's `right`, v *down* the image (the
    // top-left texture origin), image-up the direction v decreases. Each frame
    // is right-handed (right x up = facing), which is what lets the normal map
    // decode in its usual green-up convention below.
    float2 uvX = float2(-s.x * p.z, -p.y);   // right (0,0,-s.x), up +y, facing (s.x,0,0)
    float2 uvY = float2( s.y * p.x,  p.z);   // right (s.y,0,0), up -z, facing (0,s.y,0)
    float2 uvZ = float2( s.z * p.x, -p.y);   // right (s.z,0,0), up +y, facing (0,0,s.z)
    TriplanarSurface out;
    out.color = baseTex.sample(tri, uvX) * w.x
              + baseTex.sample(tri, uvY) * w.y
              + baseTex.sample(tri, uvZ) * w.z;
    out.normal = g;
    if (normalScale <= 0.0) { return out; }
    // The normal map uses the same three projections, combined per plane: the
    // geometric normal is expressed in the plane's own frame, the map's
    // tangent-plane push adds onto it and the height components multiply (the
    // "whiteout" combine, which keeps the map's punch where the surface
    // already leans), and the result carries back to world space. A flat map
    // hands back exactly the geometric normal on every plane, so the bend
    // vanishes where the map does.
    float3 blended = float3(0.0);
    {
        const float3 right = float3(0.0, 0.0, -s.x);
        const float3 up = float3(0.0, 1.0, 0.0);
        const float3 facing = float3(s.x, 0.0, 0.0);
        float3 t = normalTex.sample(tri, uvX).xyz * 2.0 - 1.0;
        t.xy *= normalScale;
        float3 gp = float3(dot(g, right), dot(g, up), fabs(g.x));
        float3 c = float3(gp.xy + t.xy, gp.z * t.z);
        blended += (c.x * right + c.y * up + c.z * facing) * w.x;
    }
    {
        const float3 right = float3(s.y, 0.0, 0.0);
        const float3 up = float3(0.0, 0.0, -1.0);
        const float3 facing = float3(0.0, s.y, 0.0);
        float3 t = normalTex.sample(tri, uvY).xyz * 2.0 - 1.0;
        t.xy *= normalScale;
        float3 gp = float3(dot(g, right), dot(g, up), fabs(g.y));
        float3 c = float3(gp.xy + t.xy, gp.z * t.z);
        blended += (c.x * right + c.y * up + c.z * facing) * w.y;
    }
    {
        const float3 right = float3(s.z, 0.0, 0.0);
        const float3 up = float3(0.0, 1.0, 0.0);
        const float3 facing = float3(0.0, 0.0, s.z);
        float3 t = normalTex.sample(tri, uvZ).xyz * 2.0 - 1.0;
        t.xy *= normalScale;
        float3 gp = float3(dot(g, right), dot(g, up), fabs(g.z));
        float3 c = float3(gp.xy + t.xy, gp.z * t.z);
        blended += (c.x * right + c.y * up + c.z * facing) * w.z;
    }
    float len = length(blended);
    out.normal = (len > 1e-6) ? blended / len : g;
    return out;
}

fragment float4 ollin_mesh_maps_fragment(MeshTexturedNMOut in [[stage_in]],
                                         constant OllinLighting &light [[buffer(0)]],
                                         constant OllinMaterial &mat [[buffer(1)]],
                                         texture2d<float> baseColorTex [[texture(0)]],
                                         sampler samp [[sampler(0)]],
                                         depth2d_array<float> shadowMap [[texture(1)]],
                                         sampler shadowSamp [[sampler(1)]],
                                         texturecube_array<float> shadowCube [[texture(2)]],
                                         sampler shadowCubeSamp [[sampler(2)]],
                                         const device SDF3DGroupInstance *fields [[buffer(4)]],
                                         const device SDFNode3D *fieldNodes [[buffer(5)]],
                                         // The frame's whole light set and the per-tile lists the
                                         // cull wrote (buffers 8/9), read only past OLLIN_MAX_LIGHTS
                                         // (`light.sceneLightCount` gates it); one-element stand-ins
                                         // otherwise, so an ordinary frame never touches them.
                                         const device OllinLight *sceneLights [[buffer(8)]],
                                         const device uint *lightTiles [[buffer(9)]],
                                         texture2d<float> fieldShadowTex [[texture(3)]],
                                         // The volumes casting a shadow onto this pass's solids (buffer 11), read
                                         // only while `light.volumeShadowCount` is set; one zero entry otherwise.
                                         constant OllinVolumeShadow *volumeShadows [[buffer(11)]],
                                         texturecube<float> iblIrradiance [[texture(4)]],
                                         texturecube<float> iblPrefilter [[texture(5)]],
                                         texture2d<float> iblBRDF [[texture(6)]],
                                         texture2d<float> ltcMat [[texture(8)]],
                                         texture2d<float> ltcAmp [[texture(9)]],
                                         texture2d_array<float> iesProfiles [[texture(10)]],
                                         texture2d_array<float> cookies [[texture(11)]],
                                         texture2d<float> sheenLUT [[texture(12)]],
                                         texture2d<float> contactShadowTex [[texture(16)]],
                                         // The frame drawn once more with the glass taken out
                                         // (`sceneThroughGlass()`, tex 27), read along a
                                         // transmissive surface's own refracted direction; a
                                         // never-sampled stand-in when off (`sceneBehind.x` gates).
                                         texture2d<float> sceneBehindTex [[texture(27)]],
                                         // Its resolved depth (tex 28), the lens walk's ground; the same stand-in
                                         // rule.
                                         depth2d<float> sceneBehindDepthTex [[texture(28)]],
                                         // The lens walk's skip table (tex 30): the layer's nearest and farthest
                                         // depth by block and by region; the same stand-in rule.
                                         texture2d<float> sceneBehindBoundsTex [[texture(30)]],
                                         // How far each pixel's own surface runs on in depth (tex 31), which the
                                         // walk reads where a ray goes under one; the same stand-in rule.
                                         texture2d<float> sceneBehindSpanTex [[texture(31)]],
                                         constant OllinPeel &peel [[buffer(10), function_constant(kOllinPeel)]],
                                         depth2d<float> peelDepth [[texture(29), function_constant(kOllinPeel)]],
                                         texture2d<float> normalMapTex [[texture(17)]],
                                         texture2d<float> mrTex [[texture(18)]],
                                         texture2d<float> occlusionTex [[texture(19)]],
                                         texture2d<float> emissiveTex [[texture(20)]],
                                         texture2d<float> heightTex [[texture(21)]],
                                         texture2d<float> detailColorTex [[texture(22)]],
                                         texture2d<float> detailNormalTex [[texture(23)]],
                                         constant OllinDecals &decals [[buffer(2)]],
                                         texture2d_array<float> decalTex [[texture(24)]]
#if OLLIN_RT_SHADOWS
                                         , instance_acceleration_structure shadowAccel [[buffer(3)]]
                                         , const device OllinMeshVertex *meshVerts [[buffer(6)]]
                                         , const device uint *meshGeoOffsets [[buffer(7)]]
                                         , texture2d<float> rtReflectionTex [[texture(7)]]
                                         // The reflection G-buffer's world normal + coverage: the guide a
                                         // coarser layer's four taps are weighted by (tex 26); the same
                                         // never-sampled stand-in otherwise.
                                         , texture2d<float> rtReflectionGuideTex [[texture(26)]]
                                         , texture2d<float> giIrradianceTex [[texture(13)]]
                                         , texture2d<float> giDepthTex [[texture(14)]]
                                         , texture2d<float> giOffsetsTex [[texture(15)]]
                                         , texture2d<float> causticsTex [[texture(25)]]
#endif
                                         ) {
    // The hidden layer keeps only what lies behind the first layer, and never a
    // face turned away from the eye (the inside of a closed shape).
    if (kOllinPeel && ollin_peel_rejects(in.position.xy, in.position.z,
            dot(normalize(in.normal), normalize(light.cameraPosition.xyz - in.worldPos)),
            peelDepth, peel)) {
        discard_fragment();
    }
    // Parallax occlusion first: with a height map bound (and the tangent basis
    // the drawer verified), shift the uv every map below reads to where the
    // eye ray meets the carved relief. Gated on `mat.parallax`, zero on every
    // batch without a height map, so those keep sampling at the raw uv.
    float2 uv = in.uv;
    // The footprint the maps read through, taken from the plain uv before the
    // march moves it (see `ollin_sample_map`). Worked out here, where every lane
    // is still present, because a derivative needs all four of them.
    float2 duvdx = dfdx(in.uv), duvdy = dfdy(in.uv);
    bool marched = mat.parallax > 0.0;
    if (marched) {
        uv = ollin_parallax_uv(in.uv, in.worldPos, in.normal, in.tangent,
                               light.cameraPosition.xyz, mat.parallax, heightTex,
                               mat.uvWrap);
    }
    // Triplanar first: with that gate up (a mesh with no uvs to map through),
    // the base color and any normal map read by world position instead of uv,
    // and the bend needs no tangent basis (the projection carries its own
    // frames). Per-batch state, so the branch is uniform across the draw;
    // every uv-mapped mesh keeps the path below.
    float4 tex;
    float3 N;
    if (mat.triplanar > 0.0) {
        TriplanarSurface triSurf = ollin_triplanar_surface(in.worldPos, mat.triplanarPhase.xyz,
                                                           in.normal, mat.triplanar,
                                                           mat.normalScale, baseColorTex,
                                                           normalMapTex);
        tex = triSurf.color;
        N = triSurf.normal;
    } else {
        tex = ollin_sample_map(baseColorTex, samp, uv, mat.uvWrap, marched, duvdx, duvdy);
        // The normal-map bend, exactly the nm twin's math but behind its gate: this
        // pipeline also serves meshes whose only map is metallic-roughness or
        // emissive, whose tangent slots are zero and must never be read.
        N = normalize(in.normal);
        if (mat.normalScale > 0.0) {
            float3 gn = in.normal;
            float3 t = in.tangent.xyz;
            float3 b = cross(gn, t) * in.tangent.w;
            float3 nmS = ollin_sample_map(normalMapTex, samp, uv, mat.uvWrap,
                                          marched, duvdx, duvdy).xyz * 2.0 - 1.0;
            nmS.xy *= mat.normalScale;
            float3 bent = t * nmS.x + b * nmS.y + gn * nmS.z;
            float bentLen = length(bent);
            N = (bentLen > 1e-6) ? bent / bentLen : normalize(gn);
        }
    }
    float3 base = tex.rgb * srgbToLinear(in.color.rgb);
    float alpha = in.color.a * tex.a;
    // Detail maps: a finer texture pair tiled `mat.detailScale` times across
    // the base uv (repeat-sampled; the shared sampler clamps). The drawer
    // packs the gates only for a verified uv-mapped mesh, never with
    // triplanar, so every other batch keeps `detailScale` zero and skips this
    // whole block.
    if (mat.detailScale > 0.0) {
        // Same settings as every other map read: a detail pair is tiled many
        // times over the base uv, so it is the *first* thing to break up under
        // minification if it has no smaller copies to fall back on.
        constexpr sampler detailSamp(filter::linear, mip_filter::linear,
                                     address::repeat, max_anisotropy(16));
        float2 duv = uv * mat.detailScale;
        if (mat.detailGates.x > 0.0) {
            // The color map is data with 128 gray the neutral: the sample × 2
            // multiplies the base color, eased in by `detailAmount`.
            float3 d = detailColorTex.sample(detailSamp, duv).rgb;
            base *= mix(float3(1.0), d * 2.0, mat.detailAmount);
        }
        if (mat.detailGates.y > 0.0) {
            // Reoriented normal mapping (the quaternion-rotation blend): the
            // detail normal is rotated to follow the surface the base normal
            // map describes, so the fine grain follows the base relief instead
            // of overwriting it. The bent normal is recomputed from scratch
            // here (one extra base sample, paid only when detail is on) so
            // the shipped resolve above stays textually untouched.
            float3 gn = in.normal;
            float3 t = in.tangent.xyz;
            float3 b = cross(gn, t) * in.tangent.w;
            float3 nb = float3(0.0, 0.0, 1.0);
            if (mat.normalScale > 0.0) {
                nb = ollin_sample_map(normalMapTex, samp, uv, mat.uvWrap,
                                      marched, duvdx, duvdy).xyz * 2.0 - 1.0;
                nb.xy *= mat.normalScale;
                float nbLen = length(nb);
                if (nbLen > 1e-6) { nb /= nbLen; }
            }
            float3 nd = detailNormalTex.sample(detailSamp, duv).xyz * 2.0 - 1.0;
            nd.xy *= mat.detailAmount;
            float ndLen = length(nd);
            if (ndLen > 1e-6) { nd /= ndLen; }
            // The half-vector construction: with the detail flat (0,0,1) the
            // result is exactly the base normal, so the blend vanishes where
            // the detail map does.
            float3 tq = float3(nb.xy, nb.z + 1.0);
            float3 uq = float3(-nd.xy, nd.z);
            float3 r = tq * dot(tq, uq) - uq * tq.z;
            float3 bent = t * r.x + b * r.y + gn * r.z;
            float bentLen = length(bent);
            N = (bentLen > 1e-6) ? bent / bentLen : normalize(gn);
        }
    }
    // Projected decals: each of the frame's decal boxes whose volume holds
    // this fragment stamps its picture over the base color before lighting,
    // so the shading treats it as paint (it takes the surface's own finish).
    // In call order, a later decal composites over an earlier one. `count` is
    // the gate: a frame that places none skips the loop entirely.
    if (decals.count > 0) {
        constexpr sampler decalSamp(filter::linear, address::clamp_to_edge);
        float4 wp1 = float4(in.worldPos, 1.0);
        float3 gN = normalize(in.normal);
        for (int i = 0; i < decals.count; ++i) {
            constant OllinDecal &d = decals.decals[i];
            float3 p = float3(dot(d.row0, wp1), dot(d.row1, wp1), dot(d.row2, wp1));
            if (fabs(p.x) > 0.5 || fabs(p.y) > 0.5 || fabs(p.z) > 0.5) { continue; }
            // A surface turned edge-on to the projection fades the decal out
            // instead of smearing it down the surface; the box's depth ends
            // soften too, so a receiver near the far planes never hard-clips.
            float facing = dot(gN, -d.axis.xyz);
            float fade = smoothstep(0.05, 0.35, facing)
                       * (1.0 - smoothstep(0.4, 0.5, fabs(p.z)));
            if (fade <= 0.0) { continue; }
            // +y in box space reads as the image's top (the cookie rule).
            float2 duv = float2(p.x + 0.5, 0.5 - p.y);
            float4 s = decalTex.sample(decalSamp, duv, (uint)max(d.params.x, 0.0));
            // Premultiplied compositing with one scale on both halves, so
            // opacity and the fades dim the stamp without fringing its edges.
            float k = d.params.w * fade;
            base = base * (1.0 - s.a * k) + s.rgb * k;
        }
    }
    // Resolve the per-pixel surface: the composed metallic/roughness factors in
    // `mat` times the sampled channels, the occlusion ramp 1 + s·(ao − 1), and
    // the emissive factor times its map when one is bound.
    float pxMetal = mat.metallic;
    float pxRough = mat.roughness;
    float pxAO = 1.0;
    if (mat.mrGate > 0.0) {
        float4 mr = ollin_sample_map(mrTex, samp, uv, mat.uvWrap, marched, duvdx, duvdy);
        pxRough = mat.roughness * mr.g;
        pxMetal = mat.metallic * mr.b;
    }
    if (mat.occlusionStrength > 0.0) {
        float occ = ollin_sample_map(occlusionTex, samp, uv, mat.uvWrap, marched, duvdx, duvdy).r;
        pxAO = 1.0 + mat.occlusionStrength * (occ - 1.0);
    }
    float3 emissive = mat.emissive.rgb;
    if (mat.emissive.w > 0.0) {
        emissive *= ollin_sample_map(emissiveTex, samp, uv, mat.uvWrap, marched, duvdx, duvdy).rgb;
    }
    // The surface glowing in its own color: the resolved base (fill, base color,
    // vertex color, texture, detail, and decals all in) times the intensity,
    // added beside the constant factor so a vertex-colored mesh keeps each
    // vertex's hue instead of washing toward one color. Zero leaves the sum
    // untouched, so a mesh without it renders the bytes it always did.
    emissive += mat.emissiveIntensity * base;
    // The spread of shading normals under this pixel, on the fully resolved normal (map,
    // detail map, and decals all included, since each of them turns the surface). Taken
    // here rather than where `N` was last written, because the derivatives compare the
    // pixels of a quad and so belong in control flow every pixel of it reaches. Zero
    // while the frame is not filtering (`specularAntialiasing()`).
    float roughKernel = ollin_ndf_filter_kernel(N, light.specularFilter);
    // Which lights this pixel shades against: the frame's inline set (an ordinary
    // frame, unchanged), or this pixel's own tile of the light grid.
    OllinLightSet lightSet = ollin_light_set(light, sceneLights, lightTiles, in.position.xy);
    float4 meshFieldShadow = ollin_resolve_mesh_field_shadow(in.position.xy, in.worldPos, in.normal,
                                                             light, fields, fieldNodes, fieldShadowTex);
    if (light.contactShadow.x > 0.0) {
        constexpr sampler contactSamp(filter::linear, address::clamp_to_edge);
        float2 cts = float2(contactShadowTex.get_width(), contactShadowTex.get_height());
        meshFieldShadow *= contactShadowTex.sample(contactSamp,
            in.position.xy * light.contactShadow.y / max(cts, float2(1.0)));
    }
    // A cloud's shadow (`drawVolume` under `castShadows()`): each volume's light
    // transmittance toward each caster, folded into the same per-caster dimmer.
    // A count of 0 leaves the branch untaken, byte-identical.
    if (light.volumeShadowCount > 0) {
        meshFieldShadow *= ollin_resolve_volume_shadow(in.worldPos, light, volumeShadows);
    }
#if OLLIN_RT_SHADOWS
    // This fragment's one ray query, handed to everything below that traces.
    OllinRayQuery rtQuery;
    float4 rtShadow = meshRTShadowAll(in.worldPos, in.normal, light, shadowAccel, rtQuery);
    float4 rtThickness = float4(0.0);
    if (mat.scatterStrength > 0.0 && mat.scatter.w > 0.0) {
        rtThickness = meshRTThicknessAll(in.worldPos, in.normal, light, shadowAccel, rtQuery);
    }
    float4 c = meshLitColorMapped(base, alpha, N, in.worldPos, pxMetal, pxRough, pxAO, mat, light, lightSet,
                            shadowMap, shadowSamp, shadowCube, shadowCubeSamp,
                            ltcMat, ltcAmp, iesProfiles, cookies, sheenLUT, iblBRDF,
                            rtShadow, float4(-1.0), meshFieldShadow, rtThickness, in.tangent,
                            roughKernel);
#else
    float4 c = meshLitColorMapped(base, alpha, N, in.worldPos, pxMetal, pxRough, pxAO, mat, light, lightSet,
                            shadowMap, shadowSamp, shadowCube, shadowCubeSamp,
                            ltcMat, ltcAmp, iesProfiles, cookies, sheenLUT, iblBRDF,
                            float4(-1.0), meshFieldShadow, float4(0.0), in.tangent, roughKernel);
#endif
#if OLLIN_RT_SHADOWS
    float3 gi = float3(0.0);
    if (light.giOrigin.w > 0.0 && mat.shadingModel != 2) {
        float3 giView = normalize(light.cameraPosition.xyz - in.worldPos);
        gi = ollin_gi_sample_cascaded(in.worldPos, N, giView, light,
                             giIrradianceTex, giDepthTex, giOffsetsTex);
    }
#endif
    if (mat.shadingModel == 3 && light.iblEnabled != 0) {
        float3 viewDir = normalize(light.cameraPosition.xyz - in.worldPos);
#if OLLIN_RT_SHADOWS
        float4 deferredRefl = float4(0.0);
        if (ollin_rt_reflects(light) && light.rtReflectionDeferred != 0) {
            deferredRefl = ollin_rt_reflection_read(rtReflectionTex, rtReflectionGuideTex,
                                                    in.position.xy, in.normal, light);
        }
#endif
        // The whole environment ambient is indirect light, so the occlusion map
        // dims all of it (diffuse and specular alike, the real-time treatment).
        // The scene standing behind this surface, read where its own refracted view ray
        // leaves the body (`sceneThroughGlass()`). Taken here rather than inside the
        // ambient because only the fragment holds a world position on every GPU. The
        // gate is off unless the renderer bound the layer, so every other frame is
        // byte-identical.
        float4 sceneBehind = float4(0.0);
        if (light.sceneBehind.x > 0.0 && mat.transmission > 0.0) {
            sceneBehind = ollin_scene_refraction(in.worldPos, N, viewDir,
                                                 mat, light, sceneBehindTex, sceneBehindDepthTex,
                                                 sceneBehindBoundsTex, sceneBehindSpanTex);
        }
        c.rgb += pxAO * ollin_pbr_ibl_ambient_mapped(base, N, viewDir, pxMetal, pxRough, mat, light,
                                       iblIrradiance, iblPrefilter, iblBRDF, sheenLUT
#if OLLIN_RT_SHADOWS
                                       , in.worldPos, shadowAccel, rtQuery, meshVerts, meshGeoOffsets,
                                       deferredRefl, ltcAmp, iesProfiles, cookies, gi,
                                       giIrradianceTex, giDepthTex, giOffsetsTex
#endif
                                       , in.tangent
#if OLLIN_RT_SHADOWS
                                       , float4(0.0), float3(0.0)   // a mesh traces its own exit
#endif
                                       , sceneBehind, roughKernel);
    } else if (light.iblEnabled != 0 && mat.shadingModel != 2) {
#if OLLIN_RT_SHADOWS
        if (light.giOrigin.w > 0.0) {
            c.rgb += gi * base * pxAO;
        } else {
            c.rgb += ollin_ibl_flat_ambient(base, N, light, iblIrradiance) * pxAO;
        }
#else
        c.rgb += ollin_ibl_flat_ambient(base, N, light, iblIrradiance) * pxAO;
#endif
    }
#if OLLIN_RT_SHADOWS
    else if (light.giOrigin.w > 0.0 && mat.shadingModel != 2) {
        c.rgb += gi * base * ((mat.shadingModel == 3 ? (1.0 - pxMetal) : 1.0) * pxAO);
    }
#endif
    // The surface's own light: on before the atmosphere (emission is radiance
    // leaving the surface, so distance fogs it like everything else).
    c.rgb += emissive;
#if OLLIN_RT_SHADOWS
    // Branched at the call site (the fog/GI discipline): with caustics off the
    // branch is untaken and the fragment executes exactly the prior instructions,
    // which is what keeps a caustics-free frame byte-identical under fast math.
    if (light.causticsEnabled != 0) {
        c.rgb += ollin_caustics_add(in.position.xy, light, causticsTex);
    }
#endif
    if (light.fogColor.w > 0.0) {
        c.rgb = (light.fogColor.w > 1.5)
            ? ollin_apply_aerial(c.rgb, in.worldPos, in.position.xy, light,
                                 shadowMap, shadowSamp, iesProfiles, cookies)
            : ollin_apply_fog(c.rgb, in.worldPos, in.position.xy, light,
                              shadowMap, shadowSamp, iesProfiles, cookies);
    }
    return ollin_blend_ready(c);
}

// MARK: - Matcap 3D mesh
//
// A "material capture": the whole surface look — clay, brushed metal, waxy skin — is
// baked into one sphere texture, sampled by the *view-space* normal. It's independent
// of the scene lights (the lighting is painted into the matcap), so it carries none of
// the `OllinLighting`/`OllinMaterial`/shadow machinery — just the matcap texture. The
// mapping is the standard one: the view-space normal's xy, remapped to 0…1, indexes the
// sphere (a normal facing the camera samples the matcap's center, one facing up samples
// its top). Tinted by the baked vertex color (`fill`), so `fill(.white)` shows the
// matcap as-is and other fills recolor it — the textured path's convention.

struct MeshMatcapOut {
    float4 position [[position]];
    float2 uv;        // sphere lookup from the view-space normal
    float4 color;     // baked tint (fill); alpha = opacity
    float3 viewNormal;   // the view-space normal and position, for the hidden layer's
    float3 viewPos;      // facing test (the fragment has no camera of its own)
};

vertex MeshMatcapOut ollin_mesh_matcap_vertex(uint vid [[vertex_id]],
                                              const device OllinMeshVertex *verts [[buffer(0)]],
                                              constant Uniforms3D &u [[buffer(2)]]) {
    OllinMeshVertex v = verts[vid];
    MeshMatcapOut out;
    float4 viewPos = u.view * float4(v.position.xyz, 1.0);
    out.position = u.projection * viewPos;
    out.viewPos = viewPos.xyz;
    // View-space normal: the world normal rotated into camera space (upper 3×3 of the
    // view matrix, a rigid camera transform, so no normal matrix needed).
    float3 vn = normalize(float3x3(u.view[0].xyz, u.view[1].xyz, u.view[2].xyz) * v.normal.xyz);
    out.viewNormal = vn;
    // Sphere lookup: xy → 0…1, with v flipped for the top-left texture origin (a normal
    // pointing up should read the top of the matcap).
    out.uv = float2(vn.x, -vn.y) * 0.5 + 0.5;
    out.color = v.color;
    return out;
}

fragment float4 ollin_mesh_matcap_fragment(MeshMatcapOut in [[stage_in]],
                                           texture2d<float> matcap [[texture(0)]],
                                           sampler samp [[sampler(0)]],
                                           constant OllinPeel &peel [[buffer(10), function_constant(kOllinPeel)]],
                                           depth2d<float> peelDepth [[texture(29), function_constant(kOllinPeel)]]) {
    // The hidden layer keeps only what lies behind the first layer, and never a
    // face turned away from the eye (the inside of a closed shape); the eye is the
    // view space's origin.
    if (kOllinPeel && ollin_peel_rejects(in.position.xy, in.position.z,
            dot(normalize(in.viewNormal), normalize(-in.viewPos)), peelDepth, peel)) {
        discard_fragment();
    }
    // The matcap is an sRGB texture, so the sample comes back already linear; tint it by
    // the linearized fill and output straight-alpha linear into the float target.
    float4 tex = matcap.sample(samp, in.uv);
    return ollin_blend_ready(float4(tex.rgb * srgbToLinear(in.color.rgb), in.color.a));
}

// MARK: - Picture-painted 3D mesh
//
// A mesh colored by a picture as a camera saw it: each point of the surface
// shows the pixel that camera had of it. The drawer works out, for every
// vertex, where the point stood in the picture when it was painted, and hands
// that over as three numbers that run straight across a triangle (the place
// times its distance from the camera, and that distance). Their ratio is the
// place in the picture, and it is taken here for each pixel, so a wall-sized
// triangle seen at a slant is still exact. The mesh may have moved since it
// was painted: the numbers are of where it stood, the position of where it is.
//
// The vertex's `color` slot carries those numbers (xy = the place times w,
// w = the distance) and its `tangent` slot the fill as four half floats, since
// the paint leaves no room for a color of its own. Unlit: the picture already
// holds the light of the room it was taken in.

struct MeshPictureOut {
    float4 position [[position]];
    float4 paint;        // the place in the picture, 0…1 from its top left, times w; w = the distance
    float4 painted [[centroid_perspective]];   // the same, where the surface covers the pixel
    float4 tint;         // the fill, straight alpha
    float3 viewNormal;   // the view-space normal and position, for the hidden layer's
    float3 viewPos;      // facing test (the fragment has no camera of its own)
};

vertex MeshPictureOut ollin_mesh_picture_vertex(uint vid [[vertex_id]],
                                                const device OllinMeshVertex *verts [[buffer(0)]],
                                                constant Uniforms3D &u [[buffer(2)]]) {
    OllinMeshVertex v = verts[vid];
    MeshPictureOut out;
    float4 viewPos = u.view * float4(v.position.xyz, 1.0);
    out.position = u.projection * viewPos;
    out.viewPos = viewPos.xyz;
    out.viewNormal = normalize(float3x3(u.view[0].xyz, u.view[1].xyz, u.view[2].xyz) * v.normal.xyz);
    out.paint = v.color;
    out.painted = v.color;
    out.tint = float4(v.tangent);
    return out;
}

// The picture under one pixel of a surface, tinted, or nothing at all. `squares`
// reads an enlarged picture's pixels as hard squares, by the rule a picture drawn
// flat keeps (`ollin_picture_square`). A pass that keeps depth draws nothing where
// the picture covers nothing, since nothing there can hide what is behind it.
static inline float4 ollin_mesh_picture(MeshPictureOut in, texture2d<float> picture, sampler samp,
                                        bool squares, constant OllinPeel &peel, depth2d<float> peelDepth) {
    // The place in the picture, and how fast it moves across the screen, both
    // taken before anything is thrown away: a read after a per-pixel discard
    // has no footprint of its own to choose a level from.
    float2 uv = in.paint.xy / max(in.paint.w, 1e-20);
    float2 across = dfdx(uv), down = dfdy(uv);
    if (kOllinPeel && ollin_peel_rejects(in.position.xy, in.position.z,
            dot(normalize(in.viewNormal), normalize(-in.viewPos)), peelDepth, peel)) {
        discard_fragment();
    }
    // Behind the camera that took the picture, or outside what it saw, there
    // is no pixel to paint with, and nothing is drawn: not even depth. That is
    // asked where the surface covers the pixel and not at the pixel's center,
    // which at the surface's own edge can lie past it and so past the picture:
    // asked there, the pixels the edge half covers were thrown away, and the
    // edge lost the soft half of its steps. The hair of room is the rounding of
    // a place exactly on the picture's edge.
    float2 covered = in.painted.xy / max(in.painted.w, 1e-20);
    if (in.painted.w <= 0.0 || any(covered < -1e-5) || any(covered > 1.0 + 1e-5)) { discard_fragment(); }
    // The picture is an sRGB texture, so the sample is linear and premultiplied
    // (the image path's convention); the fill tints it, white leaving it as it was.
    PictureSquare read;
    read.enlarged = false;
    if (squares) {
        read = ollin_picture_square(float2(picture.get_width(), picture.get_height()), float4(0.0, 0.0, 1.0, 1.0), uv);
    }
    float4 c = read.enlarged ? picture.read(read.texel) : picture.sample(samp, uv, gradient2d(across, down));
    return ollin_image_tinted(c, in.tint);
}

fragment float4 ollin_mesh_picture_fragment(MeshPictureOut in [[stage_in]],
                                            texture2d<float> picture [[texture(0)]],
                                            sampler samp [[sampler(0)]],
                                            constant OllinPeel &peel [[buffer(10), function_constant(kOllinPeel)]],
                                            depth2d<float> peelDepth [[texture(29), function_constant(kOllinPeel)]]) {
    return ollin_blend_ready_premultiplied(ollin_mesh_picture(in, picture, samp, false, peel, peelDepth));
}

fragment float4 ollin_mesh_picture_squares_fragment(MeshPictureOut in [[stage_in]],
                                                    texture2d<float> picture [[texture(0)]],
                                                    sampler samp [[sampler(0)]],
                                                    constant OllinPeel &peel [[buffer(10), function_constant(kOllinPeel)]],
                                                    depth2d<float> peelDepth [[texture(29), function_constant(kOllinPeel)]]) {
    return ollin_blend_ready_premultiplied(ollin_mesh_picture(in, picture, samp, true, peel, peelDepth));
}

// MARK: - Depth-only 3D mesh
//
// A mesh that hides what is behind it and shows nothing of itself: its pipeline
// writes depth with every color channel masked off, so whatever was already on
// the canvas there (a camera's picture of the real thing this mesh stands for)
// stays, and anything drawn later behind it fails the depth test. The vertex
// stage is the picture mesh's; the color returned here is never written.

fragment float4 ollin_mesh_occluder_fragment(MeshPictureOut in [[stage_in]]) {
    return ollin_blend_ready(float4(0.0));
}

// MARK: - Mesh normal G-buffer
//
// A depth-tested pass that writes each mesh's view-space surface normal into a float
// target, so the ambient-occlusion combine can read a true normal instead of
// reconstructing one from depth (which is ambiguous at a concave seam and flickers
// slightly as the camera turns). Same vertex stream + camera as the lit pass; the
// material is ignored, so the solid / textured / matcap meshes all feed it.
//
// The frame is the same camera view space the occlusion estimator works in
// (`ollin_ssao_viewpos`): x right, y up, looking down −z. That estimator's `-ndcY`
// term converts its top-down uv back into this y-up frame, so the reconstructed
// normal it currently builds (and therefore the one stored here) is just the world
// normal rotated by the view matrix, with no extra Y flip. Alpha 1 marks "a real
// surface normal is here"; the pass is MSAA-resolved, so a silhouette pixel resolves to
// a coverage-weighted normal with alpha = its coverage (the AO renormalizes, recovering
// the direction). A pixel the pass didn't cover stays at the cleared alpha 0, and the AO
// shader falls back to depth reconstruction there (so a mesh-free or mixed region degrades
// gracefully).

struct MeshNormalOut {
    float4 position [[position]];
    float3 viewNormal;   // view-space normal, interpolated
};

vertex MeshNormalOut ollin_mesh_normal_vertex(uint vid [[vertex_id]],
                                              const device OllinMeshVertex *verts [[buffer(0)]],
                                              constant Uniforms3D &u [[buffer(2)]]) {
    OllinMeshVertex v = verts[vid];
    MeshNormalOut out;
    out.position = u.projection * (u.view * float4(v.position.xyz, 1.0));
    // World → view normal: the upper 3×3 of the view matrix (a rigid camera transform,
    // so no normal matrix needed), the same transform the matcap path uses.
    out.viewNormal = float3x3(u.view[0].xyz, u.view[1].xyz, u.view[2].xyz) * v.normal.xyz;
    return out;
}

fragment float4 ollin_mesh_normal_fragment(MeshNormalOut in [[stage_in]]) {
    return float4(normalize(in.viewNormal), 1.0);     // alpha 1 = real surface normal
}

// MARK: - Reflection G-buffer
//
// The deferred ray-traced-reflection pre-pass's surface buffer: re-render the meshes
// (same dedicated-re-encode pattern as the mesh-normal pass above, single-sample;
// the reflection layer is jitter-supersampled temporally, so it needs no MSAA) writing
// the *world-space* normal (the reflection ray reflects in world space, unlike the
// SSAO's view-space normal) plus the per-vertex metalness / roughness the reflection
// trace reads (`normal.w` / `position.w`, the same baked slots the hit shade uses).
// Depth-tested + writing into its own depth, which the trace pass then reconstructs
// world positions from. Alpha 1 marks "a mesh surface is here"; a cleared pixel
// (alpha 0) traces nothing.

struct MeshGBufferOut {
    float4 position [[position]];
    float3 worldNormal;
    float metalness;
    float roughness;
};

struct MeshGBufferFragOut {
    float4 normal [[color(0)]];     // world-space normal; alpha 1 = surface present
    float4 material [[color(1)]];   // x = metalness, y = roughness
};

vertex MeshGBufferOut ollin_mesh_gbuffer_vertex(uint vid [[vertex_id]],
                                                const device OllinMeshVertex *verts [[buffer(0)]],
                                                constant Uniforms3D &u [[buffer(2)]]) {
    OllinMeshVertex v = verts[vid];
    MeshGBufferOut out;
    out.position = u.projection * (u.view * float4(v.position.xyz, 1.0));
    out.worldNormal = v.normal.xyz;
    out.metalness = v.normal.w;
    out.roughness = v.position.w;
    return out;
}

fragment MeshGBufferFragOut ollin_mesh_gbuffer_fragment(MeshGBufferOut in [[stage_in]],
                                                       constant float &ceiling [[buffer(0)]]) {
    MeshGBufferFragOut out;
    // The normal's alpha says "a traced reflection stands behind this texel", which is
    // both halves of the trace's own question: a surface is here, and it is smooth
    // enough to be worth a ray (past ~0.55 the fragment's glossy blend lands wholly on
    // the environment, so the trace skips it). One flag then answers the trace and the
    // half-size layer's upsample guide alike, and a mirror beside a rough neighbor
    // never reads that neighbor's empty texel as a reflection of nothing.
    // The ceiling is 0.55 for the mirror path and the sketch's glossy ceiling where
    // `glossyReflections()` widened it: a lobe-traced ray keeps earning its place further
    // up the roughness range, because it carries the spread the fragment would otherwise
    // have to borrow from the environment.
    float smoothEnough = clamp(in.roughness, 0.0, 1.0) < ceiling ? 1.0 : 0.0;
    out.normal = float4(normalize(in.worldNormal), smoothEnough);
    out.material = float4(clamp(in.metalness, 0.0, 1.0), clamp(in.roughness, 0.0, 1.0), 0.0, 1.0);
    return out;
}

// MARK: - Subsurface-scatter mask
//
// The subsurface-scattering blur's per-pixel control surface: re-render the meshes
// (the same dedicated-re-encode pattern as the passes above, single-sample, blending
// off) writing the projected blur step, a mark, the view-space depth, and the
// material's diffusion-profile index. Every solid mesh rasterizes depth-tested into
// the pass's own depth, so an occluder in front of a scattering surface suppresses
// it; a non-scattering mesh writes mark 0 and only ever occludes. A cleared pixel
// (all zero) is background: the blur passes through and its depth guard reads the
// zero depth as a hard gap, so background color never bleeds into a surface.

struct MeshScatterOut {
    float4 position [[position]];
    float viewDepth;     // positive view-space depth, world units
};

vertex MeshScatterOut ollin_mesh_scatter_vertex(uint vid [[vertex_id]],
                                                const device OllinMeshVertex *verts [[buffer(0)]],
                                                constant Uniforms3D &u [[buffer(2)]]) {
    OllinMeshVertex v = verts[vid];
    float4 viewPos = u.view * float4(v.position.xyz, 1.0);
    MeshScatterOut out;
    out.position = u.projection * viewPos;
    out.viewDepth = -viewPos.z;
    return out;
}

fragment float4 ollin_mesh_scatter_fragment(MeshScatterOut in [[stage_in]],
                                            constant float4 &scatter [[buffer(0)]],
                                            constant Uniforms3D &u [[buffer(2)]]) {
    // scatter = (radius in world units, mark, profile index, unused). The stored
    // step is the radius projected at this fragment's depth, in uv units of the
    // frame's height axis: projection[1][1] maps view height to clip at unit
    // depth, halved because clip spans −1…1 while uv spans 0…1. An orthographic
    // projection ([3][3] is exactly 1) has no depth division.
    bool ortho = u.projection[3].w == 1.0;
    float w = ortho ? 1.0 : max(in.viewDepth, 1e-4);
    float stepUV = scatter.x * u.projection[1].y * 0.5 / w;
    return float4(stepUV, scatter.y, in.viewDepth, scatter.z);
}

// MARK: - Wireframe 3D mesh
//
// Draws a mesh's triangle edges only (the faces are see-through), unlit. The mesh
// path expands indices into a flat triangle list (every 3 vertices = one triangle),
// so the vertex shader derives barycentric coordinates from `vid % 3` with no extra
// vertex attribute. The fragment lights up where any barycentric coordinate nears 0
// (an edge), fading the rest. The edge color is the baked vertex color (`stroke`),
// and the line width is stored in `position.w` (a wireframe has no specular to store there).

struct MeshWireOut {
    float4 position [[position]];
    float4 color;        // edge color (the stroke), straight RGBA
    float3 bary;         // barycentric coordinates across the triangle
    float lineWidth;     // edge width in pixels (from strokeWeight)
};

vertex MeshWireOut ollin_mesh_wireframe_vertex(uint vid [[vertex_id]],
                                               const device OllinMeshVertex *verts [[buffer(0)]],
                                               constant Uniforms3D &u [[buffer(2)]]) {
    OllinMeshVertex v = verts[vid];
    MeshWireOut out;
    out.position = u.projection * (u.view * float4(v.position.xyz, 1.0));
    out.color = v.color;
    out.lineWidth = max(v.position.w, 0.5);
    uint k = vid % 3;
    out.bary = float3(k == 0 ? 1.0 : 0.0, k == 1 ? 1.0 : 0.0, k == 2 ? 1.0 : 0.0);
    return out;
}

fragment float4 ollin_mesh_wireframe_fragment(MeshWireOut in [[stage_in]]) {
    // Screen-space distance to the nearest edge: a barycentric coordinate goes to 0 on
    // the edge opposite its vertex, so min(bary) is 0 on any edge. `fwidth` makes the
    // line a constant pixel width under any transform.
    float3 d = fwidth(in.bary) * in.lineWidth;
    float3 a = smoothstep(float3(0.0), d, in.bary);
    float coverage = 1.0 - min(min(a.x, a.y), a.z);   // 1 on an edge, 0 in the interior
    if (coverage <= 0.0) discard_fragment();
    // Perceptual coverage keeps the thin lines evenly dark at any angle (the thin-stroke
    // remap), straight alpha into the linear target.
    return ollin_blend_ready(float4(srgbToLinear(in.color.rgb), in.color.a * perceptualCoverage(coverage)));
}

