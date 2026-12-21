#ifndef OLLIN_SHADER_TYPES_H
#define OLLIN_SHADER_TYPES_H

// Single source of truth for the structs shared between Swift (CPU) and the
// Metal shaders (GPU). Each layout is defined once, here, so a field can never
// drift between the two sides and silently corrupt memory.
//
// It's consumed three ways:
//   - Swift imports it through the `COllinShaders` C module (whose bridge
//     header re-includes this file), so `OllinVertex`, `Uniforms`, and
//     `SDFInstance` are ordinary Swift structs.
//   - `ShaderCore.metal` (the first shader segment) `#include`s it for the
//     GPU-side definitions.
//   - At runtime the shader source is compiled with `makeLibrary(source:)`,
//     which has no include search path, so `MetalRenderer` splices this file's
//     text in place of the `#include` directive. That's why the header ships
//     beside the shader segments as a resource. A precompiled metallib, by
//     contrast, resolves the include at build time and never goes through that.
//
// Vector and matrix fields use the `simd_*` spellings: on the CPU side those
// come from <simd/simd.h> and the Swift importer maps them to
// SIMD2<Float> / SIMD4<Float> / simd_float3x3; on the GPU side they're aliased
// onto Metal's own vector types below.

#ifdef __METAL_VERSION__
// Metal: the vector and matrix types come from <metal_stdlib>, already included
// (with `using namespace metal;`) ahead of this header. Alias the `simd_*`
// names the structs use onto them. Aliasing to the identical type is legal even
// if those names were already visible, so this stays conflict-free.
typedef float2   simd_float2;
typedef float4   simd_float4;
typedef float3x3 simd_float3x3;
typedef float4x4 simd_float4x4;
#else
#include <simd/simd.h>
#endif

// A half-precision float4 shared across the boundary: Metal reads it as a
// native half4; the CPU side stores the four Float16 bit patterns in a
// simd_ushort4 (same 8-byte size and alignment), packed with
// `Float16.bitPattern`. Used where 8 bytes must carry a direction + sign
// (a mesh vertex's tangent) without widening the stride.
#ifdef __METAL_VERSION__
typedef half4 OllinHalf4;
#else
typedef simd_ushort4 OllinHalf4;
#endif

// One vertex of tessellated (triangle-path) geometry: float2 @0, float2 @8,
// float4 @16, for a stride of 32 — `aa` lives in what was the float2→float4
// alignment padding, so the stride (and the triangle buffer/ring) is unchanged.
// The triangle pipeline ignores `aa`; the fringe pipeline (`ollin_fringe_vertex`)
// reads `aa` as the AA coverage interpolants (how far inside the stroke's nearer
// edge the vertex sits, then how far inside the opposite one, in fringe widths
// counted from half a fringe outside the edge; the fragment turns the pair into
// how much of the pixel the stroke covers, see `ollin_fringe_coverage`), with
// the stroke's own paint alpha in `color.a`, so a fringe vertex carries rgb +
// paint-alpha + coverage as three independent channels (the fragment applies
// perceptualCoverage to coverage only).
// Under a *shader* paint the vertex carries no color at all: `color` is
// (u, v, along, distance), the shape-box uv, the 0…1 fraction along a stroke, and
// the signed distance to the shape's edge in its own units, and `aa.y` is the
// stroke's opacity profile (1 when none), the shader's own alpha standing in for
// the paint alpha. The stride stays 32 either way.
//
// A ribbon run (a stroke drawn under a shader paint or a stroke medium) takes two
// slots per vertex, read by `ollin_ribbon_vertex` as one 64-byte vertex: the first
// slot is the vertex as above (under a medium its `aa.y` is the pen's pace, the
// speed the point was made at over the medium's writing speed, 1 for a point with
// no timing), the second carries the ribbon's own coordinates at the same
// position, `aa` = (arcLength, across) and `color` = (halfWidth, seed, along,
// length): the distance along the path in its own units, the signed place across
// the width as a fraction of the half-width (+-1 at the true edge), the local
// half-width, a per-stroke seed, the 0...1 fraction along, and the path's whole
// length. Every other run keeps one slot, so a plain stroke is unchanged.
// A fill drawn under a fill medium takes two slots the same way (read by
// `ollin_fill_medium_vertex`): the second carries `aa` = (distance, 0), the
// distance to the fill's own edge in canvas points, and `color` = (outward.x,
// outward.y, material.x, material.y), the unit direction out through the nearest
// edge on the canvas and the place in the shape's own coordinates, in canvas points.
typedef struct {
    simd_float2 position;   // sketch-space, points, top-left origin, y-down
    simd_float2 aa;         // fringe pipeline: x = AA coverage toward the nearer edge, y = toward the
                            // opposite edge (a shader paint: opacity; an ink ribbon: pace); ignored elsewhere
    simd_float4 color;      // straight (non-premultiplied) RGBA, 0...1 (fringe: a = paint alpha; shader paint: u, v, along, distance)
} OllinVertex;

// The two ends of a camera's depth buffer. It runs from 1 at the near plane down to
// 0 at the far one, the end where a floating-point number is finest standing where a
// perspective crowds the distance (see `Camera3D.drawnProjection`). A pixel no 3D
// drew to holds OLLIN_DEPTH_FAR. A shadow map is a light's depth, not the camera's,
// and runs the other way: 0 at the light, 1 at the end of its reach.
#define OLLIN_DEPTH_NEAR 1.0f
#define OLLIN_DEPTH_FAR 0.0f

// Per-frame constants, shared by both pipelines.
typedef struct {
    simd_float2 viewport;   // logical canvas size in points (width, height)
    float clipDepth;        // clip-space z (Metal NDC, [0,1]) the 2D vertex shaders
                            // emit, so 2D draws can occlude/be occluded by 3D
                            // geometry in a depth pass (see depth(at:)). 0 in a
                            // 2D-only frame, so those frames are byte-identical.
    float batchTransformed; // 1 while a retained `Batch` replays under a draw-time
                            // CTM: the 2D vertex shaders then left-apply
                            // `batchTransform` to their canvas-space output. 0
                            // everywhere else, so the transform branch is untaken
                            // and the ordinary paths' position math is untouched
                            // (byte-identical, the flag-gate rule).
    simd_float3x3 batchTransform;  // canvas space -> canvas space (the CTM at
                                   // drawBatch time); identity when unused
    simd_float2 pixelScale;  // attachment texels per canvas point (x, y): 1 when the
                             // pass draws at canvas size, above 1 for a supersampled
                             // export or a window larger than the canvas, below 1 for
                             // a fraction-resolution layer. Read only by the particle
                             // paths: the light one sizes a one-pixel point in texels,
                             // and a particle drawn as a point primitive sizes the
                             // point itself, which the GPU takes in texels.
} Uniforms;

// Per-frame constants for the 3D pipelines (an active `Camera3D`). Bound at
// vertex buffer index 2 — distinct from the 2D `Uniforms` at index 1, so a 3D
// batch and the 2D batches around it (HUD/captions) each read their own without
// rebinding. World space is right-handed, y-up; `view` takes a world point into
// camera space (camera down −z) and `projection` into Metal clip space (z ∈ [0,1]).
typedef struct {
    simd_float4x4 view;        // world -> camera space
    simd_float4x4 projection;  // camera -> clip space (Metal z in [0,1])
    simd_float4x4 inverseViewProjection;  // clip -> world; the raymarch pass rebuilds a
                               // world ray from each pixel's NDC through this. The
                               // mesh/point/wireframe pipelines never read it, so it's
                               // free for them (the field is just set each frame).
    simd_float2 viewport;      // drawable size in points (for any screen-space math)
    simd_float2 raymarchSteps; // the RenderQuality raymarch dial, read only by the raymarch
                               // fragment: .x = camera-march step budget, .y = self-shadow
                               // march budget. Default (128, 48) reproduces the pre-dial
                               // constants exactly, so default-quality snapshots are unchanged.
    simd_float2 raymarchScale; // .x = the raymarch pass's internal render scale (1 = full
                               // resolution): the reduced-res pre-pass traces at
                               // `viewport * scale`, and its pixel-cone AA must match the
                               // texel it actually shades, not the full-res pixel (a cone
                               // sized to the full-res pixel under-blurs the low-res image
                               // and the upsample magnifies the aliasing into a staircase).
                               // Always 1 for the full-res inline march (byte-identical:
                               // `viewport.y * 1` is exact). .y = the stipple of a field
                               // drawn in several passes: the pass count times 256 plus
                               // this pass's place among them, or 0 for the single pass
                               // (`ollin_stippled_out`).
} Uniforms3D;

// The hidden layer's peel (the canvas depth of field's second layer): the test a
// fragment passes to join the scene drawn once more behind the first layer. Bound
// at fragment buffer index 10, beside the first layer's resolved depth at fragment
// texture 29, only to the pipelines built with the peel constant set
// (`kOllinPeel` in OllinShaderLib.metal), so every other pipeline is untouched.
typedef struct {
    simd_float4 lens;   // x near, y far, z the focal length in this pass's pixels,
                        // w the relative tolerance: a fragment this close behind
                        // the first layer is the first layer's own surface
    simd_float4 rule;   // x the pixels a fragment's own slope may carry its depth
                        // across before it counts as behind, y 1 when a face turned
                        // away from the eye stays out (a closed shape's inside),
                        // zw unused
} OllinPeel;

// The mover-velocity pass (temporal AA): per-draw constants bound at vertex
// buffer index 3, beside the frame's `Uniforms3D` at 2. `previousViewProjection`
// is last frame's unjittered view·projection (the temporal history's own
// reprojection matrix, so the two never disagree); `previousOfCurrent` takes a
// mover's baked *current* world-space vertex back to where last frame's model
// matrix put it (prevModel · inverse(curModel)), the identity for a mover that
// held still, so a stationary mover writes exactly the camera's own motion.
// A mesh that changes shape (`drawMesh(_:previous:)`) draws through the
// deforming vertex function instead, which ignores `previousOfCurrent` and
// reads each vertex's own previous world position from a float4 buffer bound
// at vertex index 4, one entry per expanded vertex of the range.
typedef struct {
    simd_float4x4 previousViewProjection;
    simd_float4x4 previousOfCurrent;
} OllinVelocityUniforms;

// The velocity texture's "nothing written here" sentinel (its clear color's red
// channel). Real velocities are screen-pixel deltas, orders of magnitude
// smaller; the resolve treats any red above half this as a written texel, so a
// NaN (a degenerate mover transform) also reads as unwritten and falls back.
#define OLLIN_VELOCITY_NONE -16384.0f

// One vertex of a textured quad (the image pipeline). Position is already in
// sketch space (the CTM is applied on the CPU, like OllinVertex), `uv` samples
// the image (0,0 top-left … 1,1 bottom-right), and `tint` multiplies the
// sampled color. Stride 32: float2 @0, float2 @8, float4 @16.
typedef struct {
    simd_float2 position;   // sketch-space, points, top-left origin, y-down
    simd_float2 uv;         // texture coordinates, 0...1
    simd_float4 tint;       // straight RGBA multiplier (white = unchanged)
} OllinImageVertex;

// One analytic shape for the instanced-SDF pipeline, drawn as a single quad
// whose fragment computes fill + stroke + anti-aliasing from a signed-distance
// field (no CPU tessellation). A tagged union: `shape` (see `SDFShape` in
// Drawer.swift) picks the SDF and decides how the generic slots
// (size/param0/param1/extra) are read.
//
// float3x3 is 48 bytes (three 16-byte columns); the rest follows simd alignment.
// The three `param*` slots plus `size`/`extra` give shapes their geometry; a
// shape parameterized by three free points (a general triangle's corners, a
// quadratic Bézier's control points) fills `param0`/`param1`/`param2` — `size`
// is reserved as the covering quad's AABB half-extent and can't double as a
// point. Adding `param2` took the stride to 144 (still 16-aligned); the two
// gradient row fields then filled the 8 bytes of tail padding that left, so the
// stride is still 144 with no spare bytes.
//
// Gradient paints reuse the existing slots rather than widening the struct: when
// a paint-kind field in `shape` (bits 10-12 for fill, 13-15 for stroke; 0 solid,
// 1 linear, 2 radial, 3 along-path, 4 conic, 5 a user shader) is non-zero, the
// matching color slot is reinterpreted as gradient *geometry* relative to
// `center` (linear packs (start.xy, end.xy), radial packs (center.xy, radius,
// unused), conic packs (center.xy, start angle, unused)), and
// `fillGradient`/`strokeGradient` carry the paint's row in the gradient strip
// texture the ramp was baked into (see BakedGradient). A shader slot (kind 5)
// carries nothing: the shader itself is the batch's pipeline, compiled from the
// user's source, and reads the shape's box from `size`. Nothing reads the tag
// above bit 15.
typedef struct {
    simd_float3x3 transform;   // local sketch space -> sketch space (the CTM)
    simd_float2 center;        // shape center, local sketch space
    simd_float2 size;          // generic half-extent (see SDFShape)
    simd_float4 fillColor;     // straight RGBA; alpha 0 means no fill — or fill-gradient geometry
    simd_float4 strokeColor;   // straight RGBA; alpha 0 means no stroke — or stroke-gradient geometry
    simd_float2 param0;        // shape-specific
    simd_float2 param1;        // shape-specific
    simd_float2 param2;        // shape-specific
    float strokeWidth;         // points; 0 means no stroke
    float extra;               // shape-specific scalar
    float bandWidth;           // hollow-band width (points); 0 means solid fill
    unsigned int shape;        // SDFShape.rawValue + alignment/paint-kind bits (32-bit)
    float fillGradient;        // gradient-strip row index for a gradient fill
    float strokeGradient;      // gradient-strip row index for a gradient stroke
} SDFInstance;

// One instruction of the SDF-combinator "VM" (see ShaderCombinator.metal). A
// composed field (the `SDF` value type) flattens to a flat array of these that the
// fragment interprets with two small fixed-depth stacks — a *value* stack of
// (distance, color) for the combine/modify ops and a *point* stack for the
// transform/domain scopes. Unlike `SDFInstance` (one shape per quad), many nodes
// evaluate at the *same* point and combine, which is why they have their own buffer.
//
// `kind` is the instruction class; `sel` its sub-selector; the rest are read per
// kind (most fields unused outside EVAL). Leaves carry NO transform — all
// positioning (the shape's own anchor, the user's .at/.rotated/.scaled, and the
// domain ops) is XFORM nodes, so method-chain order is preserved exactly:
//   kind 0 EVAL   leaf: sel = SDFShape tag; evaluate that region SDF
//                 (ollin_sdf_distance) at the current point, push (distance, color).
//                 geo0 = (size.xy, param0.xy), geo1 = (param1.xy, param2.xy),
//                 extra = shape `extra`, color = the leaf's straight RGBA.
//   kind 1 OP     binary combine, pop 2 / push 1: sel = 0 union, 1 smoothUnion,
//                 2 subtract, 3 smoothSubtract, 4 intersect, 5 smoothIntersect,
//                 6 morph. k = smoothing radius (distance units) / morph amount.
//                 The smooth ops lerp color by the smin blend factor.
//   kind 2 MOD    unary value op, pop 1 / push 1: sel = 0 round, 1 onion. k =
//                 radius / thickness.
//   kind 3 XFORM  push the current point, then transform it for the enclosing scope
//                 (a complete child subtree evaluates to one value-stack entry):
//                 sel = 0 translate (geo0.xy), 1 rotate (geo0.xy = cos, sin),
//                 2 scale (k = factor s, applied as p /= s), 3 mirror (geo0 =
//                 (mirrorX flag, mirrorY flag, offX, offY)), 4 repeat (geo0.xy =
//                 spacing, geo1.xy = per-side limit, extra >= 0.5 = limited else
//                 infinite). Translate/rotate/mirror/repeat are rigid (distance
//                 unchanged); scale multiplies the child distance back at RESTORE_P.
//   kind 4 RESTORE_P  pop the point (leave the scope); k = the distance scale to
//                 multiply the child result by (s for a scale scope, else 1).
// Stride 64 (four 16-byte rows), sized to the EVAL case; other kinds use a subset.
typedef struct {
    unsigned int kind;     // 0 EVAL, 1 OP, 2 MOD, 3 XFORM, 4 RESTORE_P
    unsigned int sel;      // shape tag / op kind / mod kind / xform kind
    float k;               // OP smin k or morph; MOD radius/thickness; XFORM scale s; RESTORE_P distance scale
    float extra;           // EVAL shape `extra`; XFORM repeat limited flag
    simd_float4 color;     // EVAL leaf straight RGBA
    simd_float4 geo0;      // EVAL (size.xy, param0.xy); XFORM params
    simd_float4 geo1;      // EVAL (param1.xy, param2.xy); XFORM params
} SDFNode;

// One composed SDF field for the combinator pipeline, drawn as a single covering
// quad (like `SDFInstance`) whose fragment runs the VM over `nodeCount` `SDFNode`s
// starting at `nodeStart` in the shared node buffer. With a solid `fill` the color
// comes from the nodes (each leaf carries its own, baked from the current `fill` at
// flatten time); with a gradient `fill` the whole merged region is painted by
// `fillGradient*` instead (the leaf colors bypassed, like the 3D field — but in
// field/canvas space here, sampled at the field point, not a screen projection). The
// merged-outline *stroke* takes the same treatment (solid `strokeColor`, or a gradient
// whose geometry reuses the `strokeColor` slot when `strokeGradientKind != 0`, exactly
// as `SDFInstance` reinterprets its color slots). Stride 128 (16-aligned).
typedef struct {
    simd_float3x3 transform; // local sketch space -> sketch space (the CTM)
    simd_float2 center;      // group center, local sketch space
    simd_float2 size;        // conservative covering-quad half-extent (whole-tree AABB)
    simd_float4 strokeColor; // solid stroke straight RGBA (a=0 none) — or, when
                             // strokeGradientKind != 0, the stroke gradient's geometry
                             // (field coords): linear (start.xy, end.xy), radial (center.xy, radius, _)
    float strokeWidth;       // points; 0 means no stroke
    float bandWidth;         // hollow-band width (points); 0 = solid (reserved)
    unsigned int nodeStart;  // first SDFNode for this group (absolute index)
    unsigned int nodeCount;  // number of nodes
    // Gradient paint (linear/radial; along-path has no single path on a merged field). The
    // fill has no solid slot to reuse (its color is the nodes'), so its geometry is explicit;
    // the stroke reuses `strokeColor`. Sampled at the field point from the baked gradient strip.
    simd_float4 fillGradientGeo; // fill gradient geometry (field coords), read when fillGradientKind != 0
    float fillGradientKind;      // 0 solid (the leaves' own colors), 1 linear, 2 radial
    float fillGradientRow;       // gradient-strip row index for the fill ramp (when kind != 0)
    float strokeGradientKind;    // 0 solid, 1 linear, 2 radial
    float strokeGradientRow;     // gradient-strip row index for the stroke ramp (when kind != 0)
} SDFGroupInstance;

// One instruction of the *3D* SDF-combinator VM (see ShaderRaymarch.metal) — the
// raymarched sibling of `SDFNode`. A composed 3D field (the `SDF3D` value type)
// flattens to a flat array of these that the raymarch fragment walks at each march
// step, with a *value* stack of (distance, color) for the combine/modify ops and a
// *point* stack (float3 this time) for the transform scopes. Same instruction
// classes as the 2D `SDFNode`; leaves evaluate 3D distance functions:
//   kind 0 EVAL   leaf: sel = SDF3DShape tag; evaluate that 3D SDF at the current
//                 point, push (distance, color). geo0 packs the shape params — sphere
//                 radius in .x; box half-extents in .xyz; torus (major, tube) in .xy;
//                 capsule (radius, half-height) in .xy — and color is the leaf's RGBA.
//   kind 1 OP     binary combine, pop 2 / push 1: sel = 0 union, 1 smoothUnion, 2
//                 subtract, 3 smoothSubtract, 4 intersect, 5 smoothIntersect, 6 morph
//                 (the 2D ops exactly). k = smoothing radius / morph amount; the
//                 smooth ops lerp color by the smin blend factor.
//   kind 2 MOD    unary value op, pop 1 / push 1: sel = 0 round, 1 onion. k = amount.
//   kind 3 XFORM  push the current point, transform it for the enclosing scope: sel =
//                 0 translate (geo0.xyz), 1 rotate (geo0.xyz = unit axis, geo1.x =
//                 angle), 2 scale (k = factor s, p /= s). Translate/rotate are rigid;
//                 scale multiplies the child distance back at RESTORE_P.
//   kind 4 RESTORE_P  pop the point; k = the distance scale (s for a scale scope, else 1).
//   kind 9 SKIP   ahead of a combine's second operand (or of a run of operands and
//                 their combines): geo0.xyz and geo1.xyz are the center and half extent
//                 of the box that holds what follows, geo0.w the rate its distance is
//                 known to grow at outside that box, k how far the combine reaches, and
//                 extra how many instructions follow. Where the point is far enough
//                 from the box that the combine would hand back its first operand
//                 untouched, the walk steps past all of them; the stack is not read
//                 past its top and is left as it was. Written by the flattener for a
//                 field with many parts (`SDF3D.flatten(skips:)`), and the field's
//                 value is the same with and without it, bit for bit.
// (Kinds 5 and 6 open and close a voxelized scope, 7 is a flat shape's leaf and 8 its
// extrusion; the walk in ShaderRaymarch.metal documents them.)
// Stride 64 (four 16-byte rows), matching `SDFNode`.
typedef struct {
    unsigned int kind;     // 0 EVAL, 1 OP, 2 MOD, 3 XFORM, 4 RESTORE_P, 9 SKIP
    unsigned int sel;      // shape tag / op kind / mod kind / xform kind
    float k;               // OP smin k or morph; MOD radius/thickness; XFORM scale s; RESTORE_P distance scale; SKIP reach
    float extra;           // a spare per-kind scalar (a SKIP's instruction count, a joint's step count)
    simd_float4 color;     // EVAL leaf straight RGBA
    simd_float4 geo0;      // EVAL shape params; XFORM vector param (translate xyz / rotate axis xyz)
    simd_float4 geo1;      // EVAL extra params; XFORM scalar param (rotate angle in .x)
} SDFNode3D;

// One composed 3D SDF field for the raymarch pipeline (see ShaderRaymarch.metal),
// drawn as a fullscreen triangle whose fragment sphere-traces the field's `SDFNode3D`
// program. The march runs in WORLD space, so the surface normal (a 4-tap gradient)
// and the written depth are world-space directly — no normal matrix. Each step maps
// the world sample point into the field's local frame by `inverseModel`, evaluates
// the node VM there, and multiplies the local distance by `modelScale` to get the
// world step. `boundsMin`/`boundsMax` are the field's world-space AABB; a pixel whose
// ray misses that box bails in O(1), so the fullscreen pass is cheap where the field
// isn't. With a solid `fill`, the color comes from the nodes (each leaf carries its own,
// baked at flatten time); with a gradient `fill`, the whole merged surface is painted by
// `fillGradient*` instead, sampled by each hit's projected screen position. Stride 144.
typedef struct {
    simd_float4x4 inverseModel; // world -> field-local space (the inverse 3D model matrix)
    simd_float4 boundsMin;      // field world-space AABB min (xyz; w unused)
    simd_float4 boundsMax;      // field world-space AABB max (xyz; w unused)
    simd_float4 fillGradientGeo;// screen-space gradient geometry in canvas points (read when
                                // fillGradientKind != 0): linear (start.xy, end.xy), radial
                                // (center.xy, radius, _). The gradient paints the whole merged
                                // surface by each hit's projected screen position
    float modelScale;           // uniform scale of the model matrix (local distance -> world distance)
    unsigned int nodeStart;     // first SDFNode3D for this field (absolute index)
    unsigned int nodeCount;     // number of nodes
    float unbounded;            // 1 if the field has no finite AABB (contains a plane): the march
                                // ignores boundsMin/Max and runs to the camera's far plane instead
    float fillGradientKind;     // 0 solid (the leaves' own colors), 1 linear, 2 radial (screen-space)
    float fillGradientRow;      // gradient-strip row index for the ramp (when kind != 0)
    float normalEpsilon;        // world-space step of the 4-tap gradient normal; 0 = the default
                                // (a fractal leaf asks for a wider one, since its estimate
                                // carries detail below the default step and the normal reads noise)
    float _pad1;                // pads the stride to 144 (16-aligned)
} SDF3DGroupInstance;

// One `drawVolume` call, read by the volume composite (ShaderVolume.metal): where
// the grid's box sits and what the medium in it does to light. The grid is a 3D
// texture bound beside this, and each lit light's transmittance through the grid
// (`ollin_volume_light_kernel`) another, so the struct carries no samples.
// Distances along a view ray stay in world units: the march walks the world ray
// and maps each sample into the box, so a scaled box is a longer path through the
// same medium, and `density` is extinction per world unit at a grid value of 1.
#define OLLIN_VOLUME_MAX_LIT 4
// The lattice cells per side of a block in a volume's fine occupancy grid
// (`ollin_volume_occupancy_kernel`); a coarse block is this many fine ones a side.
#define OLLIN_VOLUME_BLOCK 4
typedef struct {
    simd_float4x4 model;          // the unit box [-0.5, 0.5]^3 -> world (the draw's
                                  // transform times its width, height, and depth)
    simd_float4x4 inverseModel;   // world -> the unit box
    simd_float4 grid;             // xyz = samples per axis (as floats); w = the view march's
                                  // step in unit-box lengths (the finest spacing over the
                                  // steps per sample the quality tier asks, two at .detail)
    simd_float4 medium;           // x = density (extinction per world unit at value 1),
                                  // y = anisotropy (Henyey-Greenstein g), z = the march's
                                  // start offset phase (0 except under temporal sampling,
                                  // where each sample shifts it), w = the step budget
    simd_float4 scatter;          // rgb = the linear scattering color (each channel the
                                  // share of the extinguished light scattered back out);
                                  // w = 1 when the lights and ambient are read at all
    simd_float4 glow;             // rgb = the linear glow times its intensity, emitted
                                  // per world unit at a grid value of 1; w = the bounce's
                                  // contribution factor (0.43 times `Medium.bounce`: each
                                  // further scattering octave adds this share of the last,
                                  // with the medium's own shadow thinned by half each
                                  // time; 0 lights every point once)
    simd_float4 litLights;        // the light-list index each light-transmittance texture
                                  // (fragment textures 4 to 7) belongs to, -1 for none;
                                  // a light past these four scatters unshadowed by the grid
} OllinVolumeDraw;

// The light-space matrices for rendering a raymarched 3D field into the directional/spot 2D
// shadow map (`ollin_raymarch_shadow_fragment`): the field is sphere-traced from the light's
// point of view, and the hit's depth is written through `lightViewProjection`, so meshes
// sampling the map receive the field's cast shadow exactly as they do another mesh's.
typedef struct {
    simd_float4x4 lightViewProjection;         // world -> light clip (writes the hit's depth)
    simd_float4x4 inverseLightViewProjection;  // light clip -> world (rebuilds the march ray)
    float raymarchSteps;                       // the field's camera-march budget (the
                                               // RenderQuality dial; default 128 unchanged)
    float stipple;                             // the pass count (16 at most) times 256 plus
                                               // this pass's place, when a heavy field is cast
                                               // in several passes; 0 for the single pass
} OllinRaymarchShadowUniforms;

// One particle for the GPU compute path: a persistent buffer of these is updated
// by a compute kernel each frame (positions never round-trip through the CPU) and
// drawn by the instanced particle render path (`ollin_particle_vertex`). The
// built-in renderer reads `position`/`color`/`size`; `velocity`/`life`/`seedA`/
// `seedB` are free per-particle state a sim kernel uses (velocity for motion, life
// for fade/respawn, the two seeds for per-particle randomness). Stride 48 (three
// 16-byte rows): float2 @0, float2 @8, float4 @16, then four floats @32…44.
typedef struct {
    simd_float2 position;   // sketch-space, points, top-left origin, y-down
    simd_float2 velocity;   // points/sec — sim state; the built-in render ignores it
    simd_float4 color;      // straight (non-premultiplied) RGBA, 0…1
    float size;             // on-screen diameter, points
    float life;             // 0…1 lifetime — sim state; the built-in render ignores it
    float seedA;            // free per-particle scratch (e.g. a respawn seed)
    float seedB;            // free per-particle scratch — pads the stride to 48
} OllinParticle;

// One point of a 3D point cloud, drawn by the instanced point pipeline
// (`ollin_point_vertex`) as a camera-facing disc billboard sized in world units
// (perspective shrinks distant points). Positions are world space (right-handed,
// y-up) and reach the screen through `Camera3D`, not the 2D canvas mapping.
// `position.w` is unused (a float4 keeps the layout unambiguous across CPU/GPU).
// Stride 48 (three 16-byte rows): float4 @0, float4 @16, float @32, then pad.
typedef struct {
    simd_float4 position;   // world-space xyz (w unused)
    simd_float4 color;      // straight (non-premultiplied) RGBA, 0…1
    float size;             // splat diameter in world units
    float _pad0;            // pads the stride to 48 (free for a future normal)
    float _pad1;
    float _pad2;
} OllinPoint;

// One vertex of a line drawn through the 3D camera (`ollin_line_vertex`). The
// line was projected and expanded on the CPU by the same stroke expander every
// 2D stroke goes through, and each vertex keeps the world point of the path
// vertex it was laid out around plus its offset from that point's projection,
// in canvas points. The vertex shader projects the world point through the
// pass's own camera and adds the offset on screen, so the vertex takes that
// point's depth, follows a stereo eye or a jittered projection, and keeps the
// width the expander gave it. Stride 48: float4 @0, float2 @16, two floats @24,
// float4 @32.
typedef struct {
    simd_float4 position;   // world-space xyz of the path vertex; w is 1 on a line's ribbon and
                            // 2 on a brush's stamp, whose whole face takes one depth
    simd_float2 offset;     // canvas points from that vertex's projection (x right, y down)
    float coverage;         // how far inside the line's nearer edge, in fringe widths from half
                            // a fringe outside it: 1 where the core begins, below zero on the rim
    float far;              // the same toward the opposite edge (see OllinVertex)
    simd_float4 color;      // straight sRGB rgb + the paint's own alpha
} OllinLineVertex;

// One vertex of a solid 3D mesh (the triangle-mesh pipeline, `ollin_mesh_vertex`),
// drawn through `Camera3D` with depth testing. A primitive (box/sphere/…) is a unit
// `Mesh` placed by the model matrix; like the point cloud, the model matrix bakes
// into `position` on the CPU and the model's normal matrix into `normal`, so the
// vertex shader only applies the camera (view + projection) — positions and normals
// are already world space (right-handed, y-up). `color` is the surface (diffuse)
// color baked from the current `fill` (rgb) with `color.a` the opacity. With no
// lights set the fragment draws the surface flat in that color (the unlit look);
// with lights it shades `color` per the material model. The spare `w` slots carry
// per-vertex material data for the ray-traced reflection hit shade: `normal.w` is
// the metalness and `position.w` the roughness of a physically-based mesh (a
// wireframe reuses `position.w` for its line width instead); the lit vertex
// shaders read only `position.xyz`/`normal.xyz`, so the slots are inert for the
// primary render.
// `uv` carries texture coordinates (0,0 … 1,1) for the textured-mesh pipeline; the
// solid `ollin_mesh_vertex`/`_fragment` read only position/normal/color, so an
// untextured mesh leaves `uv` zero and is unaffected by it. The *material finish*
// (specular, iridescence, rim, subsurface, …) is not stored in the vertex (it's constant
// across a mesh, so it's bound per batch as an `OllinMaterial` uniform, below); the `w`
// slots exist for the *per-hit* lookups a per-batch uniform can't serve (a reflection
// ray lands on someone else's batch). Triangle indices are expanded into a flat
// list on the CPU (no index buffer), matching the 2D triangle path. Stride 64 (four
// 16-byte rows): float4 @0, float4 @16, float4 @32, float2 @48, half4 @56; the
// tangent lives in what was the tail padding, so the stride is unchanged.
// `tangent` carries the world-space tangent basis for normal mapping as four
// Float16s: xyz = the surface's +u direction (model's linear part baked in,
// normalized), w = the bitangent handedness (±1, glTF's convention:
// bitangent = w · cross(normal, tangent)). Only the normal-mapped textured
// pipeline reads it; every other mesh leaves it zero and is unaffected.
typedef struct {
    simd_float4 position;   // world-space xyz (model matrix baked in); w = wireframe line width (unused when lit)
    simd_float4 normal;     // world-space normal (normal matrix baked in); w unused
    simd_float4 color;      // straight RGBA diffuse; rgb = surface color, a = opacity
    simd_float2 uv;         // texture coordinates, 0…1 (textured-mesh pipeline; 0 when untextured)
    OllinHalf4 tangent;     // packed world tangent xyz + handedness w (normal-mapped pipeline only)
} OllinMeshVertex;

// One instance of an instanced mesh draw (`drawMesh(_:instances:)`): the base
// mesh's local-space vertices go in their own buffer once per call, and each
// instance carries its own local -> world model matrix, applied per vertex on
// the GPU (`ollin_mesh_instanced_vertex`), so a thousand copies cost one
// vertex expansion plus a thousand of these, not a thousand CPU re-bakes.
// `color` multiplies the batch's baked surface color (white = unchanged).
// There is deliberately no normal matrix: the shader derives the normal
// transform from the model's linear part (the adjugate-transpose, exact under
// non-uniform scale), so a compute kernel writing instances fills only these
// two fields. Stride 80 (five 16-byte rows).
typedef struct {
    simd_float4x4 model;   // local -> world (the instance's own placement)
    simd_float4 color;     // straight RGBA multiplier on the surface color
} OllinMeshInstance;

// One feature edge of a mesh drawn under `featureEdges(creaseAngle:)`
// (`ollin_edge_vertex`): its two ends in the mesh's own space and the normals
// of the faces on either side, so the vertex shader places it through each
// copy's matrix (the `OllinMeshInstance` run of the solid draw) and decides
// there whether it shows: a boundary always, a crease unless both of its faces
// turn away on a closed mesh (the mesh's own front hides it then), and an edge
// inside a smooth surface only where it is the silhouette, one face toward the
// eye and one away. The edges of a mesh are found once on the CPU; a copy costs
// the GPU six vertices an edge and the CPU nothing. Stride 64 (four 16-byte
// rows).
typedef struct {
    simd_float4 a;          // xyz: one end, mesh space; w: kind (0 boundary, 1 crease, 2 smooth)
    simd_float4 b;          // xyz: the other end, mesh space; w unused
    simd_float4 normal0;    // the first face's normal, mesh space; w unused
    simd_float4 normal1;    // the second face's normal (a boundary repeats the first); w unused
} OllinMeshEdge;

// The constants of one feature-edge draw: the stroke it takes and how wide.
// Stride 32 (two 16-byte rows).
typedef struct {
    simd_float4 color;      // straight sRGB rgb + the paint's own alpha
    float halfWidth;        // half the stroke weight: canvas points, or world units
    float worldUnits;       // 1 when the weight is in world units (`strokeWeight(_:in: .world)`)
    float closed;           // 1 when the mesh is closed, so a crease that turns away is skipped
    float core;             // 1 for the core pass, whose quad need only cover the solid core
} OllinEdgeStyle;

// One entry of a `MeshField` (one distinct mesh and its run of copies), read by
// the field's GPU cull + encode kernels and by the CPU build. The field's base
// vertices concatenate into one buffer; `vertexStart`/`vertexCount` are this
// entry's run. Its copies are `copyStart ..< copyStart + copyCount` in the
// field's `OllinMeshInstance` buffer, and its visible copies compact into
// `compactOffset ..<` in the compacted-index buffer (capacity = copyCount, so
// entries never collide). `center`/`radius` are the mesh's LOCAL bounding
// sphere; the cull kernel transforms them per copy. Stride 48.
typedef struct {
    simd_float4 center;      // local bounding-sphere center (xyz; w unused)
    unsigned int vertexStart;
    unsigned int vertexCount;
    unsigned int copyStart;
    unsigned int copyCount;
    unsigned int compactOffset;
    float radius;            // local bounding-sphere radius
    float _fe0;              // pads the stride to 48 (16-aligned)
    float _fe1;
} OllinFieldEntry;

// Per-frame parameters for a `MeshField`'s GPU cull + encode kernels: the view
// frustum as six inward-facing planes (Gribb-Hartmann rows of the unjittered
// view-projection, normalized), the field's draw-time model matrix (the 3D CTM
// at drawMeshField, composed onto every copy), and the two dispatch widths.
typedef struct {
    simd_float4 planes[6];     // inward world-space frustum planes (xyz = n, w = d)
    simd_float4x4 fieldModel;  // field local -> world (identity when untransformed)
    unsigned int copyCount;    // total copies (the cull dispatch width)
    unsigned int entryCount;   // entries (the encode dispatch width)
    unsigned int cullEnabled;  // 0 = every copy passes (the A/B and export path)
    unsigned int _fc0;
} OllinFieldCullParams;

// Per-dispatch parameters for `ollin_rt_instance_write`, the kernel that fills the
// traced scene's instance descriptors for an instanced draw whose placements live
// on the GPU. The CPU knows how MANY copies there are, so it reserves their slots
// and their hit records; where each copy sits is known only on the GPU, so the
// kernel reads the placements and writes both. One dispatch per run of copies that
// shares a base mesh (the buffer form has one run; a field has one per entry).
typedef struct {
    simd_float4x4 fieldModel;      // composed onto every placement (identity for the buffer form)
    unsigned int count;            // copies in this run (the dispatch width)
    unsigned int instanceBase;     // first instance slot this run owns
    unsigned int structureIndex;   // the base mesh's own primitive structure
    unsigned int vertexBase;       // first vertex of the base mesh in the mesh buffer
    unsigned int options;          // MTLAccelerationStructureInstanceOptions, opaque
    unsigned int mask;             // instance visibility mask
    unsigned int matIndex;         // the run's material slot (the path-traced export; 0 elsewhere)
    unsigned int _ri1;
} OllinRTInstanceParams;

// Parameters for a `StrandField` (`drawStrands`): a patch of grass-like blades
// generated ENTIRELY on the GPU by a mesh pipeline. No vertex or instance
// buffer exists anywhere: every blade's position, height, lean, sway phase, and
// tint derive from its index through the shader library's hashes, the object
// stage frustum-culls per tile and picks a per-tile segment count by camera
// distance, and the mesh stage emits the ribbons in-draw. One struct feeds the
// object stage, the mesh stage, and the CPU-side tile math.
typedef struct {
    simd_float4 planes[6];     // inward world-space frustum planes (camera)
    simd_float4x4 fieldModel;  // patch local -> world (the draw-time 3D CTM)
    simd_float4 lowColor;      // straight sRGB base color at the blade root
    simd_float4 tipColor;      // straight sRGB color at the tip
    simd_float4 patch;         // x, y = patch half-extents in X/Z; z = tile edge; w unused
    simd_float4 blade;         // x = height, y = height variance 0..1, z = width, w = lean amount
    simd_float4 sway;          // x = sway amplitude, y = frequency, z = the sketch clock, w = seed
    simd_float4 lod;           // x = camera-space near distance (full detail), y = far
                               // (least), z = eye x, w = eye z (the distance read)
    simd_float4 eye;           // xyz = world eye (unused slots reserved); w = lodEnabled
    unsigned int tilesX;       // tiles across the patch
    unsigned int tilesZ;
    unsigned int bladesPerTile;
    unsigned int cullEnabled;  // 0 = every tile passes (the A/B switch)
} OllinStrandParams;

// Blade-bundle sizing shared by the CPU dispatch and the mesh stage: each mesh
// threadgroup emits up to OLLIN_STRAND_BUNDLE blades, one thread per blade, at
// up to OLLIN_STRAND_MAX_SEGMENTS segments each. The metal::mesh capacity is
// sized from these (verts = bundle * (maxSegments + 1) * 2 <= 256, primitives
// = bundle * maxSegments * 2 <= 512), so changing either means re-checking
// both caps.
#define OLLIN_STRAND_BUNDLE 24
#define OLLIN_STRAND_MAX_SEGMENTS 4

// Parameters for one ocean draw (`drawOcean`): a grid with no vertex buffer,
// each corner reading where the wave field has moved it to. The field itself is
// a texture the transform wrote (shift x, height, shift z, foam), so nothing
// here describes a wave; these are only the patch's place in the world and how
// the water looks. The vertex stage reads it at buffer 8 (beside `Uniforms3D` at
// 2) and the fragment at buffer 0.
typedef struct {
    simd_float4x4 model;        // patch local -> world (the draw-time 3D CTM)
    simd_float4 deepColor;      // straight sRGB: the water where it is deep and flat
    simd_float4 shallowColor;   // straight sRGB: the water where a crest stands up
    simd_float4 skyColor;       // straight sRGB: what the surface reflects with no environment set
    simd_float4 foamColor;      // straight sRGB: the white where a crest folds over
    simd_float4 sun;            // xyz = world direction toward the light; w = 1 when one is set
    simd_float4 sunColor;       // rgb straight sRGB; w = how strong its glitter is
    simd_float4 eye;            // xyz = world camera position; w = the patch's extent in world units
    simd_float4 grid;           // x = cells per side, y = field texels per side,
                                // z = foam gain, w = 1 when an environment is bound
    simd_float4 tuning;         // x = reflectance straight down, y = glitter tightness,
                                // z = how many times the field repeats across the patch,
                                // w = the wave height the body color is read against
    simd_float4 environment;    // the scene's own environment, bound as the equirect at
                                // fragment texture 1: x = its rotation in radians,
                                // y = its intensity, z = the level to read it at, w unused
} OllinOceanParams;

// The surface *finish* of a 3D mesh: how it responds to light, separate from the surface
// color (which is the baked vertex color = the current `fill`). A material is constant
// across a mesh, so it's bound per mesh batch as a fragment uniform rather than baked into
// every vertex. It composes a base **shading model** (0 standard Lambert, 1 toon/cel,
// 2 Gooch warm–cool, 3 physically-based metallic-roughness) with layered **finishes**
// evaluated in the shared `meshLitColor` tail — Blinn-Phong specular, a Fresnel **rim**
// glow, fake **subsurface** scattering, and a Fresnel-driven **iridescent** sheen. Each
// finish is inert at its zero value, so the default material (specular 0, specularSharpness 32,
// everything else 0, shading model 0) shades byte-identically to the plain Lambert path.
// Shading model 3 swaps the diffuse+Blinn-Phong term for a Cook-Torrance microfacet BRDF
// driven by `metallic`/`roughness` (the surface color stays the baked vertex color =
// `fill`); the other models ignore those two fields, so they're unchanged.
// The transmission tail (`transmission`/`ior`/`thickness`/`attenuation`) turns a
// physically-based dielectric into glass: the transmitted lobe replaces the diffuse one,
// refracting the environment (or the traced scene under ray-traced reflections). Inert at
// transmission 0 and inactive without an environment, so every existing frame is unchanged.
// Two layered physically-based lobes extend the same model: `clearcoat` adds a thin polished
// lacquer layer (a second specular lobe at its own roughness, the base attenuated by what
// the coat reflects), and `sheenColor` a soft fabric rim (retroreflective fuzz at grazing
// angles, the base scaled down by the sheen's directional albedo). Both inert at zero.
// Colors are linear (sRGB→linear CPU-side).
typedef struct {
    simd_float4 rimColor;         // rgb linear rim color; a = rim strength (0 = no rim)
    simd_float4 subsurfaceColor;  // rgb linear subsurface tint; a = subsurface strength (0 = none)
    simd_float4 goochWarm;        // rgb linear Gooch warm tone (lit side); a unused
    simd_float4 goochCool;        // rgb linear Gooch cool tone (shadow side); a unused
    simd_float4 sparkleColor;     // rgb linear flake tint; a = sparkle strength (0 = none)
    float specular;               // Blinn-Phong specular strength (0 = matte)
    float specularSharpness;      // Blinn-Phong specular exponent (>= 1)
    float iridescence;            // iridescent sheen strength (0 = none)
    float iridescenceScale;       // iridescence band count, head-on -> grazing
    float rimSharpness;           // Fresnel exponent for the rim falloff
    float toonBands;              // number of cel bands (toon shading)
    int   shadingModel;           // 0 standard (Lambert), 1 toon (cel), 2 Gooch (warm-cool), 3 physically-based
    float metallic;               // PBR (shading model 3): 0 dielectric … 1 metal; ignored otherwise
    float roughness;              // PBR (shading model 3): 0 mirror-smooth … 1 fully rough; ignored otherwise
    float sparkleSize;            // flake cell size, relative to the scene framing (1 = fine glitter)
    float sparkleSharpness;       // flake flash exponent (higher = rarer, harder flashes)
    float clearcoat;              // PBR: clear-coat layer intensity (0 = no coat); the coat's own
                                  // specular lobe adds on top and the base dims by what it reflects
    simd_float4 attenuation;      // Beer-Lambert medium: rgb = linear attenuation color (what white
                                  // light becomes after `w` of travel); w = attenuation distance in
                                  // world units (0 = no attenuation). Volumetric only (thickness > 0).
    float transmission;           // PBR: fraction of light transmitted through the surface (0 = opaque)
    float ior;                    // PBR: index of refraction (>= 1; 1.5 = common glass)
    float thickness;              // PBR transmission: 0 = thin-walled; > 0 = solid, world units
    float f0;                     // PBR: normal-incidence Fresnel reflectance, packed CPU-side from
                                  // `ior` (exactly 0.04 at the default 1.5, keeping old frames bit-equal)
    float iridescenceFlow;        // soap-film mode: strength of the drifting film-thickness swirl the
                                  // iridescent sheen reads (0 = the plain view-angle rim sheen)
    float iridescencePhase;       // the film swirl's animation clock, sketch-driven (no hidden time,
                                  // so exports reproduce); only read when iridescenceFlow > 0
    float iridescenceFlowSize;    // the swirl's feature size, relative to the scene framing (the
                                  // sparkle sizing rule): 1 = default, smaller = finer marbling
    float clearcoatRoughness;     // PBR: the coat layer's own perceptual roughness (0 = polished)
    simd_float4 sheenColor;       // PBR sheen: rgb = linear sheen tint premultiplied by strength
                                  // (0,0,0 = no sheen); w = the sheen lobe's perceptual roughness
    simd_float4 scatter;          // real subsurface scattering (the screen-space diffusion blur):
                                  // rgb = per-channel falloff ratios (raw, not linearized; they
                                  // stretch the diffusion profile per channel, red widest for skin);
                                  // w = the scattering radius in world units (0 = off). Read by the
                                  // scatter-mask pass, the CPU kernel build, and the lit fragments'
                                  // transmittance branch (gated on `scatterStrength > 0`, so every
                                  // non-scattering shading path is untouched).
    float scatterStrength;        // 0…1 fraction of the surface's light the blur diffuses, and the
                                  // scale on the transmittance term (0 = both off)
    float normalScale;            // normal-map strength: 0 = no map bound (the gate; every other
                                  // mesh keeps this zero, so unmapped frames are untouched),
                                  // > 0 scales the sampled tangent-space x/y before renormalizing
                                  // (glTF's normalTexture.scale). Set per batch from the mesh's
                                  // `MeshMaterial.normalScale` when its normal map draws, not from
                                  // the drawing-state `material(_:)` finish.
    // The surface-map gates below follow `normalScale`'s pattern: per-mesh state set
    // only when the surface-mapped pipeline draws a mesh whose maps verified, zero on
    // every other batch, doubling as the encode-side and shader-side gates.
    float mrGate;                 // 1 = a metallic-roughness map is bound (glTF packing:
                                  // roughness g, metallic b); the sampled channels multiply
                                  // `metallic`/`roughness` above, which then carry the composed
                                  // factors (drawing-state finish × the mesh material's own)
    float occlusionStrength;      // > 0 = an occlusion map is bound (its r channel); the sample
                                  // dims the *indirect* terms only (ambient/IBL/GI) as
                                  // 1 + strength·(ao − 1), the glTF convention. 0 = no map.
    simd_float4 emissive;         // rgb = linear emissive factor (the surface adds this much
                                  // light of its own; 0,0,0 = none, the gate for the constant
                                  // term); w = 1 when an emissive map is bound (sampled sRGB,
                                  // multiplied by the factor), 0 = factor alone
    float emissiveIntensity;      // > 0 = the surface also adds its own resolved color (the
                                  // fill, the base color, the vertex colors, the texture) times
                                  // this as light, so a vertex-colored mesh glows in each
                                  // vertex's color; 0 = none (the gate, and the default)
    float parallax;               // > 0 = a height map is bound (its r channel, sampled as data):
                                  // the relief depth the fragment's parallax march carves below
                                  // the surface, as a fraction of the uv tile
                                  // (`MeshMaterial.heightScale`). 0 = no map (the gate; every
                                  // other mesh keeps this zero, so unmapped frames are untouched).
    float triplanar;              // > 0 = the base texture (and normal map, if bound) project
                                  // along the three world axes, blended by the surface normal,
                                  // for meshes with no uvs at all. The value is tiles per world
                                  // unit (1 / `MeshMaterial.triplanarScale`). 0 = uv mapping
                                  // (the gate; every other mesh keeps this zero, so uv-mapped
                                  // frames are untouched).
    float detailScale;            // > 0 = detail maps bound (the gate for the pair): the tile
                                  // count of the detail uv relative to the base uv
                                  // (`MeshMaterial.detailScale`); the detail maps repeat that
                                  // many times across one base tile. 0 = no detail (every other
                                  // mesh keeps this zero, so detail-less frames are untouched).
    float detailAmount;         // how strongly the detail pair applies: scales the color map's
                                  // push away from its 128-gray neutral and the detail normal's
                                  // tangent-plane tilt. Packed only while detailScale > 0.
    simd_float4 detailGates;      // x = 1 when a detail color map is bound (texture 22, sampled
                                  // as data: 128-gray neutral, the sample × 2 multiplies the
                                  // base color); y = 1 when a detail normal map is bound
                                  // (texture 23, data; reoriented onto the base normal);
                                  // z, w pad the row.
    simd_float4 anisotropy;       // anisotropic specular (physically-based only): x = strength,
                                  // −1…1 (0 = isotropic, the gate; positive stretches the
                                  // highlight along the surface's u/tangent axis, negative
                                  // across it); y/z = cos/sin of the brushing rotation, packed
                                  // CPU-side so the fragment never evaluates the angle; w pads.
    float thinFilm;               // thin-film interference (physically-based only): how much of
                                  // the specular reflection comes from a transparent film over
                                  // the surface, 0…1. 0 = no film (the gate; every other batch
                                  // keeps this zero, so filmless frames are untouched).
    float thinFilmThickness;      // the film's thickness in nanometers (the wavelength scale is
                                  // why the unit is not world units): what sets which colors
                                  // interfere constructively and which cancel.
    float thinFilmIor;            // the film's index of refraction (1.3 = the common soap or
                                  // oxide film). Only read while thinFilm > 0.
    float uvWrap;                 // what every one of this material's textures does outside the
                                  // 0…1 uv square (`MeshMaterial.wrap`): 0 = clamp to the edge
                                  // pixel, 1 = repeat, 2 = mirrored repeat. 0 on every batch that
                                  // says nothing, and clamp and repeat agree inside the square,
                                  // so a mesh whose uvs stay in range is untouched either way.
                                  // The fragment picks a `constexpr sampler` by this rather than
                                  // the bound one, which is why no batch carries sampler state.
    float dispersion;             // how far the transmitted read splits by wavelength, 0…1
                                  // (`Material.dispersion`): the red and blue channels refract
                                  // at ior * (1 ∓ 0.03 * dispersion) around the green one, the
                                  // caustics pass's own index spread, so a body's fringe and
                                  // its caustic agree. 0 = one read for all three channels
                                  // (the gate; every dispersion-free frame is untouched).
    simd_float4 outline;          // the ink line around the surface (`Material.outlineWidth` /
                                  // `outlineColor`): rgb = the line's linear color, w = its width
                                  // in canvas pixels (0 = no line, the gate; every other batch keeps
                                  // this zero, so unlined frames are untouched). Read only by the
                                  // outline pass, which draws the batch once more as an inverted
                                  // hull: every vertex pushed along its normal by that many pixels
                                  // in screen space and the faces toward the eye culled, so only
                                  // the rim past the silhouette shows. The lit fragments never
                                  // read it.
    simd_float4 grating;          // the hologram finish (physically-based only), a diffraction
                                  // grating in the surface: x = `Material.hologram`, the strength
                                  // 0…1 (0 = no grating, the gate; every other batch keeps this
                                  // zero, so every frame without one is untouched); y = the groove
                                  // spacing in nanometers (`gratingSpacing`, the wavelength scale,
                                  // like the film's thickness); z/w = cos/sin of `gratingRotation`,
                                  // the groove direction in the surface plane, packed CPU-side
                                  // like the anisotropy's so the fragment never evaluates the angle.
                                  // (Both sides round the struct up to its 16-byte alignment, so
                                  // a trailing float would need no hand-written padding either.)
    // Where the frame's places are measured from (`OllinLighting.worldOrigin`), counted
    // for each pattern laid in the world, in doubles on the CPU for each draw
    // (`Drawer.inWorld`). All zero at the world's center and for a finish without one.
    simd_float4 sparkleCells;     // the flakes: xyz = the whole cells, started over every 2^20
                                  // of them; w = the cell's size in world units
    simd_float4 sparklePart;      // xyz = the part of a flake cell
    simd_float4 flowDrift;        // the soap film: xyz = the drift in its own cells, started over
                                  // every 1,280 of them; w = the cell's size in world units
    simd_float4 triplanarPhase;   // xyz = where a projected picture's repeat stands
} OllinMaterial;

// A projected decal (see `Sketch.decal(_:at:...)`): a picture stamped onto whatever
// 3D surfaces sit inside its oriented box, composited over the surface's base color
// before lighting, so the shading treats it as paint on the surface (it takes the
// surface's own finish). The frame's decals share one small uniform (`OllinDecals`,
// fragment buffer 2 on the surface-mapped mesh pipeline) beside a shared
// `texture2d_array` (texture 24), the light-cookie arrangement. The rows carry the
// world→box transform: p = (dot(row0, w1), dot(row1, w1), dot(row2, w1)) with
// w1 = (worldPos, 1) lands inside the box when every |component| <= 0.5; +y in box
// space reads as the image's top (the cookie orientation rule).
typedef struct {
    simd_float4 row0;        // world→decal-box rows (the box's inverse frame over its size)
    simd_float4 row1;
    simd_float4 row2;
    simd_float4 axis;        // xyz = the projection direction (unit, world space), for the
                             // facing fade: surfaces turned past ~edge-on to the projection
                             // fade the decal out instead of smearing it. w unused.
    simd_float4 params;      // x = layer in the decal texture array; w = opacity 0…1;
                             // y, z unused
} OllinDecal;

#define OLLIN_MAX_DECALS 8

// The frame's decal list, packed CPU-side each frame (`Drawer.placedDecals` order,
// which is call order: a later decal composites over an earlier one). `count == 0`
// is the gate: the fragment's decal loop is skipped entirely and the texture slot
// holds a stand-in, so a frame that places no decal renders byte-identically.
typedef struct {
    int count;
    int _decPad0;
    int _decPad1;
    int _decPad2;
    OllinDecal decals[OLLIN_MAX_DECALS];
} OllinDecals;

// Parameters for the live ground-grid overlay (`ollin_grid_fragment`): a shader-drawn
// reference floor at y=0, host chrome shown in the live preview only, never in an
// export. The grid is computed per pixel from the plane's interpolated world XZ via
// screen-space derivatives (an anti-aliased "pristine grid"), so lines hold a constant
// ~`lineWidthPixels` screen width at any distance or grazing angle and blend to a flat
// tone before they would Moiré. The X (z=0) and Z (x=0) world axes take their own
// colors. Everything fades out radially between `fadeStart` and `fadeEnd` (world
// distance from the camera) so the finite plane reads as infinite. Colors are straight
// sRGB (the fragment linearizes them); each color's `a` is its own opacity (the grid
// line's `a` the master grid opacity). Bound once per grid batch as a fragment uniform.
typedef struct {
    simd_float4 cameraPos;   // world-space camera eye (xyz; w unused), for the distance fade
    simd_float4 lineColor;   // minor (fine) grid line color: sRGB rgb + a = opacity
    simd_float4 majorColor;  // major (every 10th) grid line color: sRGB rgb + a = opacity
    simd_float4 xAxisColor;  // X-axis (z=0) line color: sRGB rgb + a = opacity
    simd_float4 zAxisColor;  // Z-axis (x=0) line color: sRGB rgb + a = opacity
    float cellSize;          // the finest division reference (base cell), world units; the shader
                             // picks the on-screen level of detail from this via a smooth log blend
    float lineWidthPixels;   // grid + axis line width, in screen pixels
    float fadeStart;         // world distance from the camera where the fade begins
    float fadeEnd;           // world distance where the grid has fully faded out
    simd_float4 worldOrigin; // xyz = the point the frame's places are measured from, so the
                             // axes stay on the world's own zeros (see `OllinLighting`)
    simd_uint4 originCells;  // that point along x and z in whole base cells below 10^18, in
                             // two digits of 10^9 each: x, y = the lower digit (every level
                             // up to 10^9 cells repeats in it), z, w = the upper one
    simd_float4 originPart;  // x, y = the part of a base cell left over, z, w = how many
                             // 10^18 cells stand above the two digits (`Drawer.gridCells`)
} OllinGridParams;

// Lighting for the 3D mesh model (the Blinn-Phong material on `ollin_mesh_fragment`).
// Per-frame state, like the camera: the sketch sets lights each `draw()` (see
// `Sketch.directionalLight`/`pointLight`/`spotLight`/`ambientLight`), and the renderer
// packs them into one `OllinLighting` bound to the mesh fragment. With `enabled == 0`
// (no lights and no ambient set) the fragment keeps the byte-identical normal-as-color
// path, so a 3D frame that sets no light renders exactly as before.

#define OLLIN_MAX_LIGHTS 8

// The wavelength taps the hologram finish integrates over: the same set the
// spectral effects cook from the tables behind `Spectrum`, carried in the
// lighting uniform so a lit fragment needs no buffer of its own.
#define OLLIN_SPECTRAL_TAPS 15

// One light. `kind`: 0 directional (parallel rays), 1 point (omni from a position),
// 2 spot (point gated by a cone), 3 rect / 4 disk / 5 tube (area lights, shaded with
// Linearly Transformed Cosines through the fitted LUTs at fragment textures 8/9).
// Colors are linear (sRGB→linear on the CPU) and premultiplied by intensity. The
// punctual kinds (0-2) have no distance attenuation; the area kinds fall off
// physically (the shape's solid angle shrinks with distance), with `color` as the
// emitting surface's radiance, so a bigger panel casts more light.
typedef struct {
    simd_float4 color;       // rgb = linear *diffuse* color × intensity; a unused
    simd_float4 position;    // point/spot: world-space position; rect/disk/tube: the shape's center.
                             // w = the light's *reach*: the world-space distance past which it
                             // contributes nothing (`Light.reach`), 0 = unbounded (the shipped
                             // default, byte-identical). Inside it the light is windowed by
                             // `ollin_light_reach`, which is exactly 1 at the source, a quarter
                             // of that halfway out, and exactly 0 at the reach, so a lamp lights
                             // its own neighborhood and no further. That bound is also what the
                             // light grid culls against.
    simd_float4 direction;   // directional: unit direction *to* the light; spot: unit cone axis (light's
                             // travel direction); rect/disk: the panel's unit normal (the way it faces);
                             // tube: unused. w: rect/disk two-sided flag (1 = emits both faces, 0 = front only)
    int   kind;              // 0 directional, 1 point, 2 spot, 3 rect, 4 disk, 5 tube
    float cosInner;          // spot: cosine of the inner half-angle (full brightness within)
    float cosOuter;          // spot: cosine of the outer half-angle (zero beyond); inner→outer is the soft penumbra
    float softness;          // diffuse wrap, 0…1: softens the terminator (0 = hard Lambert, byte-identical to
                             // before). Punctual kinds only; an area kind's softness is its real extent.
    simd_float4 specular;    // rgb = linear *specular* color × intensity (defaults to `color`, so a single-color light is unchanged); a unused
    simd_float4 axisA;       // rect/disk: unit tangent (the width axis), w = half-width (disk: radius);
                             // tube: the unit axis, w = the half-length. Unused for kinds 0-2.
    simd_float4 axisB;       // rect/disk: unit bitangent (the height axis), w = half-height (disk: radius);
                             // tube: xyz unused, w = the tube radius. Unused for kinds 0-2.
    simd_float4 shaping;     // light shaping (point/spot): x = IES profile layer in the array at
                             // fragment texture 10 (-1 = none), y = cookie layer in the array at
                             // fragment texture 11 (-1 = none, spot only), z = roll about the beam
                             // axis in radians (spins profile azimuth + cookie together).
                             // The point kind's fixture axis is stored in `direction` (unused before).
                             // w = 1 when the light declines to throw a shadow
                             // (`Light.castsShadow == false`), 0 when it throws, so a
                             // default light packs byte-identically. The raster resolves
                             // its casters on the CPU (`shadowCasters`), so this lane
                             // exists for the traced export, which has no caster list and
                             // would otherwise throw from every light in the frame.
} OllinLight;

// Shadow mapping (opt-in, `castShadows()`): one light casts. The caster's
// contribution is dimmed where a depth pass from its point of view found an occluder
// nearer than the receiver. `shadowLight` is the index of that light in `lights` (or
// -1 when shadows are off, so the mesh fragment is byte-identical to the unshadowed
// path); `shadowStrength` scales the darkening (1 = full). `shadowKind` selects how
// the caster's depth is stored and sampled: 0 = a single **2D** map (a directional
// light's orthographic box or a spot light's perspective frustum, both via
// `lightViewProjection` into the caster's clip space, sampled with the comparison
// `depth2d`), 1 = an omnidirectional **cube** map (a point light). The cube stores, per
// direction, the nearest occluder's **linear distance to the light** normalized by the
// far plane (not a projected depth), so the receiver simply measures its own distance
// and shadows where it exceeds the sampled one. `shadowTexelWorld` is the world-space
// size of one shadow-map texel (the bias / PCF-spread unit, used by both kinds);
// `shadowDepthA` carries the cube's far plane (to denormalize the sampled distance), with
// the light position from `lights[shadowLight].position`. A ray-tracing device instead
// uses `shadowKind` 2 for a point caster: the renderer traces a visibility ray against a
// per-frame acceleration structure (no cube, no depth compare: exact, no acne/peter-pan),
// and `shadowDepthB` carries the area-light radius that softens it (`shadowTexelWorld`
// reused as the self-hit normal-offset). A rect/disk **area** caster takes the same two
// paths by the panel's real extent: kind 0 renders a spot-style map from the panel's
// center whose PCSS penumbra radius is sized from that extent, and a ray-tracing device
// flips it to kind 2, tracing visibility to the panel's actual surface (`shadowDepthB`
// then carries the softness scale on the extent, not a radius). `shadowDepthB` is 0 /
// unused for the remaining kinds.
// One shadow-casting light in the frame. The frame resolves a small ordered list of
// them (`OllinLighting.shadowCasters`, `shadowCasterCount`), so a key light and a
// spot both throw a shadow. Slot 0 is the *primary* caster: the light the
// single-caster fields on `OllinLighting` mirror, which is what keeps a one-caster
// frame byte-identical. Every dependent system walks the list itself (fog and
// volumetric shafts, contact shadows, subsurface transmittance, the marched-field
// cast, the raymarch carrier, GI), each carrying a `float4` indexed by slot, which
// is why the cap of four is load-bearing beyond the cost. Caustics are the one
// system that still reads the primary alone (a fixed photon budget does not divide).
//
// `lightIndex` is the caster's entry in `lights` (-1 = an unused slot). `kind` matches
// `OllinLighting.shadowKind`: 0 = a layer of the 2D shadow-map array, 1 = a cube of the
// cube-map array, 2 = ray traced. **A 2D caster's map layer is its own slot index**, so
// slot 0 always renders into layer 0 and whatever still reads the primary can name
// layer 0 as a constant. A cube or ray-traced slot leaves its layer cleared (nothing
// occludes), which is what keeps a scene whose primary caster is a point light
// byte-identical. A **point light casts from any slot**: the cubes are an array with a
// cube per point caster (`cubeIndex`, assigned in slot order, so a cube *primary* is
// always cube 0), and a ray-tracing device traces each point caster against the frame's
// one acceleration structure instead.
//
// The remaining fields carry per-caster what the single-caster fields carry for the
// primary: see `OllinLighting.lightViewProjection`, `shadowTexelWorld`, `shadowDepthA`,
// `shadowDepthB`, `shadowSamples`, `shadowStrength`, and `shadowLinearize` for what each
// one means under each kind. Stride 112 (seven 16-byte rows).
#define OLLIN_MAX_SHADOW_CASTERS 4
// The per-face resolution of the omnidirectional (point) shadow cube. Shared because
// the fragment sizes its own bias from it: a cube texel covers 2·d/N world units at
// distance d from the light, so a receiver works out its own texel rather than taking
// one measured somewhere else in the scene.
#define OLLIN_POINT_SHADOW_RESOLUTION 1024
typedef struct {
    simd_float4x4 lightViewProjection;  // world -> this caster's clip space (2D kind)
    simd_float4 linearize;              // the 2D map's depth->world-distance constants
    int   lightIndex;                   // this caster's entry in `lights`, or -1 (unused slot)
    int   kind;                         // 0 = 2D map layer, 1 = cube map, 2 = ray traced
    int   samples;                      // ray traced: rays per pixel; 2D: the PCSS tap budget
    float strength;                     // 0…1 darkening where this caster is occluded
    float texelWorld;                   // world-space size of one texel of this caster's map
    float depthA;                       // cube: the far plane; 2D: the PCSS penumbra in texels
    float depthB;                       // see `OllinLighting.shadowDepthB`, per kind
    int   cubeIndex;                    // cube kind: this caster's cube in the cube-map array
                                        // (slot order, so a cube primary is cube 0); 0 otherwise
} OllinShadowCaster;

// A volume's shadow on the solids around it (`drawVolume` under `castShadows()`),
// read by the lit mesh fragments from a table of these at buffer 11: for each of
// the frame's shadow casters, the light-transmittance grid the volume computed
// toward that caster's light (the grid its own self-shadow reads), held as a
// texture handle the fragment samples where the surface's ray toward the light
// enters the volume's box. That sample is the light left after the whole column
// of medium between the far face and the surface. A caster whose light has no
// grid (past the first four lit lights, or an area kind) reads nothing: its
// `casts` lane is 0 and its handle the never-sampled stand-in. Stride 112.
#define OLLIN_MAX_VOLUME_SHADOWS 4
typedef struct {
    simd_float4x4 inverseModel;   // world -> the volume's unit box [-0.5, 0.5]^3
#ifdef __METAL_VERSION__
    texture3d<float> lit[OLLIN_MAX_SHADOW_CASTERS];   // per caster, the transmittance toward its light
#else
    uint64_t lit[OLLIN_MAX_SHADOW_CASTERS];           // the textures' GPU resource IDs
#endif
    simd_float4 casts;            // per caster: 1 when `lit` holds that caster's grid, else 0
} OllinVolumeShadow;

// One camera-anchored global-illumination probe cascade (the vast-scene ladder;
// the scene-fitted volume is stored in `OllinLighting`'s own gi fields as cascade 0).
// Spacing is isotropic per cascade (each cascade doubles the finer one's), and the
// counts/phase pair carries the infinite-scrolling wrap: a probe at grid coordinate
// g stores into physical tile ((g + phase) mod counts) inside the cascade's own
// 512-probe atlas slot, so a camera move re-labels only the scrolled-in planes.
#define OLLIN_GI_MAX_CAMERA_CASCADES 3
typedef struct {
    simd_float4 originBias;    // xyz = the window's world-space corner (first probe's grid
                               // anchor); w = the cascade's self-shadow bias magnitude
                               // (0.75 · spacing · 0.3, the volume rule at this spacing).
    simd_float4 spacingBase;   // x = the isotropic probe spacing; y = the cascade's first
                               // probe index in the stacked atlases ((c + 1) · 512); z = the
                               // Chebyshev moment cap (1.5 · spacing, the cage rule); w unused.
    simd_float4 countsPhase;   // xyz = probes per axis (2…8, as floats); w = the scroll phase
                               // packed as phase.x + 32·(phase.y + 32·phase.z) (each 0…31).
} OllinGICascade;

// The ceiling on `OllinLighting.rtReflectionBounces`. It bounds the tail walk's loop, so
// the compiler sees a fixed trip count, and it bounds what one reflected pixel can cost:
// each surface past the shipped pair is another closest-hit trace per pixel of the
// reflection layer. Deep chains converge anyway (each surface's Fresnel dims the one
// behind it), so a larger ceiling would buy picture nobody can see.
#define OLLIN_MAX_REFLECTION_BOUNCES 8

// The lens walk's skip table (`sceneThroughGlass()`, a solid body): the scene-behind
// layer's pixels are grouped into blocks of this many a side, and the blocks into
// regions of this many a side, and the table holds the nearest and the farthest view
// depth of each. The walk tests every pixel its ray crosses and uses the table to
// pass over a block or a region whole, where nothing in it can change what a
// pixel-by-pixel walk would decide. The table is one texture: the blocks' rows
// first, the regions' rows under them.
#define OLLIN_SCENE_BLOCK 8
#define OLLIN_SCENE_REGION 64
// The most a lens walk reads along one ray, the table and the pixels together: the
// bound on what one glass pixel can cost. A ray that spends it reads the last pixel
// it stood in front of.
#define OLLIN_SCENE_WALK_READS 192

typedef struct {
    simd_float4 ambient;          // rgb linear ambient (lights every surface flatly); a unused
    simd_float4 cameraPosition;   // world-space eye xyz (for the specular view direction);
                                  // w = a pixel's cone, for the level a traced hit reads its
                                  // maps at: above zero, the angle one pixel subtends, in
                                  // radians (a perspective camera); below zero, minus the
                                  // width of one pixel in world units (an orthographic
                                  // one); zero = not known, and a hit reads full size
    OllinLight lights[OLLIN_MAX_LIGHTS];
    int lightCount;               // number of valid entries in `lights`
    int enabled;                  // 1 = lit shading (any light or ambient set); 0 = normal-as-color (unchanged)
    int shadowLight;              // index of the shadow-casting light in `lights`, or -1 (no shadows)
    float shadowStrength;         // 0…1 darkening applied to the caster where occluded
    simd_float4x4 lightViewProjection;  // world -> shadow-caster clip space (2D kind)
    float shadowTexelWorld;       // world-space size of one shadow-map texel (bias / PCF-spread unit)
    int   shadowKind;             // 0 = 2D map (directional/spot/area), 1 = cube map (point),
                                  // 2 = ray-traced (point or area; the caster entry's kind splits them)
    float shadowDepthA;           // cube kind: the far plane; 2D kind: the PCSS penumbra radius
                                  // in texels (0 = the hard legacy 3x3 path; an area caster sizes
                                  // it from the panel's extent); ray-traced: unused
    float shadowDepthB;           // ray-traced kind: a point caster's area radius (softness) or an
                                  // area caster's softness scale on the sampled panel; 2D kind:
                                  // the perspective projection's [2][2] term to linearize a spot
                                  // or area map's depth for the penumbra ratio (0 = an ortho/
                                  // directional map, the sentinel for plain separation); cube: unused
    int   shadowSamples;          // ray-traced kind: rays per pixel; 2D kind: the PCSS tap budget
                                  // (split blocker search / PCF); cube kind: unused (default 0)
    int   fieldCasterCount;       // number of raymarched SDF fields casting onto meshes under a
                                  // point/ray-traced caster (the lit mesh fragments march them
                                  // toward the light; 0 = none, the byte-identical mesh path). A
                                  // directional/spot caster instead has the field render into the
                                  // 2D map, so this stays 0 for shadowKind 0.
    int   fieldShadowMode;        // how a lit mesh resolves that point/RT field cast: 0 = march the
                                  // field inline per pixel (full-res / export / the byte-identical
                                  // path); 1 = sample the precomputed half-res field-shadow texture
                                  // by screen position (the live preview, the RenderQuality dial).
    float fieldShadowScale;       // the half-res resolution fraction (e.g. 0.5) when fieldShadowMode
                                  // == 1: the fragment's screen uv is (position.xy · scale) / the
                                  // half-res texture size, so it's free of any points-vs-pixels
                                  // (Retina) drawable mismatch (the texture covers the screen).
    int   iblEnabled;             // 1 = an image-based-lighting environment is bound (the
                                  // physically-based ambient samples the irradiance/prefilter/BRDF
                                  // textures); 0 = none, the flat-ambient path, byte-identical.
    float iblIntensity;           // brightness multiplier on the IBL ambient term
    float iblMaxMip;              // top mip index of the prefiltered specular cube (roughness 1)
    float iblRotation;            // environment Y rotation (radians), applied to the sample dirs
    int   rtReflections;          // 1 = trace the actual scene as the physically-based reflection
                                  // (in place of the IBL prefilter sample, falling back to it on a
                                  // miss), on a ray-tracing device with the `rayTracedReflections()`
                                  // opt-in; 0 = the IBL-prefilter reflection only (byte-identical).
    float rtReflectionBias;       // world-space self-hit normal offset for the reflection ray's
                                  // origin (sized from the scene scale in `makeLighting`).
    int   rtReflectionDeferred;   // 1 = the lit fragment reads the pre-traced reflection texture
                                  // (jittered + temporally accumulated live, supersampled on
                                  // export) by screen position instead of tracing inline; 0 =
                                  // the inline single-ray trace (render targets and the
                                  // raymarched fields keep this path).
    float rtReflectionScale;      // that texture's resolution as a fraction of the drawable when
                                  // deferred: the fragment's uv is (position.xy · scale) / the
                                  // texture size (the `fieldShadowScale` rule), so a future
                                  // half-res reflection tier needs no shader change.
    int   rtReflectionBounces;    // how many surfaces one reflected ray may shade along its chain
                                  // (`reflectionBounces`, 2…OLLIN_MAX_REFLECTION_BOUNCES). 2 is the
                                  // shipped pair: the hit, then its own mirror image, which
                                  // terminates at the environment. A higher count walks the tail
                                  // past that pair, so a mirror facing a mirror keeps its tunnel of
                                  // images instead of ending in the environment. The walk past the
                                  // pair is a separate loop, so 2 executes the prior instructions
                                  // and stays byte-identical.
    float rtReflectionGloss;      // `glossyReflections()`: the roughness ceiling under which a
                                  // surface's reflection is traced as a *lobe* (many jittered rays
                                  // spread by the surface's own microfacet distribution, resolved
                                  // by the neighborhood estimator) instead of one mirror ray faded
                                  // into the prefiltered environment. 0 = off, the shipped mirror
                                  // path, byte-identical: the trace stays a single reflect() and
                                  // the lit fragment keeps the 0.12…0.55 fade to the environment.
                                  // Deferred only (the inline path has no resolve beside it).
    float sceneScale;             // the camera's eye-to-target distance (the scene-scale proxy the
                                  // shadow framing and rtReflectionBias also derive from): sizes the
                                  // sparkle finish's flake cells so they read the same at any scene
                                  // scale. 0 when no camera; only the sparkle path reads it.
    int   ltcEnabled;             // 1 = the LTC lookup tables are bound at fragment textures 8/9
                                  // (set by the renderer once the bundled tables load), so the area
                                  // light kinds (3-5) shade; 0 = area kinds contribute nothing (the
                                  // loader logs the failure once). Kinds 0-2 never read it.
    int   iesEnabled;             // 1 = the baked IES profile array is bound at fragment texture 10
                                  // (set by the renderer once a frame light carries a profile), so a
                                  // light with shaping.x >= 0 samples it; 0 = no light has a profile
                                  // and the punctual path is byte-identical.
    int   cookieEnabled;          // 1 = the cookie array is bound at fragment texture 11 (a frame
                                  // spot carries a cookie), so shaping.y >= 0 projects it; 0 = none,
                                  // byte-identical. Both flags follow the `ltcEnabled` discipline:
                                  // default 0, textures always bound (real or stand-in), the branch
                                  // skipped so a featureless frame executes the prior instructions.
    simd_float4 fogColor;         // atmosphere (`fog` / `volumetricLight`): the fog's linear ambient
                                  // in-scatter color; w is the gate AND the model: 0 leaves every
                                  // carrier's fog branch untaken (byte-identical), 1 = classic fog,
                                  // 2 = aerial perspective (the wavelength-split twin; still > 0,
                                  // so every existing fog gate holds and the carriers pick the
                                  // model with one compare against 1.5).
    simd_float4 fogParams;        // x = extinction density at the world's height 0 (inverse world
                                  // units; 0 = no dimming, beams only), y = height falloff (density
                                  // is x·e^(−y·height − fogParams2.w), the height measured from
                                  // `worldOrigin`; 0 = uniform), z = the volumetric in-scatter
                                  // gain (0 = no shaft march), w = the Henyey-Greenstein
                                  // anisotropy g, −1…1 (forward-leaning positive).
    simd_float4 fogParams2;       // x = the shaft march's step budget (a RenderQuality tier the
                                  // renderer resolves; the drawer packs 0), y = how far the air
                                  // backdrop's beams are marched under a camera with no far
                                  // plane (0 = to the far plane), z = 1 while a skybox
                                  // backdrop was drawn (renderer-set; the aerial air veil steps
                                  // aside behind it, beams still add; read only by the air
                                  // fragment), w = the origin's height in the exponent, the
                                  // falloff times `worldOrigin.y` (worked out in doubles; 0 near
                                  // the center), so a high origin never underflows the density.
    simd_float4 worldOrigin;      // xyz = the point the frame's places are measured from
                                  // (`Drawer.worldOrigin`), zero for a scene near the world's
                                  // center. Only what is laid in the world itself reads it: a
                                  // pattern that has to stay where it is when the point moves
                                  // (flakes, film, a projected texture), and the height the
                                  // stand-in fog of a beam is taken at. w unused.
    simd_float4 shadowLinearize;  // a punctual 2D-map caster's depth→world-distance constants,
                                  // read by the scattering transmittance term (the thickness the
                                  // light crossed inside the body): x = the shadow projection's
                                  // [2][2], y = its [3][2], z = 1 for a perspective (spot) map /
                                  // 0 for the orthographic directional box, w unused. All zero
                                  // when there is no punctual 2D caster (x == 0 skips the term).
    simd_float4 giOrigin;         // global illumination (`globalIllumination()`, ray-tracing
                                  // devices): xyz = the world-space corner of the probe volume
                                  // (the grid's first probe); w = 1 while the frame's probe
                                  // atlases are bound at fragment textures 13/14 (the gate:
                                  // 0 leaves every carrier's GI branch untaken, byte-identical).
    simd_float4 giSpacing;        // xyz = the per-axis distance between neighboring probes;
                                  // w = the sketch's GI intensity (a multiplier on the sampled
                                  // bounce light, 1 = physical).
    simd_float4 giCounts;         // xyz = probes per axis (as floats, for grid math); w = the
                                  // self-shadow bias magnitude in world units, precomputed as
                                  // 0.75 · min axial spacing · the tunable 0.3 (the visibility
                                  // query's offset away from the surface).
    OllinGICascade giCascades[OLLIN_GI_MAX_CAMERA_CASCADES];
                                  // the camera-anchored probe cascades (vast scenes only), ordered
                                  // coarsest → finest; the scene-fitted volume stays the three
                                  // fields above (cascade 0). Entry c's probes live at atlas slot
                                  // (c + 1) · 512. Unread while `giCascadeInfo.x` <= 1, so a
                                  // room-scale frame is byte-identical to the pre-cascade path.
    simd_float4 giCascadeInfo;    // x = total cascade count including the scene volume (1 = no
                                  // camera cascades, the shipped single-volume path); y/z/w unused.
    simd_float4 contactShadow;    // contact shadows (`contactShadows()`): x = the screen-space
                                  // ray's length in world units (the gate: 0 leaves every mesh
                                  // carrier's sample branch untaken, byte-identical; the renderer
                                  // zeroes it when the mask pass didn't run); y = the mask
                                  // texture's uv scale (screen position * y / texture size, the
                                  // fieldShadowScale rule; 1 at full resolution); z = the march's
                                  // step budget (a RenderQuality tier the renderer resolves; the
                                  // drawer packs 0); w unused.
    simd_float4 aerialSun;        // aerial perspective (`aerialPerspective()`, fogColor.w = 2):
                                  // xyz = the world-space unit direction toward the sun (explicit,
                                  // or the `.sky` environment's sun through its rotation, or the
                                  // first directional light, or a default elevation); w = the
                                  // aerosol phase's forward anisotropy g. Unread while
                                  // fogColor.w < 2, so classic fog never touches it.
    simd_float4 aerialLight;      // rgb = the sun's in-scatter radiance (linear; carries the
                                  // low-elevation reddening and the overall in-scatter gain);
                                  // w = the aerosol (haze) fraction of the extinction, 0…1
                                  // (0 = pure molecular blue-shift, 1 = gray haze).
    simd_float4 sceneBehind;      // screen-space refraction (`sceneThroughGlass()`, every GPU):
                                  // the frame drawn once more with every transmissive surface
                                  // taken out, bound at fragment texture 27 and read by a
                                  // transmissive physically-based surface along its own refracted
                                  // direction, so what stands behind the glass shows *inside* it.
                                  // x = the gate (1 while the layer is bound; 0 leaves every
                                  // carrier's branch untaken, byte-identical), y = the layer's top
                                  // mip level (the roughness lod ramp, so frosting blurs what
                                  // shows through the way it blurs the environment), z = the
                                  // screen-edge fade width in uv (a lookup that leaves the frame
                                  // dissolves back into the environment instead of smearing the
                                  // border pixel, which is the honest edge of a screen-space
                                  // read), w = 1 to have the lens walk read every pixel on its
                                  // ray without the skip table (a test's switch; 0 always
                                  // otherwise). A solid body (thickness > 0) reads the
                                  // layer's depth too: it refracts out through its far side and
                                  // walks that exiting ray to the scene, so the picture inside it
                                  // is a lens's (inverted past the focus), not a shifted copy.
                                  // The walk's skip table is bound at fragment texture 30.
    simd_float4x4 sceneViewProjection;
                                  // world -> clip of the frame being rendered, carrying the same
                                  // temporal-AA jitter the geometry does, so a refracted exit
                                  // point projects onto the texel the layer actually holds. Read
                                  // only under `sceneBehind.x`.
    simd_float4x4 sceneInverseViewProjection;
                                  // clip -> world of the same frame, the inverse of the matrix
                                  // above: turns a depth the layer holds (its resolved depth,
                                  // bound at fragment texture 28) back into the scene point that
                                  // stands there, which is how a solid body's exiting ray finds
                                  // where it actually meets the scene rather than reading the
                                  // exit point's own pixel. Read only under `sceneBehind.x`.
    int   causticsEnabled;        // 1 = the resolved caustics layer is bound at fragment texture
                                  // 25 (main canvas, `caustics()` on a ray-tracing device) and the
                                  // lit mesh fragments add it by screen position; 0 leaves every
                                  // carrier's caustics branch untaken, byte-identical.
    float causticsScale;          // that layer's resolution as a fraction of the drawable (the
                                  // fieldShadowScale rule: uv = position.xy · scale / texture
                                  // size), so a reduced-res caustics tier needs no shader change.
    float specularFilter;         // geometric specular anti-aliasing (`specularAntialiasing()`):
                                  // the variance of the pixel filter in image space, which scales
                                  // the roughness the lit mesh fragments add for the spread of
                                  // shading normals one pixel covers (0.25 at strength 1, the
                                  // published σ = half a pixel). 0 is the gate: every fragment
                                  // then skips its two normal derivatives and every roughness
                                  // read is byte-identical to the unfiltered path.
    int   shadowCasterCount;      // valid entries in `shadowCasters` (0 = no shadows, and every
                                  // caster branch stays untaken, byte-identical to the unshadowed
                                  // path). Slot 0 is the primary caster the single-caster fields
                                  // above mirror, field for field, so the two say the same thing
                                  // about it. Every dependent system loops to this count, so a
                                  // one-caster frame does exactly the work it always did.
    OllinShadowCaster shadowCasters[OLLIN_MAX_SHADOW_CASTERS];
    // Tiled forward lighting (the "many lights" path). `lights` above holds the
    // frame's first `OLLIN_MAX_LIGHTS`, which is the whole set for almost every
    // frame and the only thing the volumetric, probe, and traced paths read. Past
    // that count the frame's *whole* light set is uploaded to a device buffer
    // (fragment buffer 8) and a compute pass writes, for each screen tile, the
    // indices of the lights whose reach touches that tile (fragment buffer 9), so
    // a lit mesh fragment shades against its own neighborhood's lights instead of
    // every lamp in the room.
    //
    // `sceneLightCount` is the gate: 0 (a frame of eight lights or fewer) leaves
    // every lit fragment looping `lights[0 ... lightCount]` exactly as before, so
    // the shipped path is byte-identical and the two buffers are never read.
    simd_float4 lightTileGrid;    // x, y = tiles across / down the render target;
                                  // z, w = 1 / render width, 1 / render height (a
                                  // fragment finds its tile from `position.xy · zw`,
                                  // which is free of any points-vs-pixels mismatch).
    int   sceneLightCount;        // lights in the device buffer (0 = the inline path)
    int   lightTileStride;        // uints per tile in the list buffer: one count word
                                  // followed by up to `sceneLightCount` indices.
    // A traced shadow spread over an export's temporal-AA passes. The export draws
    // the scene once per jitter offset and averages, so each pass traces its share
    // of one sample set rather than the whole set again: pass `shadowPass` of
    // `shadowPassCount` takes samples p, p + count, p + 2·count, … of a set
    // `samples · count` long (each traced caster's `samples` already divided by
    // the count, rounded up). A count of 0 or 1 is one pass tracing the whole set,
    // which is every frame outside that loop. These fill the tail padding, so the
    // stride is unchanged.
    int   shadowPass;
    int   shadowPassCount;
    int   volumeShadowCount;      // entries in the `OllinVolumeShadow` table at the lit mesh
                                  // fragments' buffer 11: the volumes casting a shadow onto
                                  // this pass's solids (`drawVolume` under `castShadows()`).
                                  // 0 leaves every carrier's read untaken, byte-identical.
    // The wavelength taps the hologram finish (`OllinMaterial.grating`) sums its
    // diffraction orders over: per tap the daylight-weighted observer (xyz, the
    // XYZ one unit of light at that wavelength contributes) with the wavelength in
    // nanometers in w, then the three rows of the taps' own XYZ-to-linear-RGB
    // inverse. Cooked once from the tables behind `Spectrum` (the block the
    // spectral effects read) and written on every frame; read only while a batch's
    // grating strength is above zero, so every other frame is untouched.
    simd_float4 spectralTaps[OLLIN_SPECTRAL_TAPS];
    simd_float4 spectralToRGB[3];
} OllinLighting;

// The per-tile light cull (`ollin_light_cull`). One thread per screen tile: it
// builds the tile's own frustum from the frame's view-projection rows and keeps
// every light whose bounding volume reaches into it. The rows travel rather than
// the matrix because a tile plane is a row combination (the left plane at NDC x0
// is `rowX - x0 · rowW`), so no per-tile matrix multiply is needed.
typedef struct {
    simd_float4 rowX;         // the view-projection's first row  (columns' .x)
    simd_float4 rowY;         // its second row (columns' .y)
    simd_float4 rowZ;         // its third row  (columns' .z)
    simd_float4 rowW;         // its fourth row (columns' .w)
    simd_float2 renderSize;   // the render target in pixels (the tile grid's domain)
    unsigned int tilesX;      // tiles across
    unsigned int tilesY;      // tiles down
    unsigned int tileSize;    // one tile's edge, in pixels
    unsigned int lightCount;  // lights in the light buffer
    unsigned int tileStride;  // uints per tile (1 count word + the index capacity)
    unsigned int culls;       // 1 = cull; 0 = every tile takes every light, which is
                              // the brute-force baseline the cost A/B measures against
                              // and shades identically (the grid only decides *which*
                              // lights a tile lists, never how one shades).
} OllinLightCullParams;

// One tile's edge in pixels. 16 is the usual forward-plus choice: small enough that
// a lamp's screen footprint lands in few tiles, large enough that the list buffer
// stays a megabyte at canvas size. Shared because the fragment derives its tile from
// the same number the cull dispatched with.
#define OLLIN_LIGHT_TILE_SIZE 16

// The ceiling on a frame's light set once it goes tiled. Past it the extra lights
// are dropped with a one-time note, the way the decal cap works: the list buffer is
// tiles x this x 4 bytes, so an unbounded count would be unbounded memory.
#define OLLIN_MAX_SCENE_LIGHTS 256

// One deposited caustic photon (`caustics()`): written by the photon-trace kernel
// when a light path through glass or polished metal lands on a rough opaque surface,
// read by the splat pass that draws it as an anisotropic elliptical footprint. The
// footprint half-axes are the photon differentials at the final hit (the two
// world-space vectors the emission-parameter perturbations grew into through every
// reflect/refract), so a focused path draws small and bright and a spread path
// draws wide and dim with the same total energy. Stride 80 (five 16-byte rows).
typedef struct {
    simd_float4 position;   // world-space hit position; w unused
    simd_float4 power;      // rgb = the photon's flux (linear, light units); w unused
    simd_float4 incident;   // xyz = unit travel direction at arrival; w unused
    simd_float4 dPdu;       // xyz = world-space footprint half-axis (∂p′/∂u · Δu); w unused
    simd_float4 dPdv;       // xyz = the other half-axis (∂p′/∂v · Δv); w unused
} OllinPhoton;

// A small bright source the depth of field draws as a disc of its own
// (`ollin_lens_sprites_*`): one slot per block of the picture, in block order, so
// the additive draw comes out the same from run to run. Stride 48.
typedef struct {
    simd_float4 place;   // xy = the source's center in pixels, z = its blur radius in
                         // pixels, w = its distance along the view axis
    simd_float4 energy;  // what was taken out of the gather's input, summed over the
                         // block's pixels: rgb = the light (linear, premultiplied),
                         // a = the coverage that came with it (zero in an opaque picture)
    simd_float4 edge;    // x = how far that light stands from the center (its radius
                         // of gyration), in pixels; yzw unused
} OllinLensSprite;

// Per-geometry material data for the photon trace: what a photon needs to know at a
// hit that the baked `OllinMeshVertex` w slots (metalness/roughness) don't carry.
// One entry per acceleration-structure geometry, parallel to the base-vertex
// offsets buffer; the accel build breaks its coalesced runs where these fields
// change while caustics are on, so a geometry is material-uniform. Stride 32.
typedef struct {
    simd_float4 refractive;  // x = transmission (0 = opaque), y = ior, z = 1 thin-walled /
                             // 0 solid, w unused
    simd_float4 attenuation; // rgb = Beer-Lambert attenuation color (what white becomes
                             // after w of interior travel); w = attenuation distance
                             // (0 = no attenuation)
} OllinCausticGeo;

// Per-slot material data for the probe trace (`ollin_gi_trace`): what a probe ray needs
// of the surface it lands on past the baked per-vertex albedo, metalness, and roughness.
// The glow it adds as light of its own, and the finish that decides its lobes. One entry
// per material slot (the plain geometries in build order, then one per copy group),
// indexed by the hit record's slot, so a copy resolves the finish of the draw that placed
// it; the accel build breaks its coalesced runs where these fields change while the
// bounce is on, so a geometry is uniform in them. Stride 32.
typedef struct {
    simd_float4 emissive;    // rgb = the linear emissive factor the surface adds as light
                             // of its own; w = `emissiveIntensity`, the surface's own color
                             // added as light (both zero: no glow)
    simd_float4 lobe;        // x = shading model (3 = physically based, the one finish
                             // with a microfacet lobe; the rest bounce as Lambert),
                             // y = f0 (the dielectric reflectance at normal incidence),
                             // z = transmission (a see-through body gives up that share of
                             // its diffuse under an environment), w unused
} OllinGIGeo;

// What a traced hit needs of a surface's *finish*, past the metalness and roughness its
// vertices already carry. A reflection shades the surface it finds, so a surface whose look
// comes from a stylized model (cel bands, a warm-cool tone ramp) or from a light-independent
// layer (the Fresnel rim, the fake subsurface glow) needs that finish carried to the hit, or
// it reads in a mirror as the plain diffuse body underneath it. One entry per
// acceleration-structure geometry, then one per copy group, indexed by the hit record's
// material slot, so a copy resolves the finish of the draw that placed it.
//
// Every field is zero for a standard or physically-based finish with no rim and no
// subsurface, which is what a frame of ordinary materials writes: the whole table is then
// left out (the hit table's header says so with a zero base) and the traced shade is the
// plain physically-based one. A frame that draws a mesh with a picture, with any other
// surface map, or with a glow writes the table too, so each reaches the hit. Stride 208.
typedef struct {
    simd_float4 model;   // x = shading model: 0 standard/physically-based, 1 toon, 2 Gooch
                         // y = cel bands (toon), z = Blinn-Phong specular strength,
                         // w = specularSharpness. The last two are read by the stylized models
                         // only: the standard model's highlight is not traced, the
                         // envelope that keeps every existing reflective frame unmoved.
    simd_float4 warm;    // rgb = Gooch warm tone (lit side); w = the rim's Fresnel exponent
    simd_float4 cool;    // rgb = Gooch cool tone (shadow side); w = the base picture's gate
                         // and wrap: 0 for none, else the material's `uvWrap` plus one
    simd_float4 rim;     // rgb = linear rim color; w = rim strength (0 = no rim)
    simd_float4 sss;     // rgb = fake-subsurface tint; w = its strength (0 = none)
    simd_float4 sheen;   // rgb = linear sheen tint premultiplied by its strength (0,0,0 = none);
                         // w = the sheen lobe's perceptual roughness. Physically-based only,
                         // the gate the primary shade uses.
    simd_float4 coat;    // x = clearcoat intensity (0 = no coat), y = the coat's own perceptual
                         // roughness (both physically-based only); z = the emissive map's
                         // gate and wrap for the probe trace: 0 for none, else the
                         // material's `uvWrap` plus one; w pads the row.
    simd_float4 maps;    // the surface's other maps at a reflected or refracted hit, each
                         // gate zero where the geometry binds none: x = the normal map's
                         // strength (`OllinMaterial.normalScale`), y = 1 when a
                         // metallic-roughness map is bound, z = the occlusion map's
                         // strength; w = the address mode they share (`uvWrap`: 0 clamp,
                         // 1 repeat, 2 mirrored repeat)
    simd_float4 factors; // x, y = the composed metallic and roughness factors a
                         // metallic-roughness map multiplies (read behind `maps.y`; the
                         // vertex slots hold only the drawing-state half); z = how much of
                         // its own color the surface adds as light
                         // (`OllinMaterial.emissiveIntensity`); w pads the row
    simd_float4 glow;    // rgb = the linear emissive factor a hit adds as light of its own
                         // (times the emissive map behind `coat.z`); w pads the row
    // The surface's base-color picture (`Mesh.textured`), which a traced hit multiplies its
    // color by at the hit's uv, so a mirror or a pane shows the picture rather than the
    // plain color under it. Read only behind `cool.w`. The CPU writes the texture's GPU
    // resource ID, and the white stand-in's where a geometry has no picture. Beside it the
    // emissive map (`Mesh.surfaceMapped(emissive:)`), which a hit multiplies the glow's
    // factor by, read only behind `coat.z`, and the normal, metallic-roughness, and
    // occlusion maps behind their gates in `maps`, the white stand-in likewise in each.
#ifdef __METAL_VERSION__
    texture2d<float> base;
    texture2d<float> emissive;
    texture2d<float> normalMap;
    texture2d<float> metallicRoughness;
    texture2d<float> occlusion;
#else
    uint64_t base;
    uint64_t emissive;
    uint64_t normalMap;
    uint64_t metallicRoughness;
    uint64_t occlusion;
#endif
} OllinRTFinish;

// Per-dispatch constants for the offline path-traced export (`--path-traced`): the
// camera frame rays leave through, the sample window this dispatch integrates, and
// the miss/lens model. One struct feeds the trace kernel and the composite fragment.
// The kernel reads the scene through the same accel + flat mesh buffer + per-geometry
// offsets the reflection/GI/caustics traces use, plus a parallel per-geometry
// `OllinMaterial` table (the accel build breaks its coalesced runs where the batch
// finish changes while the export path-traces, so a hit's `geometryId` resolves a
// material-uniform surface).
typedef struct {
    simd_float4x4 inverseViewProjection;  // clip -> world, for camera ray generation
    simd_float4x4 viewProjection;         // world -> clip, for the primary hit's depth write
    simd_float4 cameraPosition;    // xyz = world-space eye; w = the self-hit epsilon in
                                   // world units (sized from the scene scale, the
                                   // rtReflectionBias rule)
    simd_float4 lens;              // x = aperture radius (world units; 0 = pinhole, no
                                   // depth of field), y = focus distance from the eye
                                   // along the view axis (world units), z = blade
                                   // count (under 3 is round), w = 1 for an
                                   // orthographic camera (the opening sits at each
                                   // ray's own foot in the eye's plane)
    simd_float4 miss;              // rgb = linear radiance a bounced ray that leaves the
                                   // scene picks up when no environment is bound (the
                                   // flat ambient, so an ambient-lit scene keeps its
                                   // fill light; with an environment the ray samples it
                                   // instead). A *primary* miss always leaves color and
                                   // coverage at 0: the backdrop behind the composite
                                   // (skybox or clear color) is what shows. w unused.
    simd_uint4 window;             // x = canvas width, y = height, z = the first sample
                                   // index this dispatch integrates, w = samples this
                                   // dispatch adds (the accumulation sums across
                                   // dispatches; the composite divides by the total)
    simd_uint4 counts;             // x = total samples per pixel, y = max path depth,
                                   // z/w = the environment-sampling table grid (width,
                                   // height); z = 0 turns environment sampling off
    simd_float4 cone;              // the texture-LOD ray cone: x = the pixel footprint
                                   // at the eye (world units; the orthographic pixel
                                   // width), y = the spread added per unit of travel
                                   // (the perspective pixel angle). A hit's base-color
                                   // read samples the mip whose texel footprint matches
                                   // x + y * distance. z = the most light that has
                                   // scattered twice or more may add to a sample, in
                                   // units of white (0 = no bound; the statistics
                                   // layer's w then sums what the bound took off each
                                   // pixel's samples). w unused.
    simd_float4 meshLights;        // x = emissive-triangle count (0 = no mesh lights,
                                   // the gate), y = the triangles' total power
                                   // (emissive luminance x area, the area-pdf
                                   // normalizer), z = 1 when any traced geometry
                                   // transmits (gates the transparent shadow walk),
                                   // w = 1 when the render will be denoised, which
                                   // is what tells the kernel to fill the two guide
                                   // layers (they are a one-pixel stand-in otherwise)
    simd_float4 adaptive;          // adaptive sampling: x = the noise a pixel may stop
                                   // at (0 = every pixel traces the full count, and the
                                   // statistics layer is a one-pixel stand-in), y = the
                                   // fewest samples a pixel takes before the first check
                                   // (dispatches from that index on read the open flags),
                                   // z = the luma of the backdrop behind a primary miss
                                   // (the clear color's, linear), w = 1 when the
                                   // environment draws as the backdrop, so a primary
                                   // miss reads the environment's luma along its ray
    simd_uint4 open;               // x = how many pixels this dispatch runs over when it
                                   // runs over the compacted list of open pixels (one
                                   // thread per entry, the entry naming the pixel);
                                   // 0 = the dispatch covers the whole grid, one thread
                                   // per pixel. y = 1 when the frame carries the earlier
                                   // frames' samples (`ollin_pt_reuse`), so every
                                   // pixel's count is kept in the statistics layer and
                                   // the guide layers are filled; z = the frame's offset
                                   // into each pixel's random stream (0 outside reuse),
                                   // so the frames of a sequence trace disjoint sample
                                   // sets; w unused.
    simd_float4 forward;           // xyz = the way the camera looks (unit), which the
                                   // focus is measured along. Not the ray through the
                                   // middle of the frame: a measured lens and an eye of
                                   // a stereo pair look off to one side of it. w unused.
} OllinPathTraceUniforms;

// Per-frame constants for the traced sequence's reuse pass (`--pt-reuse`,
// `ollin_pt_reuse`): this frame's camera and the previous frame's, so a pixel can
// be followed back to where it was, and the tolerances the previous frame's
// surface and light are read against before their samples are carried in.
typedef struct {
    simd_float4x4 inverseViewProjection;   // this frame, clip -> world (the primary
                                           // depth layer's own frame, unjittered)
    simd_float4x4 previousViewProjection;  // the previous frame's world -> clip: the
                                           // camera's own motion, for every pixel no
                                           // mover wrote
    simd_float4 eye;              // xyz = this frame's eye; w = 1 when a mover-velocity
                                  // texture is bound (0 = the camera term stands for
                                  // every pixel)
    simd_float4 forward;          // xyz = this frame's view axis (unit); w = 1 when a
                                  // history is bound (0 = the first frame of a run,
                                  // which only writes the next history)
    simd_float4 previousEye;      // xyz = the previous frame's eye; w unused
    simd_float4 previousForward;  // xyz = the previous frame's view axis; w unused
    simd_float4 params;           // x = the most samples a pixel carries (the history's
                                  // cap, frames x count), y = how many standard errors
                                  // the carried light may sit from the frame's own
                                  // estimate before it is pulled to that distance,
                                  // z = the depth tolerance as a share of the view
                                  // depth (opened by the local change across the
                                  // pixel's neighbors), w = the base facing tolerance
                                  // for the interpolated history, as a distance
                                  // between unit normals (opened by either side's
                                  // sampling error and the local change)
    simd_float4 lens;             // x = aperture radius (world units; 0 = pinhole),
                                  // y = focus distance from the eye along the view
                                  // axis, z = the pixel footprint at the eye (world
                                  // units; the orthographic pixel width), w = the
                                  // pixel angle (the perspective spread per unit of
                                  // travel): together they give each pixel's circle of
                                  // confusion in pixels, the footprint a blurred
                                  // pixel's light arrives from
    simd_uint4 window;            // x = canvas width, y = height, z = 1 for an
                                  // orthographic camera; w unused
} OllinPathTraceReuseUniforms;

// One emissive triangle for the traced export's mesh-light sampling: the CPU lays the
// emissive geometries' triangles out with a running power CDF (power = emissive
// luminance x area, emission two-sided), the kernel binary-searches the CDF to draw
// one, and `tri`/`geo` recover its vertices and its geometry's material. Because a
// triangle's selection probability is proportional to luminance x area and the point
// is uniform within it, the pdf over the light's area at any sampled point is just
// luminance / total power, so a hit on an emissive surface can price the light
// strategy with no per-triangle lookup. Stride 16.
typedef struct {
    float cdf;              // running normalized power CDF (the last entry is 1)
    unsigned int tri;       // the triangle's base vertex index in the flat mesh buffer
    unsigned int geo;       // the geometry (accel `geometryId`) the triangle belongs to
    float pad;
} OllinPTEmissiveTri;

// Per-frame constants for the caustics chain (`caustics()`): the emission frame the
// photons leave the caster light through, the adaptive-feedback constants, and the
// splat pass's screen mapping. One struct feeds the density/quadtree kernels, the
// photon-trace kernel, and the splat vertex/fragment.
typedef struct {
    simd_float4x4 viewProjection;  // world -> clip of the frame being rendered (carries the
                                   // frame's temporal-AA jitter, so splats land exactly on the
                                   // jittered G-buffer)
    simd_float4 emitOrigin;  // xyz = emission origin (directional: the fitted patch corner;
                             // point/spot: the light position); w = the light kind (0/1/2)
    simd_float4 emitRight;   // xyz = the emission frame's unit right axis; w = the patch
                             // extent along it, world units (directional only)
    simd_float4 emitUp;      // xyz = unit up axis; w = the patch extent along it
    simd_float4 emitDir;     // xyz = the photon travel direction (directional) or the cone
                             // axis (point/spot); w = the cone half-angle, radians
    simd_float4 lightColor;  // rgb = linear color × intensity; w = spot cosInner (0 otherwise)
    simd_float4 lightParams; // x = spot cosOuter; y = the self-hit epsilon, world units;
                             // z = max footprint edge, screen px; w = min footprint edge, px
    simd_float4 feedback;    // x = target projected footprint area (px²); y = the variance
                             // gain g; z = the density blend's temporal weight wt; w unused
    simd_float4 params;      // x = intensity; y = dispersion 0…1; z = a point or spot
                             // caster's reach (0 = none); w = the photon energy cull threshold
    simd_uint4  counts;      // x = density-map edge, texels; y = quadtree depth (log2 edge);
                             // z = the frame's ray budget; w = max bounces
    simd_uint4  counts2;     // x = photon capacity; y = the jitter seed (the frame index
                             // live, 0 in an export so every frame traces the same photons);
                             // z = 1 emit uniformly (export / first frame, no feedback);
                             // w = total quadtree nodes
    simd_float4 screen;      // xy = the caustics buffer size, px; zw = 1/size
} OllinCausticsUniforms;

// Per-frame constants auto-injected into every compute dispatch (bound at buffer
// index 10), so a kernel reads `u.time`/`u.dt`/`u.resolution`/… with no plumbing.
// `particleCount` is the dispatch's thread count (set per dispatch). `custom` is a
// 4-float per-dispatch parameter bag the sketch fills (focus, strength, …) so a kernel
// can take a couple of live parameters without declaring its own struct. Stride 48
// (`custom` is float4, 16-aligned at offset 32).
typedef struct {
    simd_float2 resolution;     // canvas size in points
    simd_float2 mouse;          // cursor position in points (top-left origin)
    float time;                 // seconds since the sketch started
    float dt;                   // seconds since the previous frame
    unsigned int frameCount;    // frames drawn so far
    unsigned int particleCount; // this dispatch's thread count
    simd_float4 custom;         // four free per-dispatch floats (see ComputeParams)
} OllinComputeUniforms;

// A `Camera3D`'s two matrices, packed for a compute kernel so it can project world
// points through the sketch's own camera (`ComputeParams.append(camera:aspect:)`
// writes exactly this, and `ollin_project` in the shader library reads it). Stride
// 128: two column-major float4x4, 16-aligned, so a kernel's `constant` struct may
// begin with one and carry its own fields after it.
typedef struct {
    simd_float4x4 view;        // world -> camera space (camera looks down -z)
    simd_float4x4 projection;  // camera -> clip space (Metal z in [0, 1])
} OllinCameraMatrices;

// One line of light in a `LineSpray`: the segment a kernel samples points along,
// with the linear radiance at each end. `start.w` carries 1 / (points on this line
// per pass), so every point deposits its share and a line's light per pass is its
// color whatever its point count; `end.w` carries that count itself, which is
// where a per-line slot past it learns to stop, and `startColor.w` the first of
// the line's points in a pass under length sampling, which is how a point
// learns its place among the line's own. Stride 64 (four float4 rows).
typedef struct {
    simd_float4 start;       // xyz world space; w = 1 / points per pass on this line
    simd_float4 end;         // xyz world space; w = points per pass on this line
    simd_float4 startColor;  // linear radiance at `start`; w = the line's first point in a pass (length sampling)
    simd_float4 endColor;    // linear radiance at `end` (w unused)
} OllinSprayLine;

// One quad in a `LineSpray` scene: a parallelogram spanned by two edges from a
// corner, sampled over its area rather than along a length. `corner.w` carries
// 1 / (points on this quad per pass), so every point deposits its share and a
// quad's light per pass is its color whatever its point count, the same rule the
// lines keep, and `edge1.w` carries the count itself. `edge2.w` is how many
// rows a pass lays the quad's points out in, and `light.w` the first of its
// points in a pass under length sampling. `texture` is the patch of the spray's picture the quad reads, as
// origin xy and size zw in 0...1; a size of zero reads no picture and the light
// stands alone. Stride 80 (five float4 rows), one row wider than the line's.
typedef struct {
    simd_float4 corner;      // xyz world space; w = 1 / points per pass on this quad
    simd_float4 edge1;       // xyz world space, from the corner; w = points per pass on this quad
    simd_float4 edge2;       // xyz world space, from the corner; w = rows its points are laid out in
    simd_float4 light;       // linear radiance over the whole quad; w = the quad's first point in a pass (length sampling)
    simd_float4 texture;     // xy origin, zw size, in 0...1; zw zero reads no picture
} OllinSprayQuad;

// A uniform-grid spatial hash over a toroidal 2-D domain (the GPU neighbor-search
// primitive `SpatialHash` builds and every particle-interaction sim queries).
// Cells tile `worldSize` exactly (`worldSize = float2(gridW, gridH) * cell`), so
// wrapping a position into `[origin, origin + worldSize)` and wrapping a cell index
// modulo `gridW`/`gridH` stay consistent. `cellSize` is the query radius and each
// `cell` side is at least that, so every neighbor within the radius lives in the
// queried cell's toroidal 3×3 block (which needs `gridW`/`gridH` at least 3, which
// `SpatialHash` guarantees). Stride 40: float2 @0, float2 @8, float @16, three
// uints @20…28, float2 @32. (Distinct from `OllinGridParams` above, which is the
// 3D reference-floor uniform.)
typedef struct {
    simd_float2 origin;         // world-space min corner (points, top-left origin)
    simd_float2 worldSize;      // the toroidal domain extent = float2(gridW,gridH)*cell
    float cellSize;             // the neighbor query radius, which no cell side is under
    unsigned int gridW;         // cells across
    unsigned int gridH;         // cells down
    unsigned int numCells;      // gridW * gridH (the cell-count/start/cursor buffer length)
    simd_float2 cell;           // one cell's width and height: worldSize / (gridW, gridH)
} OllinSpatialGrid;

// Per-substep parameters for the particle-fluid step (`ParticleFluid`), packed by
// the CPU each substep and bound at buffer index 11. The fluid runs in canvas
// points and seconds; `stiffness`/`nearStiffness` scale pressures computed from
// densities normalized to the seeded rest lattice, so 1 in density units means
// "packed as seeded". `box` is the wall rectangle the integrate pass clamps to
// (min x, min y, max x, max y). Stride 112 (16-aligned: two float2 rows, three
// float4 rows, then twelve floats).
typedef struct {
    simd_float2 gravity;          // points/s²
    simd_float2 interactionPoint; // pull/push center, canvas points
    simd_float4 box;              // walls: min x, min y, max x, max y (points)
    simd_float4 colorSlow;        // straight sRGB at rest
    simd_float4 colorFast;        // straight sRGB at `speedForFastColor`
    float interactionStrength;    // signed pull(+)/push(−) acceleration; 0 = none
    float interactionRadius;      // interaction falloff radius, points
    float restDensity;            // target density relative to the seeded lattice
    float stiffness;              // pressure constant (≈ speed of sound², pt²/s²)
    float nearStiffness;          // near-pressure constant (always repulsive)
    float viscosity;              // neighborhood velocity-smoothing blend, 0…1
    float dt;                     // substep seconds
    float wallBounce;             // fraction of normal velocity kept on wall hit
    float speedForFastColor;      // speed (pt/s) that reaches `colorFast`
    float predictDt;              // fixed evaluation look-ahead, seconds
    float _sphPad0;
    float _sphPad1;
} OllinSPHParams;

// One soft body: a contiguous run of particles (`start`…`start+count`) that
// shape-matching pulls back toward its rest layout. The CPU seeds `start`/`count`
// once; the per-substep reduce pass writes `center` (current centroid) and
// `rotation` (cos θ, sin θ of the best-fit rest→current rotation), which the
// particle pass reads to build each particle's goal position. Stride 32.
typedef struct {
    simd_float2 center;         // current centroid (written by the reduce pass)
    simd_float2 rotation;       // best-fit rotation as (cos θ, sin θ) (written)
    unsigned int start;         // first particle index (seeded, fixed)
    unsigned int count;         // particles in this body (seeded, fixed)
    simd_float2 _bodyPad;
} OllinSoftBody;

// Per-substep parameters for the soft-body step (`SoftBodies`), packed by the CPU
// and bound at buffer index 11. `stiffness` is the shape-matching pull already
// converted to this substep's alpha (0…1); `collisionRadius` equals the neighbor
// hash's cell size. Stride 64 (16-aligned).
typedef struct {
    simd_float2 gravity;          // points/s²
    simd_float2 interactionPoint; // pull/push center, canvas points
    simd_float4 box;              // walls: min x, min y, max x, max y (points)
    float interactionStrength;    // signed pull(+)/push(−) acceleration; 0 = none
    float interactionRadius;      // interaction falloff radius, points
    float stiffness;              // shape-match alpha for this substep, 0…1
    float collisionRadius;        // cross-body repulsion range, points
    float collisionStrength;      // repulsion acceleration at full overlap, pt/s²
    float dt;                     // substep seconds
    float wallBounce;             // fraction of normal velocity kept on wall hit
    float damping;                // fraction of velocity kept per second, 0…1
} OllinSoftBodyParams;

// Per-frame parameters for the steering step (`Swarm`), packed by the CPU and bound
// at buffer index 11. Every behavior is a weight, so a zero weight is a behavior
// that is off, and the kernel sums the weighted forces before one truncation at
// `maxForce` (the published combination method). Speeds and forces are per second,
// so the sim keeps its pace whatever the frame rate. Stride 96 (8-aligned).
typedef struct {
    simd_float2 target;           // seek/flee/arrive target, canvas points
    float maxSpeed;               // top speed, points/s
    float maxForce;               // strongest steering force, points/s²
    float separation;             // ── behavior weights, 0 = off ──
    float alignment;
    float cohesion;
    float seek;
    float flee;
    float arrive;
    float wander;
    float flow;
    float separationRadius;       // points; ≤ the hash cell (the perception radius)
    float viewCosine;             // cos of half the field of view; -1 sees all round
    float slowingRadius;          // where arrival begins to ramp down, points
    float wanderRadius;           // radius of the projected wander circle, points
    float wanderDistance;         // how far ahead that circle sits, points
    float wanderRate;             // radians of random displacement per second
    float flowScale;              // flow-field frequency, cycles per point
    float flowLookAhead;          // how far ahead the field is sampled, points
    float minSpeed;               // slowest an agent may travel; 0 lets it stop
    float dt;                     // seconds this step covers
    float _swarmPad0;
    float _swarmPad1;
} OllinSwarmParams;

// Per-frame constants bound to a user-supplied shader's fragment (buffer 1). The
// generated wrapper exposes these to the sketch's `shade(uv, info)` as a
// `ShaderInfo` value, so a shader reads `info.time` / `info.resolution` / … with
// no plumbing. Scalars only (no array member), so the Swift side fills it with the
// plain memberwise initializer; the user's free `params` go in a separate `float4`
// buffer (index 0), read through the `param(info, i)` helper the wrapper defines.
// Stride 40.
#define OLLIN_SHADER_PARAM_ROWS 16
#define OLLIN_SHADER_PARAM_COUNT (OLLIN_SHADER_PARAM_ROWS * 4)
typedef struct {
    simd_float2 resolution;     // the layer this shader draws into, in its own texels
    simd_float2 mouse;          // cursor position in points (top-left origin)
    float time;                 // seconds since the sketch started
    float deltaTime;            // seconds since the previous frame
    unsigned int frame;         // frames drawn so far
    unsigned int paramCount;    // number of valid user floats in the params buffer
    simd_float2 pixel;          // one canvas pixel as a share of that layer: a step in
                                // `uv` for a layer's shader (`LayerMeasure.pixel`), and
                                // one over the pass's size in canvas points for a paint
} OllinShaderUniforms;

// A stroke medium (`strokeMedium(_:)`): the settings the medium fragment
// (`ollin_medium_fragment`) shades a ribbon with, bound at fragment buffer 0 for
// each medium run. A medium run's vertices come in pairs (see
// `ollin_ribbon_vertex`): the first is the stroke's ordinary fringe vertex, the
// second carries the ribbon's own coordinates. `kind` is `StrokeMedium.Kind`'s
// raw value. `second.r` below 0 means "no second pigment given" (a deeper shade
// of the stroke's own is used). An ink stroke's ribbon is widened by three
// times `reach` each side (`StrokeMedium.ribbonSpread`) so the feather has room
// past the nib's edge; its fragment takes the nib's own half-width back off and
// reads the pen's pace from the first slot's `aa.y`. Stride 208 (16-aligned).
#define OLLIN_MEDIUM_PALETTE 8
typedef struct {
    unsigned int kind;          // 1 dry, 2 bristles, 3 dry brush, 4 wet, 5 oil, 6 ink
    unsigned int paletteCount;  // dry: colors in `palette` (0 = the stroke's own)
    unsigned int hasGround;     // wet / oil: 1 when the ground texture holds the frame
    float streaks;              // bristles / dry brush / oil: streaks across the width
    float tooth;                // dry: tooth cell in canvas points; dry brush: finest grain
    float softness;             // dry: threshold softness, 0...1
    float roughness;            // dry: edge roughness, a fraction of the half-width
    float amount;               // bristles: second share; dry brush: dryness; wet / oil: drag; ink: thinning with speed
    float reach;                // wet / oil: drag distance in canvas points; ink: the feather at writing speed
    float relief;               // oil: ridge height, 1 the default
    float seed;                 // the medium's own seed
    float pooling;              // ink: how much denser the first and last pen width lie, 0...1
    simd_float2 pixelScale;     // attachment pixels per canvas point (x, y)
    float cap;                  // ink: the nib's end, 0 butt, 1 round, 2 square (the stroke's cap)
    float _mediumPad1;
    simd_float4 second;         // bristles: the second pigment, straight sRGB + alpha
    simd_float4 palette[OLLIN_MEDIUM_PALETTE];  // dry: tooth-cell colors, straight sRGB + alpha
} OllinStrokeMedium;

// A fill medium (`fillMedium(_:)`): the settings the fill medium fragment
// (`ollin_fill_medium_fragment`) shades a fill with, bound at fragment buffer 0
// for each fill medium run. `kind` is `FillMedium.Kind`'s raw value; the lengths
// are in canvas points. `second.r` below 0 means "no second color given" (a shade
// of the fill's own is used). Stride 80 (16-aligned).
typedef struct {
    unsigned int kind;          // 1 impasto, 2 knife, 3 wash, 4 chrome, 5 glass, 6 faceted glass, 7 rock, 8 marble, 9 sand
    unsigned int hasGround;     // 1 when the ground texture holds the frame
    float edge;                 // the width the relief rises over from the edge
    float relief;               // the relief's height, 1 the default
    float swell;                // impasto: low swells; rock: crease depth
    float detail;               // impasto: fine detail; sand: grain sparkle
    float amount;               // the second color's share / the water / the refraction
    float scale;                // the size of the look's features
    float angle;                // the knife's pass, the wash's flow, the marble's veins
    float reach;                // how far the ground is read from (wash drag, chrome reflection)
    float sharpness;            // marble: the veins' exponent
    float seed;                 // the medium's own seed
    simd_float2 pixelScale;     // attachment pixels per canvas point (x, y)
    simd_float2 _fillMediumPad;
    simd_float4 second;         // the second color, straight sRGB + alpha
} OllinFillMedium;

// Per-frame parameters for the strange-attractor step (`AttractorFlow`), packed by
// the CPU and bound at buffer index 11. Every particle follows the same velocity field
// and reads no other particle, so a step is `substeps` fourth-order Runge-Kutta steps
// of size `step`, fixed in the *system's* own time rather than the frame's, because a
// step much larger than the system's scale integrates a different system. The extent
// figures (`seed`, `escapeRadius`, `speedLow`/`speedHigh`) are measured once from a
// short CPU orbit of the same system, so they suit whatever it was tuned to.
// Stride 208 (16-aligned).
typedef struct {
    simd_float4 kA;           // system parameters 0…3
    simd_float4 kB;           // system parameters 4…7 (only Aizawa reaches this far)
    simd_float4 stops[8];     // speed→color ramp, straight RGBA; `stopCount` in use
    simd_float4 seed;         // xyz respawn-box center (world), w its half-extent
    float step;               // one Runge-Kutta step, in the system's own time
    float escapeRadius;       // past this from the seed center a particle is lost
    float speedLow;           // the speed that maps to the ramp's first stop
    float speedHigh;          // the speed that maps to its last
    float size;               // splat diameter, world units
    unsigned int system;      // which system (AttractorSystem.Kind's shader index)
    unsigned int substeps;    // Runge-Kutta steps this frame
    unsigned int stopCount;   // ramp stops in use, 1…8
} OllinAttractorParams;

// Per-frame parameters for the evolving population (`Evolution`), packed by the CPU
// and bound at buffer index 11. Two kernels read this struct: the trial step, which
// flies every individual along its own genome and scores it, and the breeding pass,
// which replaces the population with the children of whoever scored well. The pacing
// figures (`trialDuration`, `thrust`, `maxSpeed`) are derived from the distance a
// trial has to cover rather than named by the sketch, so moving the target re-paces
// the run. Stride 272 (16-aligned).
typedef struct {
    simd_float4 obstacles[8]; // walls, canvas points: xy corner, zw size; `obstacleCount` in use
    simd_float4 stops[4];     // score→color ramp, straight RGBA; `stopCount` in use
    simd_float2 start;        // where every trial begins, canvas points
    simd_float2 target;       // what the population is selected for reaching
    float targetRadius;       // inside this counts as arrived
    float spanToTarget;       // start→target distance: what a score is measured against
    float trialDuration;      // seconds one generation flies for
    float elapsed;            // seconds into the current trial (picks the live gene)
    float thrust;             // what one gene is worth, points/s²
    float maxSpeed;           // top speed an individual may travel, points/s
    float mutationRate;       // chance one gene is nudged when it is copied
    float mutationAmount;     // how far such a nudge may reach (genes live in -1…1)
    float dt;                 // seconds this step covers
    float size;               // dot diameter, points
    unsigned int genes;       // genome length (steering impulses per individual)
    unsigned int tournament;  // rivals each parent is picked as the best of
    unsigned int generation;  // which generation: the breeding pass's random stream
    unsigned int seed;        // the population's own seed, never the sketch's rng
    unsigned int obstacleCount;
    unsigned int stopCount;   // ramp stops in use, 1…4
} OllinEvolutionParams;

// Per-frame parameters for the particle Lenia step (`ParticleLenia`), packed by the
// CPU and bound at buffer index 11. Every particle reads the same numbers: the whole
// model is one energy field E = R - G(U), where U is the sum of a ring-shaped kernel
// over the neighbors, G scores that field, and R pushes anything closer than one unit
// apart. A particle simply walks down the gradient of E at its own position, so there
// is no force law, no velocity, and nothing per-particle to carry.
//
// Lengths are in *paper units*, and `spacing` says how many canvas points one of them
// is worth, so the shape of a configuration is independent of how large it is drawn.
// `wK` is not a free choice: it is the constant that normalizes the kernel over the
// plane, derived on the CPU from `muK`/`sigmaK`, which is what keeps `muG` meaning the
// same thing when the ring moves. Stride 112 (16-aligned).
typedef struct {
    simd_float4 stops[4];     // field→color ramp, straight RGBA; `stopCount` in use
    float muK;                // radius of the kernel's ring of influence, paper units
    float sigmaK;             // how wide that ring is
    float wK;                 // kernel normalization, derived from muK/sigmaK
    float muG;                // the field value growth peaks at (also the color's 1.0)
    float sigmaG;             // how narrow that peak is
    float cRep;               // how hard two particles inside one unit push apart
    float spacing;            // canvas points per paper unit
    float dt;                 // paper time units this step covers
    float size;               // dot diameter, points
    unsigned int stopCount;   // ramp stops in use, 1…4
    float _leniaPad0;
    float _leniaPad1;
} OllinLeniaParams;

// Per-frame parameters for the swarm-chemistry step (`SwarmChemistry`), packed by the
// CPU and bound at buffer index 11. Unlike every other sim here, the numbers that
// decide how a particle moves are *not* in this struct: each particle carries its own
// eight-value recipe in a separate buffer, and this struct only holds what is true of
// the whole world. What is here is the part that makes it evolve rather than merely
// mix: on contact one particle's recipe overwrites the other's, and `competition`
// picks which way it goes.
//
// The kinetic model is discrete-time (its published units are per *step*, not per
// second), so `dt` is in steps and a shared recipe means what it says.
//
// `lengthScale` is what makes that last claim true. The published value ranges were
// chosen for a world whose particles sit about 50 units apart, and the ranges carry
// length: a separation strength is in length²/step². Dropped unconverted into a canvas
// whose particles sit 17 points apart, separation comes out several times too strong
// and the swarm blows apart into an even gas. So recipes are *stored* in the published
// units, and the kernel converts on the way in: lengths and speeds by `lengthScale`,
// separation by its square. Stride 48 (16-aligned).
typedef struct {
    float dt;                  // steps this dispatch covers; 1 is the published step
    float perceptionLimit;     // the largest R a recipe may hold = the hash cell, points
    float contactRadius;       // how close two particles count as colliding, points
    float mutationRate;        // chance a recipe mutates as it is copied
    float mutationAmount;      // how far one mutated value may move, as a fraction of its range
    unsigned int competition;  // SwarmChemistry.Competition.shaderIndex: who transmits
    unsigned int transmits;    // 0 freezes every recipe (a plain heterogeneous swarm)
    unsigned int step;         // which step: the random stream for steering and mutation
    unsigned int seed;         // the sim's own seed, never the sketch's rng
    float size;                // dot diameter, points
    float opacity;             // how much light one particle contributes, 0…1
    float lengthScale;         // this world's mean spacing over the published one's (50)
} OllinSwarmChemistryParams;

// Constants for the final present/tone-map pass (`ollin_present_fragment`). The
// frame renders into a linear `rgba16Float` intermediate; this pass reads it,
// scales by `exposure`, maps high-dynamic-range values into displayable range
// per `toneMapMode`, then dithers + sRGB-encodes to the 8-bit drawable. Not a
// per-shape value — one operation over the whole resolved frame (see
// `Drawer.toneMapMode` / `Sketch.toneMap`).
// The two fields the 8-bit path reads sit first and never move: the shipped
// `ollin_present_fragment` reads only those, so the wide-gamut/HDR fields below
// are appended and its codegen is untouched (see `ollin_present_wide_fragment`,
// the twin that reads them).
typedef struct {
    int   toneMapMode;   // ToneMap.shaderIndex: 0 clamp (SDR), 1 reinhard, 2 aces, 3 neutral
    float exposure;      // linear multiplier applied before the tone-map (1 = none)
    int   outputSpace;   // PresentEncoding: 0 sRGB 8-bit, 1 linear Display P3, 2 PQ Rec. 2020
    float ceiling;       // linear-P3 clamp: 1 = SDR white, higher = the display's headroom
    float referenceNits; // what 1.0 means in cd/m² when PQ-encoding (BT.2408 reference white)
    float peakNits;      // brightest luminance carried, in cd/m² (the mastering peak)
    int   keepsAlpha;    // PresentAlpha: 0 alpha 1 (the window's opaque present); 1 the frame's
                         // own coverage under premultiplied color (a grab of a see-through
                         // canvas); 2 the coverage beside straight color (an export of one)
} OllinPresentUniforms;

// Constants for the *projected* present pass (`ollin_present_projected_fragment`
// and its wide twin): the corner-pin warp that squares a projector's picture up
// with the wall it lands on, and the edge fades that let one machine's picture
// meet another's without a bright bar down the join. Screen only: an export
// re-renders and never carries either (see `Installation.Projection`).
//
// The warp runs *backwards*. The fragment starts from where it is on the output
// and asks which part of the picture belongs there, so what the GPU reads is the
// map from output to picture rather than the one the four corners describe.
typedef struct {
    simd_float3x3 fromOutput;  // output fractions -> shown-part fractions; multiply (x, y, 1), divide by z
    simd_float2 sourceOrigin;  // where the shown part starts on the canvas, 0…1
    simd_float2 sourceSize;    // how much of the canvas it covers, 0…1
    simd_float4 fade;          // how far the fade reaches from the left/right/top/bottom edge, in shown-part fractions
    float curve;               // the shape of the fade: 1 a straight line, 2 the published S
    float gammaExponent;       // the standard curve (2.2) over the projector's own
} OllinProjectionUniforms;

// Lens flare (`Sketch.lensFlare`): the light a bright source leaves on the sensor
// after reflecting off two of the lens's own interfaces instead of passing through
// them. Everything else the renderer draws is the light and the surface; this is the
// camera misbehaving, so it composites in linear light with the rest of the frame,
// before the tone map.
//
// The optics are worked out on the CPU once per lens (`LensFlare.swift`), because
// first-order optics makes every ghost a *linear* map: a point on the entrance pupil
// reaches the sensor at `a·pupil + b·angle`, one scale and one shift. So the fragment
// never traces anything. It runs each ghost's map backwards from the pixel it is
// shading to the pupil point that would have landed there, and asks how much of the
// source's light arriving that way cleared the front opening and the iris.
//
// Three things give a ghost its look, and all three are in this struct. Each color
// channel has its own map, since glass bends each color differently, which puts a
// colored rim on a ghost. The coating is read per pixel at the angle *that* ray met
// each reflecting surface at (a table the ghost pass binds), so the color runs
// across a ghost rather than filling it flat. And the source has a size, so each
// ghost's edge is as soft as that ghost moves when the source does.
//
// The flare works in *y-normalized* frame coordinates: y runs -1…1 over the frame's
// height and x is scaled by the aspect, so a round lens stays round on a wide canvas.
#define OLLIN_MAX_FLARE_LIGHTS 4
#define OLLIN_MAX_FLARE_GHOSTS 24
#define OLLIN_MAX_FLARE_BLADES 16

typedef struct {
    // Per ghost and color channel (indexed ghost * 3 + channel, red first): xy map
    // the pupil point to the sensor, zw to the iris plane.
    //   sensor = x·pupil + y·angle      iris = z·pupil + w·angle
    simd_float4 ghosts[OLLIN_MAX_FLARE_GHOSTS * 3];
    // Per ghost: how steeply a ray meets the two reflecting surfaces. The incidence
    // angle at the outer one is the length of `x·pupil + y·angle`, and at the inner
    // one of `z·pupil + w·angle`.
    simd_float4 incidence[OLLIN_MAX_FLARE_GHOSTS];
    // Per ghost and color channel, indexed like `ghosts`: x = the radius of the
    // source's disc as this ghost spreads it over the front opening (mm), y = the
    // same over the iris plane (mm), z = what keeps the two spreads from both
    // dimming a ghost smaller than the source. w is per ghost and differs by
    // channel slot: red's holds the coating table rows (outer + 256 · inner),
    // green's how far from the axis, on the front opening by the green map, a
    // pixel can sit and still be reached by any channel, and blue's how much
    // room (as a fraction of each opening) separates the rim, where the channels
    // are worked out one by one, from the inside, where they all agree (0 = the
    // channels part too widely for that, so work them all out everywhere).
    simd_float4 spreads[OLLIN_MAX_FLARE_GHOSTS * 3];
    // Per ghost, for one that lands near enough to focus that the source is wider
    // than both openings as the ghost sees them: x = how much the check counts
    // (0 = skip it), y = which opening is the smaller (1 = the front one, 2 = the
    // iris), z = the map that carries the smaller one's middle into the other's
    // plane, w = the smaller one's radius measured there.
    simd_float4 meeting[OLLIN_MAX_FLARE_GHOSTS];
    // The outward normals of the iris's edges, two to a vector, `iris.x` of them.
    simd_float4 blades[OLLIN_MAX_FLARE_BLADES / 2];
    // Per edge, four to a vector: how much further a point is from that edge on
    // the frame than on the sensor. It is 1 for every edge of a plain lens. Behind
    // an anamorphic front group the frame is the sensor stretched sideways by the
    // squeeze, so an edge that faces sideways is that much further away, one that
    // faces up not at all, and the rest between.
    simd_float4 bladeStretch[OLLIN_MAX_FLARE_BLADES / 4];
    // Per light: xy = the angle the light arrives at the front of the lens, in
    // radians; zw = where it sits on the frame, in y-normalized coordinates.
    simd_float4 lights[OLLIN_MAX_FLARE_LIGHTS];
    // Per light: the light's own linear color times the lens's level and the
    // strength dial. A ghost's two reflectances and its spread multiply this.
    // w = which ghosts this light makes that are bright enough to show, a bit
    // per ghost (24 fit a float exactly).
    simd_float4 levels[OLLIN_MAX_FLARE_LIGHTS];
    simd_float4 optics;   // x = entrance pupil radius (mm), y = iris radius (mm),
                          // z = sensor millimeters per y-normalized frame unit,
                          // w = the canvas aspect (width / height)
    simd_float4 iris;     // x = blade count (0 = a round iris), y = how far the star
                          // reaches from its source, in y-normalized frame units
                          // (0 = no star), z = the iris's inner radius (mm): the
                          // distance to a blade's edge, or the radius when round,
                          // w = how many rows the coating table has
    // Per light: the color the star adds where the baked pattern is 1. The pattern
    // itself (the opening's own power spectrum, one texture for the whole frame)
    // is bound by the composite pass. w unused.
    simd_float4 starTints[OLLIN_MAX_FLARE_LIGHTS];
    // Per light: the light's own linear color against the frame's brightest, times
    // the strength dial and nothing else. What the streak, the halo and the dirt
    // are lit by, since none of them passes through the lens's ghost paths. w unused.
    simd_float4 sourceTints[OLLIN_MAX_FLARE_LIGHTS];
    simd_float4 streak;      // x = the streak's level where it crosses its source
                             // (0 = none), y = how far it reaches each way, in
                             // y-normalized frame units, zw = the unit vector it
                             // runs along
    simd_float4 streakTint;  // rgb = the filter glass's color, linear, w = the
                             // streak's half thickness, in y-normalized units
    simd_float4 halo;        // x = the ring's level (0 = none), y = its radius, in
                             // y-normalized units, z = its width, w = how much an
                             // anamorphic front group squeezes the picture
                             // sideways (1 = an ordinary lens)
    simd_float4 dirt;        // x = how many specks there are (0 = a clean lens),
                             // y = what a speck is worth beside its light, z = how
                             // far from the light a speck's glow has halved, in
                             // y-normalized units, w unused
    int lightCount;
    int ghostCount;
} OllinLensFlareUniforms;

// The lens as real rays meet it, for the ghosts that are followed rather than
// worked out to first order (`ollin_flare_trace_vertex`). A grid of rays is laid
// across the front opening and each is carried through the actual spheres along
// one ghost's path, so a ghost comes out bent, stopped by the barrel, and folded
// into caustics the way the glass really does it.
#define OLLIN_MAX_LENS_INTERFACES 32
// The colors a ray can be followed in: seven across the spectrum, and an eighth
// slot for the index the prescription prints.
#define OLLIN_LENS_WAVELENGTH_SLOTS 8

typedef struct {
    // Per interface: x = where its vertex sits along the axis (mm from the front
    // vertex), y = radius (0 = flat), z = the clear opening's radius, w = 1 for
    // the iris.
    simd_float4 surfaces[OLLIN_MAX_LENS_INTERFACES];
    // Per interface: x = the wavelength its coating is cut for (nm), or 0 for a
    // surface that carries none (a cemented junction, the iris). yzw unused.
    simd_float4 coatings[OLLIN_MAX_LENS_INTERFACES];
    // The index after each interface, a row per wavelength slot.
    float index[OLLIN_LENS_WAVELENGTH_SLOTS * OLLIN_MAX_LENS_INTERFACES];
    simd_float4 frame;    // x = sensor millimeters per y-normalized frame unit,
                          // y = the canvas aspect, z = where the sensor sits along
                          // the axis (mm), w = the interface count
} OllinLensTraceUniforms;

// One ghost, in one color, from one light: a grid of rays to follow and draw.
typedef struct {
    simd_float4 grid;     // xy = the middle of the grid on the front vertex plane
                          // (mm), z = its half width, w = rays along a side
    simd_float4 path;     // xy = the light's slope, as the tangent of its angle
                          // each way, z = the inner reflecting interface, w = the
                          // outer one
    // Up to three colors the rays' light is summed over: rgb = what that color
    // adds to the picture (already carrying the light's level), w = its
    // wavelength in nanometers, or 0 for a slot not in use.
    simd_float4 colors[3];
    simd_float4 soft;     // x = how soft the barrel's edge is, as a fraction of a
                          // clear opening, y = how soft the iris's is (mm), z = the
                          // least a bundle of rays can be squeezed to on the
                          // sensor, as an area ratio, w = the wavelength slot the
                          // rays are bent by
    simd_float4 ring;     // x = the edge-ringing scale per millimeter at the iris
                          // and 550 nm (0 = none), y = the area ratio first order
                          // gives, for a ray whose neighbors were lost, zw = the
                          // first-order map to the sensor, for where a lost ray
                          // would have landed
    simd_float4 source;   // x = which light this ghost belongs to, which is the
                          // pixel of the visibility strip that says how much of
                          // that light the camera can see. yzw unused.
} OllinFlareGhostDraw;

#endif /* OLLIN_SHADER_TYPES_H */
