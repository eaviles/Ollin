import Foundation
import Metal
import MetalKit
import MetalPerformanceShaders   // tuned image kernels (Gaussian blur) behind the effect filters
import simd
import CoreGraphics
import os   // OSAllocatedUnfairLock for the off-thread equirect decode handoff
import COllinShaders   // OllinVertex / Uniforms / SDFInstance, shared with the shaders
import CHosekWilkie   // ollin_hosek_rgb_configs, the procedural-sky coefficient cook

/// The Metal back end. Deliberately small: one command queue, an enum-keyed
/// cache of render pipelines (keyed by shader pair × blend mode — solid
/// triangles, SDF quads, image quads, glyph quads), and a reusable vertex buffer.
///
/// You'll be editing this as you add primitives. The shape of the thing:
///
///   1. `Drawer` tessellates every primitive this frame into one flat
///      `[OllinVertex]` array (triangles, in sketch-space points).
///   2. `render(...)` uploads that array into `vertexBuffer`, clears to the
///      background color, and issues a single `drawPrimitives(.triangle)`.
///   3. the shaders map points -> clip space and output the vertex color.
///
/// To add a new primitive you usually only touch `Drawer` (more triangles).
/// You only touch the renderer when you need a *new pipeline* (e.g. instanced or
/// SDF circles, textured quads for images, a new blend mode): add a `Pipeline`
/// case and a branch in `makePipeline(_:)` (in MetalRenderer+Pipelines.swift);
/// don't grow `init`. The renderer spans this file (the state and frame loop)
/// plus its topic extensions (Effects, Targets, Pipelines, IBL).
///
/// Main-actor isolated: it's created and driven from the main thread (the
/// `MTKViewDelegate` draw callback and the headless export path). The only work
/// that intentionally runs off-actor is the GPU completed-handler, which signals
/// `frameBoundary` (a `Sendable` semaphore), drops the frame count that mirrors
/// it, records the GPU time, and touches nothing else.
@MainActor
final class MetalRenderer {

    enum RendererError: Error {
        case commandQueue
        case shaderLibrary
        case shaderFunctions
    }

    /// Identifies a render pipeline so it's built once and cached in
    /// `pipelines`. A pipeline is a *combination* of a shader pair, blend mode,
    /// alpha convention, and (for 3D) a depth-attachment format — captured as a
    /// value here rather than one enum case per combination, so a new capability
    /// adds a factory or a field, not a case. The depth axis is the reason this
    /// is a descriptor struct and not an enum (see CLAUDE.md): a pipeline used in
    /// a depth-tested pass must declare its depth format, so it's part of the key.
    /// The `.normal`, no-depth variants are built up front; other combinations (a
    /// combining blend mode, a depth-tested 3D pass) build lazily on first use.
    struct PipelineKey: Hashable {
        var vertex: String
        var fragment: String
        var blend: BlendMode = .normal
        /// Premultiplied color (the image path) vs straight-alpha (solid/SDF/glyph/points).
        var premultiplied = false
        /// nil for the 2D color-only pass; a depth format when the pass carries a
        /// depth attachment (an active 3D camera). Part of the key because the
        /// descriptor must declare it to be valid in that pass.
        var depthFormat: MTLPixelFormat? = nil
        /// The final tone-map pass is single-sample and targets the display
        /// format, unlike every geometry pipeline; this flag keeps it in the same
        /// cache (so live shader reload rebuilds it too).
        var isPresent = false
        /// The present pass fitted to a wall: the same pass through the twin that
        /// reads the frame back through a corner-pin warp and fades its edges (see
        /// `Installation.Projection`). Only ever set with `isPresent`, and only on
        /// the two paths that present into a drawable, so an export never warps.
        var isProjected = false
        /// The shadow depth pass: single-sample, depth-only (no color attachment, no
        /// fragment). Like `isPresent`, an exception to the geometry-pipeline shape,
        /// kept in the same cache so live shader reload rebuilds it too.
        var isShadow = false
        /// The point (cube) shadow pass writes distance into an `rg32Float` cube with
        /// two passes: 1 = MIN-blend into R (nearest), 2 = MAX-blend into G (farthest),
        /// for mid-point shadow mapping. 0 = not a point-shadow pipeline.
        var pointShadowOp = 0
        /// An effects filter pass: a fullscreen-triangle fragment shader writing the
        /// linear-float intermediate format, single-sample, blending off (replace).
        /// Like `isPresent`, an exception to the geometry-pipeline shape kept in the
        /// same cache so live shader reload rebuilds it too.
        var isEffect = false
        /// The attachment format an effect pass writes. `nil` is the shared linear-float
        /// intermediate every filter uses; a wider one is for a pass whose *intermediate*
        /// magnitudes leave half float's range, which the convolution pyramid's do.
        var effectFormat: MTLPixelFormat? = nil
        /// The color attachment a *geometry* pipeline writes. `nil` is the shared
        /// linear-float intermediate; a layer made with `precision: .float32` sets
        /// its format here so every batch drawn into it builds against it. Left
        /// nil for the canvas and every half-float layer, so those keys (and the
        /// pipelines behind them) are untouched.
        var colorFormat: MTLPixelFormat? = nil
        /// Force `rasterSampleCount = 1` instead of the view's MSAA count. The half-res
        /// raymarch pass (and its upsample composite) run single-sample, since the raymarch's
        /// silhouette AA is analytic, so it needs no MSAA, and the half-res target is a
        /// plain (non-multisampled) sampleable texture.
        var singleSample = false
        /// An image-based-lighting bake pass: a fullscreen-triangle `ollin_ibl_vertex`
        /// fragment rendering into one cube face (or the BRDF LUT), single-sample, replace.
        /// Its color format varies (`rgba16Float` cubes, `rg16Float` LUT), so it's part of
        /// the key. Run once per environment (cached), not per frame.
        var isIBL = false
        var iblColorFormat: MTLPixelFormat = .rgba16Float
        /// The reflection G-buffer pass: two color attachments (world normal, metal/rough)
        /// plus depth, single-sample, blending off: the one MRT pipeline, so it gets its
        /// own descriptor branch in `makePipeline`.
        var isGBuffer = false
        /// How many color attachments a G-buffer pipeline declares: 2 for the
        /// reflection pass, 3 for the caustics pass (which adds the baked albedo).
        var gBufferAttachments = 2
        /// The caustics splat pass: instanced photon-footprint quads additively
        /// blended (one + one) into a single-sample float layer, no depth attachment
        /// (the fragment depth-tests manually against the caustics G-buffer).
        var isCausticSplat = false
        /// The lens flare's followed ghosts: the additive, depthless shape of the
        /// caustics splat, but multisampled. A ghost's mesh folds over itself where
        /// a caustic is, and the fold is a silhouette no soft-edge test reaches.
        var isFlareTrace = false
        /// The lens sprites: the splat's added color, with its alpha blended as a
        /// coverage joined to what the target holds (`a + (1 - a) * source`), so a
        /// disc covers a see-through picture and an opaque one stays at 1.
        var joinsCoverage = false
        /// The subsurface-scatter mask pass: one float attachment written with blending
        /// off (the mask's alpha channel carries a profile index, which alpha blending
        /// would corrupt), single-sample, depth-tested into its own depth.
        var isScatterMask = false
        /// The mover-velocity pass (temporal AA): one `rg16Float` attachment written
        /// with blending off (the fragment's value is a signed pixel delta, not a
        /// color), single-sample, depth-tested + writing into its own depth.
        var isVelocity = false
        /// The velocity pass's occluder phase: the same pass shape drawn depth-only
        /// (nil fragment, color writes masked off), so geometry in front of a mover
        /// keeps it from writing velocity through its occluder.
        var isVelocityOccluder = false
        /// Set (to `.stencil8`) when the pass carries a stencil attachment (clipping is
        /// active on that surface). Part of the key because *every* pipeline drawn into
        /// a stencil-carrying pass must declare the format, clipped or not; a pass with
        /// no stencil leaves it nil so those pipelines stay byte-identical.
        var stencilFormat: MTLPixelFormat? = nil
        /// A clip-write pipeline (the stencil-clipping push/pop): rasterizes into the
        /// stencil only, with the color write mask empty and blending off.
        var isClipWrite = false
        /// A depth-only geometry pipeline (a mesh inside `occluding { }`): the
        /// fragment runs and its depth is tested and written like any mesh's,
        /// with every color channel masked off and blending off.
        var isDepthOnly = false
        /// An effect drawn inside a multisampled geometry pass rather than a pass of
        /// its own (the overlay pass's copy of the finished frame): the view's
        /// sample count, and the pass's depth and stencil formats declared.
        var effectMultisample = false
        /// The hidden layer's variant of a 3D pipeline (the canvas depth of field's
        /// second pass): the same shaders built with the peel constant set, so the
        /// fragment takes the first layer's depth and discards what is not behind
        /// it. Part of the key because it is a different compiled function; every
        /// ordinary pipeline leaves it false.
        var peel = false
        /// A lit pipeline for a pass that traces nothing (no acceleration structure
        /// to trace against): the same fragment built with the traces constant set
        /// to false, so the traced paths, and the software traversal a GPU without
        /// ray-tracing hardware compiles in beside them, are not in it. That
        /// traversal costs a fragment on every pixel whether a ray is traced or not
        /// (a marched field drew in 8.7 ms without it and 170.8 ms with it), so the
        /// pass that cannot trace does not carry it. Part of the key because it is
        /// a different compiled function; set only on the fragments that hold
        /// traced paths (`holdsTracedPaths`), and only on a device that traces.
        var untraced = false
        /// What a run of analytic shapes asks of the shape fragment
        /// (`ShapeNeeds` bits): the fragment is built for exactly these, the
        /// rest of it folded away. Zero is the fragment whole, which every key
        /// but a shape run's carries. Part of the key because each set is a
        /// different compiled function.
        var shapeNeeds: UInt8 = 0
        /// A picture run that writes its depth (a flat one under `depth(at:)`, one
        /// on a surface in a pass that keeps depth): the fragment built to throw
        /// a texel with no coverage away, so a clear part of the picture hides
        /// nothing. Every other picture run throws nothing away, and light with
        /// no coverage adds its light.
        var placesDepth = false
        /// A lit pipeline for a pass that traces its shadows and no reflections
        /// (a structure to cast against, and traced reflections off): the same
        /// fragment built with the reflects constant set to false, so the traced
        /// reflection and refraction paths are not in it. Those paths are most of
        /// what the software traversal costs, asked for or not: a point light's
        /// traced shadow drew in 11.2 ms without them and 153.5 ms with them, the
        /// same picture. Part of the key for the same reason `untraced` is, and
        /// never set together with it.
        var tracesShadowsOnly = false
        /// Whether this key's fragment is one of the lit ones the traced paths
        /// live in (shadow rays, the thickness walk, reflections, refraction),
        /// which are the ones with a variant that traces nothing.
        var holdsTracedPaths: Bool { PipelineKey.tracingFragments.contains(fragment) }
        /// The fragments that name the traces constant (`kOllinTraces`): the four
        /// lit mesh fragments and the marched field's.
        static let tracingFragments: Set<String> = [
            "ollin_mesh_fragment", "ollin_mesh_textured_fragment", "ollin_mesh_nm_fragment",
            "ollin_mesh_maps_fragment", "ollin_raymarch_fragment",
        ]
        /// A mesh pipeline (Metal 3 [[object]]/[[mesh]] stages) when `mesh` is
        /// non-empty: `object` + `mesh` name the two stages, `vertex` is unused
        /// (""), and the factory builds an MTLMeshRenderPipelineDescriptor.
        var object = ""
        var mesh = ""
        /// The object-stage payload length for a mesh pipeline, bytes.
        var payloadLength = 0

        // an IBL bake pass (equirect→cube / irradiance / prefilter / BRDF LUT)
        static func ibl(_ fragment: String, color: MTLPixelFormat = .rgba16Float) -> PipelineKey {
            PipelineKey(vertex: "ollin_ibl_vertex", fragment: fragment,
                        isIBL: true, iblColorFormat: color)
        }
        // the environment skybox backdrop: a fullscreen view-ray cube sample into the
        // geometry pass (the view's MSAA + depth format), drawn with depth disabled.
        static func skybox(depth: MTLPixelFormat? = nil) -> PipelineKey {
            PipelineKey(vertex: "ollin_ibl_skybox_vertex", fragment: "ollin_ibl_skybox_fragment",
                        depthFormat: depth)
        }
        // the air fog backdrop (atmosphere): a fullscreen march of each view ray through
        // the fog + the frame's lights, composited right after the skybox with the same
        // no-depth recipe. Premultiplied source-over: rgb = in-scatter, alpha = 1 −
        // transmittance, so the backdrop shows through by exactly T.
        static func fogAir(depth: MTLPixelFormat? = nil) -> PipelineKey {
            PipelineKey(vertex: "ollin_ibl_skybox_vertex", fragment: "ollin_fog_air_fragment",
                        premultiplied: true, depthFormat: depth)
        }
        // the volume composite (`drawVolume`): a fullscreen triangle, scissored to
        // the box, marching the grid over a pass's resolved color after the pass
        // ends; single-sample, no depth attachment (it reads the resolved depth),
        // premultiplied source-over. `color` names a single-precision layer's
        // format and is nil for the shared linear one.
        static func volume(color: MTLPixelFormat? = nil) -> PipelineKey {
            PipelineKey(vertex: "ollin_volume_vertex", fragment: "ollin_volume_fragment",
                        premultiplied: true, colorFormat: color, singleSample: true)
        }
        // the path-traced export composite: a fullscreen draw of the traced layer into
        // the geometry pass in place of the raster mesh batches, premultiplied by its
        // coverage (silhouette edges blend over the backdrop) and writing the primary
        // depth so the un-traced 3D kinds still occlude correctly.
        static func pathTraceComposite(depth: MTLPixelFormat? = nil) -> PipelineKey {
            PipelineKey(vertex: "ollin_ibl_skybox_vertex", fragment: "ollin_pt_composite_fragment",
                        premultiplied: true, depthFormat: depth)
        }

        // tessellated triangles (rects, lines, polygons, arcs)
        static func solid(_ blend: BlendMode, depth: MTLPixelFormat? = nil) -> PipelineKey {
            PipelineKey(vertex: "ollin_vertex", fragment: "ollin_fragment", blend: blend, depthFormat: depth)
        }
        // Expanded stroke + AA fringe (reuses the triangle vertex buffer; its own
        // vertex shader routes the per-vertex coverage as a separate interpolant the
        // fragment remaps to perceptual alpha, scaled by the paint's own alpha).
        static func fringe(_ blend: BlendMode, depth: MTLPixelFormat? = nil) -> PipelineKey {
            PipelineKey(vertex: "ollin_fringe_vertex", fragment: "ollin_fringe_fragment", blend: blend, depthFormat: depth)
        }
        // instanced SDF quads (circles, ellipses, rects, lines, arcs)
        static func sdf(_ blend: BlendMode, depth: MTLPixelFormat? = nil) -> PipelineKey {
            PipelineKey(vertex: "ollin_sdf_vertex", fragment: "ollin_sdf_fragment", blend: blend, depthFormat: depth)
        }
        // composed SDF fields (combinators): a covering quad whose fragment runs the
        // node-program VM (smooth union/subtract/intersect/morph + domain ops)
        static func sdfGroup(_ blend: BlendMode, depth: MTLPixelFormat? = nil) -> PipelineKey {
            PipelineKey(vertex: "ollin_sdfgroup_vertex", fragment: "ollin_sdfgroup_fragment", blend: blend, depthFormat: depth)
        }
        // raymarched composed 3D SDF field (the SDF3D combinator path): a fullscreen
        // triangle whose fragment sphere-traces the field and writes depth
        static func raymarch(_ blend: BlendMode, depth: MTLPixelFormat? = nil) -> PipelineKey {
            PipelineKey(vertex: "ollin_raymarch_vertex", fragment: "ollin_raymarch_fragment", blend: blend, depthFormat: depth)
        }
        // the same raymarch fragment, but single-sample into a half-resolution color + depth
        // target (the `.performance` tier marches a quarter of the pixels). Always `.normal`
        // straight-alpha over a transparent clear, so the stored color is premultiplied.
        static func raymarchHalfRes(depth: MTLPixelFormat) -> PipelineKey {
            PipelineKey(vertex: "ollin_raymarch_vertex", fragment: "ollin_raymarch_fragment",
                        depthFormat: depth, singleSample: true)
        }
        // The half-res point/RT field-cast shadow pre-pass: re-render the receiver meshes
        // (`ollin_mesh_vertex`) at reduced resolution, outputting only the field-shadow factor;
        // depth-tested + single-sample (its own small target, no MSAA), like the raymarch half-res.
        static func fieldShadowHalfRes(depth: MTLPixelFormat) -> PipelineKey {
            PipelineKey(vertex: "ollin_mesh_vertex", fragment: "ollin_mesh_fieldshadow_fragment",
                        depthFormat: depth, singleSample: true)
        }
        // composite the half-resolution field back at full resolution: a fullscreen tri that
        // upsamples the half-res color (bilinear) + depth (point) and re-emits the depth, so a
        // mesh still z-tests against the field. Premultiplied `.normal` (the half-res color is
        // premultiplied); not single-sample, since it runs in the MSAA main pass and inherits
        // the view sample count (singleSample stays false).
        static func raymarchUpsample(depth: MTLPixelFormat) -> PipelineKey {
            PipelineKey(vertex: "ollin_raymarch_vertex", fragment: "ollin_raymarch_upsample_fragment",
                        premultiplied: true, depthFormat: depth)
        }
        // textured quads (images), a run of them a call; the texture keeps the
        // CGImage's premultiplied alpha. One fragment for each way a run reads
        // its picture: all of it, one part for the call, or a part a quad; and
        // the same three for an enlarged picture whose pixels are read as hard
        // squares, where a held quad's corners say where they stand in its part.
        // `placesDepth` is a run under `depth(at:)`.
        static func image(_ blend: BlendMode, depth: MTLPixelFormat? = nil,
                          hold: ImageHold = .none, squares: Bool = false,
                          placesDepth: Bool = false) -> PipelineKey {
            let functions: (vertex: String, fragment: String)
            switch hold {
            case .none where squares: functions = ("ollin_image_vertex", "ollin_image_squares_fragment")
            case .one where squares: functions = ("ollin_image_cell_vertex", "ollin_image_part_squares_fragment")
            case .each where squares: functions = ("ollin_image_cell_vertex", "ollin_image_parts_squares_fragment")
            case .none: functions = ("ollin_image_vertex", "ollin_image_fragment")
            case .one:  functions = ("ollin_image_vertex", "ollin_image_part_fragment")
            case .each: functions = ("ollin_image_run_vertex", "ollin_image_parts_fragment")
            }
            return PipelineKey(vertex: functions.vertex, fragment: functions.fragment,
                               blend: blend, premultiplied: true, depthFormat: depth,
                               placesDepth: placesDepth)
        }
        // SDF-atlas text quads, straight-alpha coverage
        static func glyphAtlas(_ blend: BlendMode, depth: MTLPixelFormat? = nil) -> PipelineKey {
            PipelineKey(vertex: "ollin_image_vertex", fragment: "ollin_glyph_fragment", blend: blend, depthFormat: depth)
        }
        // instanced GPU-particle discs (compute-resident buffer): the perceptual
        // ink discs, or the radiometric light deposit (`ParticleStyle.light`)
        static func points(_ blend: BlendMode, depth: MTLPixelFormat? = nil, light: Bool = false) -> PipelineKey {
            light
                ? PipelineKey(vertex: "ollin_particle_light_vertex", fragment: "ollin_particle_light_fragment",
                              blend: blend, depthFormat: depth)
                : PipelineKey(vertex: "ollin_particle_vertex", fragment: "ollin_particle_fragment",
                              blend: blend, depthFormat: depth)
        }
        // the same particle deposit drawn as one point primitive a particle
        // (`[[point_size]]`, the fragment reading its offset from the point
        // coordinate): the key for any of the three particle quads, marks,
        // light, or the single-sample splat, with its vertex and fragment
        // swapped for their point twins. Anything else is handed back as it is.
        func particlePoints() -> PipelineKey {
            var key = self
            switch vertex {
            case "ollin_particle_vertex":
                key.vertex = "ollin_particle_point_vertex"
                key.fragment = "ollin_particle_point_fragment"
            case "ollin_particle_light_vertex":
                key.vertex = "ollin_particle_light_point_vertex"
                key.fragment = "ollin_particle_light_point_fragment"
            case "ollin_particle_splat_vertex":
                key.vertex = "ollin_particle_splat_point_vertex"
                key.fragment = "ollin_particle_splat_point_fragment"
            default: break
            }
            return key
        }
        // instanced 3D point-cloud splats (camera-facing discs, depth-tested)
        static func pointCloud(_ blend: BlendMode, depth: MTLPixelFormat? = nil) -> PipelineKey {
            PipelineKey(vertex: "ollin_point_vertex", fragment: "ollin_point_fragment", blend: blend, depthFormat: depth)
        }
        // lines through the 3D camera, expanded on the CPU and projected per vertex;
        // with a depth attachment the fragment writes the line's pulled depth
        static func lines3D(_ blend: BlendMode, depth: MTLPixelFormat? = nil) -> PipelineKey {
            PipelineKey(vertex: "ollin_line_vertex",
                        fragment: depth == nil ? "ollin_line_fragment" : "ollin_line_depth_fragment",
                        blend: blend, depthFormat: depth)
        }
        // a mesh's feature edges, placed per copy and laid out on screen in the
        // vertex shader; with a depth attachment this is the core, which writes
        // the pulled depth, and `meshEdgesFringe` follows it with the soft edge
        static func meshEdges(_ blend: BlendMode, depth: MTLPixelFormat? = nil) -> PipelineKey {
            PipelineKey(vertex: "ollin_edge_vertex",
                        fragment: depth == nil ? "ollin_edge_fragment" : "ollin_edge_core_fragment",
                        blend: blend, depthFormat: depth)
        }
        // the feature edges' fringe: the same key as the core's with the fringe
        // fragment, which tests the pulled depth under a state that writes none
        static func meshEdgesFringe(_ core: PipelineKey) -> PipelineKey {
            var key = core
            key.fragment = "ollin_edge_fringe_fragment"
            return key
        }
        // solid 3D triangle mesh (depth-tested, lit by the material model)
        static func mesh(_ blend: BlendMode, depth: MTLPixelFormat? = nil) -> PipelineKey {
            PipelineKey(vertex: "ollin_mesh_vertex", fragment: "ollin_mesh_fragment", blend: blend, depthFormat: depth)
        }
        // the ink line around a solid/textured mesh (`Material.outlineWidth`): the
        // same vertex run drawn as an inverted hull, unlit, in the line's color
        static func meshOutline(_ blend: BlendMode, depth: MTLPixelFormat? = nil) -> PipelineKey {
            PipelineKey(vertex: "ollin_mesh_outline_vertex", fragment: "ollin_mesh_outline_fragment",
                        blend: blend, depthFormat: depth)
        }
        // instanced 3D triangle mesh: one local-space base mesh + a per-copy
        // placement buffer, placed per vertex on the GPU. Shares the solid lit
        // fragment, so copies shade exactly like solid meshes.
        static func meshInstanced(_ blend: BlendMode, depth: MTLPixelFormat? = nil) -> PipelineKey {
            PipelineKey(vertex: "ollin_mesh_instanced_vertex", fragment: "ollin_mesh_fragment",
                        blend: blend, depthFormat: depth)
        }
        // MeshField: many distinct meshes + copies drawn by GPU-written indirect
        // draws (one per entry). The vertex adds the compacted-copy indirection
        // over the instanced path and the copies shade through the same solid
        // lit fragment, so the pipeline is an ordinary lit mesh pipeline. (Not
        // an MTLIndirectCommandBuffer: the RT-compiled fragment is rejected by
        // ICB pipelines, and indirect draws carry the same GPU-authored payload.)
        static func meshField(_ blend: BlendMode, depth: MTLPixelFormat? = nil) -> PipelineKey {
            PipelineKey(vertex: "ollin_mesh_field_vertex", fragment: "ollin_mesh_fragment",
                        blend: blend, depthFormat: depth)
        }
        // StrandField (drawStrands): a mesh pipeline growing grass-like blades
        // inside the draw itself (no geometry buffers). The mesh stage emits the
        // solid path's MeshOut, so blades shade through the same lit fragment.
        static func strands(_ blend: BlendMode, depth: MTLPixelFormat? = nil) -> PipelineKey {
            PipelineKey(vertex: "", fragment: "ollin_mesh_fragment", blend: blend,
                        depthFormat: depth, object: "ollin_strand_object",
                        mesh: "ollin_strand_mesh", payloadLength: 16)
        }
        // OceanField (drawOcean): a grid with no geometry buffers, each vertex
        // working out its own corner from its index and reading the wave field
        // for where the water has moved it. Its own water fragment, not the lit
        // mesh one: the surface is a reflection and a body color rather than a
        // material.
        static func ocean(_ blend: BlendMode, depth: MTLPixelFormat? = nil) -> PipelineKey {
            PipelineKey(vertex: "ollin_ocean_vertex", fragment: "ollin_ocean_fragment",
                        blend: blend, depthFormat: depth)
        }
        // textured 3D triangle mesh: the surface samples a base-color texture at the
        // vertex UVs, otherwise the same depth-tested, lit mesh path.
        static func meshTextured(_ blend: BlendMode, depth: MTLPixelFormat? = nil) -> PipelineKey {
            PipelineKey(vertex: "ollin_mesh_textured_vertex", fragment: "ollin_mesh_textured_fragment",
                        blend: blend, depthFormat: depth)
        }
        // normal-mapped textured mesh: the textured path's twin whose fragment bends
        // the lighting normal by a tangent-space normal map (its vertex carries the
        // packed tangent through). A separate function pair rather than a branch in
        // the shipped fragment, so unmapped textured frames stay byte-identical by
        // construction (the codegen rule: control-flow growth re-contracts fast-math).
        static func meshNormalMapped(_ blend: BlendMode, depth: MTLPixelFormat? = nil) -> PipelineKey {
            PipelineKey(vertex: "ollin_mesh_nm_vertex", fragment: "ollin_mesh_nm_fragment",
                        blend: blend, depthFormat: depth)
        }
        // surface-mapped textured mesh: the textured path's second twin, for the PBR
        // map set (metallic-roughness / occlusion / emissive, the normal-map bend
        // folded in behind its own gate). Shares the nm vertex (it just passes the
        // packed tangent through); the fragment samples the maps and shades through
        // the hand-synced `meshLitColorMapped` tail.
        static func meshSurfaceMapped(_ blend: BlendMode, depth: MTLPixelFormat? = nil) -> PipelineKey {
            PipelineKey(vertex: "ollin_mesh_nm_vertex", fragment: "ollin_mesh_maps_fragment",
                        blend: blend, depthFormat: depth)
        }
        // wireframe 3D triangle mesh: triangle edges only (barycentric edge-shading),
        // unlit, depth-tested.
        static func meshWireframe(_ blend: BlendMode, depth: MTLPixelFormat? = nil) -> PipelineKey {
            PipelineKey(vertex: "ollin_mesh_wireframe_vertex", fragment: "ollin_mesh_wireframe_fragment",
                        blend: blend, depthFormat: depth)
        }
        // matcap 3D triangle mesh: the whole look is baked into a sphere texture sampled
        // by the view-space normal, independent of the scene lights. Depth-tested.
        static func meshMatcap(_ blend: BlendMode, depth: MTLPixelFormat? = nil) -> PipelineKey {
            PipelineKey(vertex: "ollin_mesh_matcap_vertex", fragment: "ollin_mesh_matcap_fragment",
                        blend: blend, depthFormat: depth)
        }
        // picture-painted 3D triangle mesh: each vertex carries its place in a
        // picture a camera took, read per pixel. Premultiplied, like the image
        // path whose textures it samples. Depth-tested.
        static func meshPicture(_ blend: BlendMode, depth: MTLPixelFormat? = nil,
                                squares: Bool = false) -> PipelineKey {
            PipelineKey(vertex: "ollin_mesh_picture_vertex",
                        fragment: squares ? "ollin_mesh_picture_squares_fragment" : "ollin_mesh_picture_fragment",
                        blend: blend, premultiplied: true, depthFormat: depth, placesDepth: depth != nil)
        }
        // depth-only 3D triangle mesh: hides what is drawn behind it afterwards
        // and writes no color. The blend mode has nothing to act on.
        static func meshOccluder(depth: MTLPixelFormat? = nil) -> PipelineKey {
            PipelineKey(vertex: "ollin_mesh_picture_vertex", fragment: "ollin_mesh_occluder_fragment",
                        depthFormat: depth, isDepthOnly: true)
        }
        // the live ground-grid overlay: a large y=0 plane whose fragment draws an
        // anti-aliased reference grid from the interpolated world XZ (reusing the mesh
        // vertex stage). Alpha-blended, depth-tested but not depth-writing (the no-write
        // state is selected on the encoder). Live host chrome, never in an export.
        static func grid(_ blend: BlendMode, depth: MTLPixelFormat? = nil) -> PipelineKey {
            PipelineKey(vertex: "ollin_mesh_vertex", fragment: "ollin_grid_fragment",
                        blend: blend, depthFormat: depth)
        }
        // mesh view-space normal G-buffer: re-render the meshes MSAA + depth-tested, writing
        // each surface's view-space normal (alpha 1) so the ambient-occlusion combine reads a
        // true normal instead of reconstructing one from depth. MSAA (not single-sample) so a
        // silhouette pixel resolves to a coverage-weighted mesh normal (renormalized on read)
        // rather than toggling between the mesh normal and the cleared background sub-pixel,
        // which shimmered the AO at edges; the resolved alpha carries that coverage. Inherits
        // the view sample count, matching the resolved scene depth the SSAO reads alongside it.
        // Material-agnostic: one pipeline for the solid / textured / matcap meshes. `.normal`
        // blend with the fragment's alpha 1 over a transparent clear is effectively a replace.
        static func meshNormal(depth: MTLPixelFormat) -> PipelineKey {
            PipelineKey(vertex: "ollin_mesh_normal_vertex", fragment: "ollin_mesh_normal_fragment",
                        depthFormat: depth)
        }
        // reflection G-buffer: re-render the meshes single-sample into two attachments
        // (world normal + coverage, metalness/roughness) with their own depth, feeding
        // the deferred ray-traced-reflection trace pass. Only encoded when reflections
        // are active on a ray-tracing device.
        static func rtReflectGBuffer(depth: MTLPixelFormat) -> PipelineKey {
            PipelineKey(vertex: "ollin_mesh_gbuffer_vertex", fragment: "ollin_mesh_gbuffer_fragment",
                        depthFormat: depth, isGBuffer: true)
        }
        // the deferred reflection trace: a full-screen pass writing two attachments, the
        // radiance the ray found and the ray that found it. The second is read only by the
        // glossy resolve (which reuses a neighbor's ray as a sample of its own lobe), but
        // it is written either way, so one fragment serves both paths and cannot drift.
        static let rtReflectTrace = PipelineKey(vertex: "ollin_present_vertex",
                                                fragment: "ollin_rt_reflect_trace",
                                                isGBuffer: true, gBufferAttachments: 2)
        // caustics G-buffer: the reflection G-buffer's recipe plus a third attachment
        // for the baked vertex color, which the photon-splat pass shades against.
        // Only encoded when caustics are active on a ray-tracing device.
        static func causticsGBuffer(depth: MTLPixelFormat) -> PipelineKey {
            PipelineKey(vertex: "ollin_caustics_gbuffer_vertex",
                        fragment: "ollin_caustics_gbuffer_fragment",
                        depthFormat: depth, isGBuffer: true, gBufferAttachments: 3)
        }
        // caustics photon splat: instanced elliptical footprints, additively blended
        // into the single-sample caustics layer; the fragment depth-tests manually
        // against the caustics G-buffer's depth, so the pass carries no depth.
        static let causticsSplat = PipelineKey(vertex: "ollin_caustics_splat_vertex",
                                               fragment: "ollin_caustics_splat_fragment",
                                               effectFormat: .rgba32Float,
                                               isCausticSplat: true)
        /// The depth of field's small bright sources, drawn as discs of their own
        /// and added to the finished blur: the splat's additive pipeline, into the
        /// pass's own format, the alpha joined as a coverage.
        static func lensSprites(format: MTLPixelFormat?) -> PipelineKey {
            PipelineKey(vertex: "ollin_lens_sprites_vertex", fragment: "ollin_lens_sprites_fragment",
                        effectFormat: format, isCausticSplat: true, joinsCoverage: true)
        }
        // lens flare ghosts followed ray by ray: a bent grid per ghost, added into the
        // single-sample float layer the ghosts are gathered on. The same additive,
        // depthless target the caustics splat draws into, so the same pipeline shape.
        // the dirt on the front of the lens: a small quad per speck, added onto the
        // single-sample canvas the first-order ghosts are gathered on.
        static let flareDirt = PipelineKey(vertex: "ollin_flare_dirt_vertex",
                                           fragment: "ollin_flare_dirt_fragment",
                                           isCausticSplat: true)
        static let flareGhostTrace = PipelineKey(vertex: "ollin_flare_trace_vertex",
                                                 fragment: "ollin_flare_trace_fragment",
                                                 isCausticSplat: true, isFlareTrace: true)
        // subsurface-scatter mask: re-render the meshes single-sample into one float
        // attachment (uv-space blur step, mark, view depth, profile index) with its own
        // depth, so occluders suppress hidden scattering surfaces. Feeds the separable
        // diffusion blur; only encoded when the frame carries a scattering material.
        static func scatterMask(depth: MTLPixelFormat) -> PipelineKey {
            PipelineKey(vertex: "ollin_mesh_scatter_vertex", fragment: "ollin_mesh_scatter_fragment",
                        depthFormat: depth, isScatterMask: true)
        }
        // mover velocity (temporal AA): re-render this frame's declared movers
        // into an rg16Float screen-motion texture with its own depth, multisampled
        // at the geometry pass's count and resolved by the nearest sample, so the
        // resolve reprojects their history exactly down to a half-covered edge
        // pixel. Only encoded when TAA is live and the frame declared movers
        // (`withMotion`), or when the blur needs them.
        static func meshVelocity(depth: MTLPixelFormat) -> PipelineKey {
            PipelineKey(vertex: "ollin_mesh_velocity_vertex",
                        fragment: "ollin_mesh_velocity_fragment",
                        depthFormat: depth, isVelocity: true)
        }
        // the same pass for a mesh that changes shape (`drawMesh(_:previous:)`):
        // each vertex reads its own previous world position from a second buffer
        // instead of one transform for the range; same fragment, same target.
        static func meshVelocityDeforming(depth: MTLPixelFormat) -> PipelineKey {
            PipelineKey(vertex: "ollin_mesh_velocity_deform_vertex",
                        fragment: "ollin_mesh_velocity_fragment",
                        depthFormat: depth, isVelocity: true)
        }
        // the velocity pass's depth-only occluder phase: everything that is not a
        // mover, rasterized for depth alone (the plain mesh vertex, no fragment,
        // color masked off) so a hidden mover loses the depth test.
        static func meshVelocityOccluder(depth: MTLPixelFormat) -> PipelineKey {
            PipelineKey(vertex: "ollin_mesh_vertex", fragment: "",
                        depthFormat: depth, isVelocity: true, isVelocityOccluder: true)
        }
        // the same two for instanced copies: a mover's copies each carried back
        // through last frame's matrix for that copy, and every other instanced
        // draw rasterized for depth alone through the instanced vertex
        static func meshVelocityInstanced(depth: MTLPixelFormat) -> PipelineKey {
            PipelineKey(vertex: "ollin_mesh_velocity_instanced_vertex",
                        fragment: "ollin_mesh_velocity_fragment",
                        depthFormat: depth, isVelocity: true)
        }
        static func meshVelocityInstancedOccluder(depth: MTLPixelFormat) -> PipelineKey {
            PipelineKey(vertex: "ollin_mesh_instanced_vertex", fragment: "",
                        depthFormat: depth, isVelocity: true, isVelocityOccluder: true)
        }
        // depth-scene backdrop: a textured quad that also writes per-pixel depth from
        // a depth map (premultiplied color, like the image path; outputs [[depth]]).
        static func depthScene(_ blend: BlendMode, depth: MTLPixelFormat? = nil) -> PipelineKey {
            PipelineKey(vertex: "ollin_image_vertex", fragment: "ollin_depthscene_fragment",
                        blend: blend, premultiplied: true, depthFormat: depth)
        }
        // clip push: rasterize the clip region's fill triangles into the stencil
        // (increment where the current level passes); stencil-only, color masked off.
        static func clipWrite(depth: MTLPixelFormat? = nil) -> PipelineKey {
            PipelineKey(vertex: "ollin_vertex", fragment: "ollin_clip_fragment",
                        depthFormat: depth, stencilFormat: .stencil8, isClipWrite: true)
        }
        // clip pop: one fullscreen triangle that decrements the popped level back
        // wherever the push raised it; stencil-only, color masked off.
        static func clipCover(depth: MTLPixelFormat? = nil) -> PipelineKey {
            PipelineKey(vertex: "ollin_clip_cover_vertex", fragment: "ollin_clip_fragment",
                        depthFormat: depth, stencilFormat: .stencil8, isClipWrite: true)
        }
        // final fullscreen tone-map pass, float -> sRGB drawable
        static let present = PipelineKey(vertex: "ollin_present_vertex",
                                         fragment: "ollin_present_fragment", isPresent: true)
        // the same pass warped onto a wall and faded at its edges (screen only)
        static let presentProjected = PipelineKey(vertex: "ollin_present_vertex",
                                                  fragment: "ollin_present_projected_fragment",
                                                  isPresent: true, isProjected: true)
        // an effects filter pass: a fullscreen-triangle `fragment` (sharing the
        // present vertex) writing the linear-float intermediate, single-sample, replace.
        static func effect(_ fragment: String, format: MTLPixelFormat? = nil) -> PipelineKey {
            PipelineKey(vertex: "ollin_present_vertex", fragment: fragment,
                        isEffect: true, effectFormat: format)
        }
        /// An effect drawn into a multisampled geometry pass with these attachments.
        static func effectInPass(_ fragment: String, format: MTLPixelFormat?,
                                 depthFormat: MTLPixelFormat?, stencilFormat: MTLPixelFormat?) -> PipelineKey {
            PipelineKey(vertex: "ollin_present_vertex", fragment: fragment,
                        depthFormat: depthFormat, isEffect: true, effectFormat: format,
                        stencilFormat: stencilFormat, effectMultisample: true)
        }
        // depth-only shadow pass (mesh geometry from the light's point of view)
        static let meshShadow = PipelineKey(vertex: "ollin_mesh_shadow_vertex",
                                            fragment: "", isShadow: true)
        // the instanced sibling: instanced-mesh copies cast into the same 2D map
        static let meshInstancedShadow = PipelineKey(vertex: "ollin_mesh_instanced_shadow_vertex",
                                                     fragment: "", isShadow: true)
        // the MeshField siblings: a field casts through its light-culled draws, its
        // draw-time matrix composed
        static let meshFieldShadow = PipelineKey(vertex: "ollin_mesh_field_shadow_vertex",
                                                 fragment: "", isShadow: true)
        static let meshFieldPointShadowMin = PipelineKey(
            vertex: "ollin_mesh_field_point_shadow_vertex",
            fragment: "ollin_mesh_point_shadow_fragment", isShadow: true, pointShadowOp: 1)
        static let meshFieldPointShadowMax = PipelineKey(
            vertex: "ollin_mesh_field_point_shadow_vertex",
            fragment: "ollin_mesh_point_shadow_fragment", isShadow: true, pointShadowOp: 2)
        // depth-only shadow pass for a raymarched 3D field: the same fullscreen-tri vertex as
        // the main raymarch, marched from the light's POV, writing the hit's light-clip depth
        // into the directional/spot 2D map so meshes receive the field's cast shadow.
        static let raymarchShadow = PipelineKey(vertex: "ollin_raymarch_vertex",
                                                fragment: "ollin_raymarch_shadow_fragment", isShadow: true)
        // omnidirectional shadow pass: six cube faces in one layered pass (instanced,
        // `render_target_array_index`) for a point caster. Two draws into one rg32Float
        // cube (mid-point shadow mapping): MIN-blend the distance into R (nearest),
        // MAX-blend into G (farthest); the receiver shadows past the midpoint.
        static let meshPointShadowMin = PipelineKey(vertex: "ollin_mesh_point_shadow_vertex",
                                                    fragment: "ollin_mesh_point_shadow_fragment",
                                                    isShadow: true, pointShadowOp: 1)
        static let meshPointShadowMax = PipelineKey(vertex: "ollin_mesh_point_shadow_vertex",
                                                    fragment: "ollin_mesh_point_shadow_fragment",
                                                    isShadow: true, pointShadowOp: 2)
        // the instanced siblings: each copy into all six cube faces (6 * copies instances)
        static let meshInstancedPointShadowMin = PipelineKey(
            vertex: "ollin_mesh_instanced_point_shadow_vertex",
            fragment: "ollin_mesh_point_shadow_fragment", isShadow: true, pointShadowOp: 1)
        static let meshInstancedPointShadowMax = PipelineKey(
            vertex: "ollin_mesh_instanced_point_shadow_vertex",
            fragment: "ollin_mesh_point_shadow_fragment", isShadow: true, pointShadowOp: 2)

        /// The pipeline a recorded batch needs, from its geometry kind, blend, the
        /// active depth format (nil in 2D), and — for a mesh — whether it's textured.
        static func forBatch(_ kind: GeometryKind, _ blend: BlendMode,
                             depth: MTLPixelFormat? = nil, textured: Bool = false,
                             wireframe: Bool = false, matcap: Bool = false,
                             grid: Bool = false, normalMapped: Bool = false,
                             surfaceMapped: Bool = false, light: Bool = false,
                             edges: Bool = false, picture: Bool = false,
                             occluder: Bool = false, shapeNeeds: UInt8 = 0,
                             imageHold: ImageHold = .none, squares: Bool = false,
                             placesDepth: Bool = false) -> PipelineKey {
            switch kind {
            case .triangles:  return .solid(blend, depth: depth)
            case .fringe:     return .fringe(blend, depth: depth)
            case .sdf:
                var key = PipelineKey.sdf(blend, depth: depth)
                key.shapeNeeds = shapeNeeds
                return key
            case .sdfGroup:   return .sdfGroup(blend, depth: depth)
            case .sdfGroup3D: return .raymarch(blend, depth: depth)
            case .image:      return .image(blend, depth: depth, hold: imageHold, squares: squares,
                                            placesDepth: placesDepth)
            case .glyphAtlas: return .glyphAtlas(blend, depth: depth)
            case .particles:  return .points(blend, depth: depth, light: light)
            case .points3D:   return .pointCloud(blend, depth: depth)
            case .lines3D:    return edges ? .meshEdges(blend, depth: depth) : .lines3D(blend, depth: depth)
            case .mesh3D:
                return grid          ? .grid(blend, depth: depth)
                     : occluder      ? .meshOccluder(depth: depth)
                     : picture       ? .meshPicture(blend, depth: depth, squares: squares)
                     : wireframe     ? .meshWireframe(blend, depth: depth)
                     : matcap        ? .meshMatcap(blend, depth: depth)
                     : surfaceMapped ? .meshSurfaceMapped(blend, depth: depth)
                     : normalMapped  ? .meshNormalMapped(blend, depth: depth)
                     : textured      ? .meshTextured(blend, depth: depth)
                                     : .mesh(blend, depth: depth)
            case .meshInstanced: return .meshInstanced(blend, depth: depth)
            case .meshField:  return .meshField(blend, depth: depth)
            case .strands:    return .strands(blend, depth: depth)
            case .ocean:      return .ocean(blend, depth: depth)
            case .depthScene: return .depthScene(blend, depth: depth)
            case .clipPush:   return .clipWrite(depth: depth)
            case .clipPop:    return .clipCover(depth: depth)
            // Never reached: a `.retained` reference batch is handed off before the
            // pipeline lookup (its inner runs each resolve their own key here).
            case .retained:   return .solid(blend, depth: depth)
            }
        }
    }

    let device: MTLDevice
    /// The queue the frames go out on. Replaced when the GPU refuses it after a
    /// hang (`replaceSpentQueue`); nothing else here is bound to it.
    private(set) var commandQueue: MTLCommandQueue
    var library: MTLLibrary
    /// The display/drawable format. sRGB 8-bit by default; a wide-gamut or
    /// high-dynamic-range sketch presents into `rgba16Float` instead (see
    /// `ColorOutput`). The final present pass writes here; it's never a geometry
    /// render target anymore.
    let pixelFormat: MTLPixelFormat
    /// How the present pass encodes for that format: 8-bit sRGB (the shipped
    /// path), linear Display P3, or PQ Rec. 2020 for an HDR video frame. Fixed
    /// for the renderer's lifetime, like `pixelFormat`, which it pairs with.
    let presentEncoding: PresentEncoding
    /// The brightest value the present pass will send, as a multiple of SDR
    /// white. 1 is standard range and stays that way; an `extended` sketch's
    /// host raises it each frame to the display's reported headroom, so nothing
    /// is sent that the panel would only clip anyway (the host applies
    /// `ColorOutput.ceiling(displayHeadroom:)`, so `wide` stays at 1 whatever
    /// the screen can do). Unused by the 8-bit and PQ paths.
    var presentCeiling: Float
    /// How the presented frame is fitted to what it is thrown onto: nil at a
    /// desk, a resolved placement while a piece runs under an
    /// `Installation.Projection`. Set by the host that owns the window, and read
    /// only where the frame goes to a drawable, so no export carries it.
    var projection: ProjectionPlacement?
    /// How large the canvas has to be drawn to feed every display it goes on,
    /// when it goes on more than one. Nil for the ordinary run, where the one
    /// drawable it is presented into says how large it needs to be.
    ///
    /// A wall asks for more than the display drawing it: a projector carrying
    /// half the canvas at its own resolution needs the whole canvas drawn at
    /// twice that. Set by the host that owns the windows, once the displays are
    /// known and again when they change.
    var wallDemand: CGSize?
    /// The compositing substrate: a linear `rgba16Float` intermediate every
    /// geometry pipeline renders into, so values can exceed 1.0 (additive light)
    /// and many translucent blends don't band the way an 8-bit target would. The
    /// present pass tone-maps + encodes it down to `pixelFormat`.
    let linearFormat: MTLPixelFormat = .rgba16Float
    /// MSAA sample count for the float geometry targets (the drawable itself is
    /// single-sample — MSAA happens in the intermediate, then resolves before the
    /// present pass tone-maps).
    let sampleCount: Int
    /// Depth format for 3D passes (an active `Camera3D`). 2D passes carry no depth
    /// attachment, so a 2D sketch allocates none of this.
    let depthPixelFormat: MTLPixelFormat = .depth32Float

    /// Render pipelines, built on first use and reused. Keyed by `Pipeline` so
    /// a new capability is a new case + a branch in `makePipeline(_:)`, never
    /// more inline construction in `init` (see CLAUDE.md).
    var pipelines: [PipelineKey: MTLRenderPipelineState] = [:]

    /// The fragments whose pipeline would not build, each said once (see
    /// `pipeline(_:)`), so a kind of drawing that cannot be done says so one
    /// time and not on every frame.
    var fragmentsNotedAsFailing: Set<String> = []

    /// Compute kernels are open-ended (one per user source), so they can't be a
    /// fixed enum like the render pipelines. They're cached separately, keyed by a
    /// hash of the composed source + the entry name. The composed *library* is
    /// cached per source too, so several entries in one source share one compile.
    struct ComputeKey: Hashable { let sourceHash: UInt64; let entry: String }
    var computePipelines: [ComputeKey: MTLComputePipelineState] = [:]
    /// What each geometry pass with volumes resolved for them (keyed by its
    /// target, nil for the canvas), taken by the composite that follows it.
    var volumePassLights: [ObjectIdentifier?: VolumePassLight] = [:]
    /// The light-transmittance grids, kept while the volume and light they
    /// were computed for hold still (`used` is the composite they last served).
    var volumeLightCache: [VolumeLightKey: (texture: MTLTexture, used: UInt64)] = [:]
    var volumeLightGeneration: UInt64 = 0
    var volumeLightStandIn: MTLTexture?
    /// Transmittance grids the cache let go of, reused for a grid of the same
    /// size before a new texture is made (a kernel-written cloud wants one every
    /// frame).
    var volumeLightPool: [MTLTexture] = []
    /// Each volume source's occupancy (`VolumeOccupancy`), keyed by its
    /// content, worked out again when a kernel rewrites the grid.
    var volumeOccupancyCache: [UInt64: VolumeOccupancy] = [:]
    /// The occupancy a volume without one of its own reads: every block held,
    /// so its march strides past nothing.
    var volumeOccupancyStandIn: MTLTexture?
    /// The tight box a volume without an occupancy of its own reads: the
    /// whole grid.
    var volumeBoundsStandIn: MTLBuffer?
    /// This frame's volumes with their GPU resources resolved (`prepareVolumes`),
    /// read by every geometry pass for the cloud's shadow and by the composite
    /// after each pass for the cloud itself.
    var preparedVolumes: [PreparedVolume] = []
    /// The one zero entry a pass with no casting volume binds at the lit mesh
    /// fragments' buffer 11.
    var volumeShadowStandIn: MTLBuffer?
    /// The frame's volumetric quality, noted by `prepareVolumes` for the march
    /// step `makeVolumeDraw` sizes.
    var drawerVolumetricQuality: VolumetricQualitySetting = .tier(.default)
    var computeLibraries: [UInt64: MTLLibrary] = [:]
    /// The same pipelines keyed by the kernel's own source alone, for a kernel
    /// written in the sketch's source (`ComputeKernel.quickHash`): the library
    /// half of its composed text never changes within a process, so a hit here
    /// skips composing it (the shared library read and its includes resolved,
    /// then a hash over the whole text) on every dispatch of every frame, which
    /// a runner's sample once measured at two thirds of a GPU simulation test's
    /// time. `anInlineKernelIsFoundWithoutComposingTheLibrary` holds the key to
    /// matching. A kernel loaded from a file, or one that includes another, is
    /// not keyed here, since a file under it may have been edited and the
    /// composed hash is what notices.
    var quickComputePipelines: [ComputeKey: MTLComputePipelineState] = [:]

    /// User-supplied shaders (the `Shader` type) compile to their own small library,
    /// like compute kernels: keyed by a hash of the composed source (lib + wrapper +
    /// user code), so a shader recompiles only when its source changes, not per frame.
    /// A *failed* compile is cached too (`userShaderErrors`) so a broken shader doesn't
    /// retry every frame; the cache is cleared on a framework-shader reload.
    /// What a user `Shader` is compiled as: the three effect-graph shapes, and the two
    /// kernels of a `Sim.shader` field (the step over the state, the inject that lays
    /// this frame's marks onto it), whose wrapper reads the state as data.
    /// What a user shader is compiled as: a layer pass by how many layers it reads
    /// (`generator`/`filter`/`combine`), a simulation kernel (`simStep`/`simInject`),
    /// or `paint`: the shader run inside the SDF, triangle, and fringe fragments
    /// for a shape drawn under `fill(shader)` / `stroke(shader)`, whose library
    /// carries the three paint pipelines (`paintPipeline(for:kind:key:)`).
    enum UserShaderVariant { case generator, filter, combine, simStep, simInject, paint }
    /// A paint pipeline: one shader's compiled library (by its composed hash) built
    /// against one geometry pipeline's blend, depth, stencil, and color format.
    struct PaintPipelineKey: Hashable { let hash: UInt64; let key: PipelineKey }
    var paintPipelines: [PaintPipelineKey: MTLRenderPipelineState] = [:]
    /// The paint pipelines the device refused to build, so each is asked for
    /// once. Emptied with the other user-shader caches.
    var refusedPaintPipelines: Set<PaintPipelineKey> = []
    /// The samplers a simulation field's edge rule binds for its step passes, keyed by
    /// `FieldEdge` (bit 0 wraps x, bit 1 wraps y): the image sampler's filtering with
    /// the address mode the field asked for, so a tap past the border wraps or clamps
    /// in the sampler and the shaders carry no edge branch. Built on first use.
    var simSamplers: [Int: MTLSamplerState] = [:]
    /// A 1x1 transparent-black texture bound where a `Sim.shader` kernel's `inputs`
    /// name a layer that was not drawn this frame, so `input(info, i)` reads zero and
    /// never an unbound slot. Made on first use.
    var blankInputTexture: MTLTexture?
    var userShaderLibraries: [UInt64: MTLLibrary] = [:]
    var userShaderPipelines: [UInt64: MTLRenderPipelineState] = [:]
    var userShaderErrors: [UInt64: ShaderCompileError] = [:]
    /// How many times a user shader's pipeline has been asked of the device,
    /// and a failure a test plants there: a library that compiles under a
    /// pipeline that will not build is not something a short shader can be
    /// made to do, and it is the case the two caches have to agree on.
    var userPipelineBuilds = 0
    var plantedUserPipelineFailure = false
    struct PlantedPipelineFailure: Error {}
    /// One attempt at building a user shader's pipeline, counted.
    func noteUserPipelineBuild() throws {
        userPipelineBuilds += 1
        if plantedUserPipelineFailure { throw PlantedPipelineFailure() }
    }
    /// The composed-source hash a shader's own text, file, modules, variant and
    /// output format lead to, so an encode never composes or hashes the spliced
    /// library again for a shader it has already seen.
    var userShaderHashes: [String: UInt64] = [:]
    /// Contents of `.metal` resource shaders, with their own `#include`s already
    /// resolved, cached by absolute path (read once, not per frame). Cleared on
    /// invalidation so an edited `.metal`, or an edited file it includes, is re-read.
    var userShaderSources: [String: ResolvedShaderSource] = [:]
    /// A shader's source with its includes resolved, beside anything the resolver could
    /// not honor (a file it could not find, a cycle). A problem is reported as the
    /// shader's compile error, before the compiler is ever asked.
    struct ResolvedShaderSource {
        let source: String
        let problems: [String]
    }
    /// Hashes already printed to stderr, so a broken shader logs once (for a plain
    /// `swift run`), not every frame.
    var printedShaderErrorHashes: Set<UInt64> = []
    /// This frame's user-shader compile state, reset to `nil` at the top of each
    /// render and set when a shader fails to compile. The host (OllinLive) reads it
    /// after each frame to drive the on-screen error overlay; a standalone run
    /// ignores it and relies on the stderr print.
    var currentUserShaderError: ShaderCompileError?
    /// The current frame's time/mouse/frame values, snapshotted at the top of the
    /// effect pass so a user shader (generator, filter, or combine) can fill its
    /// `ShaderInfo` without threading the drawer through every effect call site.
    var frameComputeUniforms = OllinComputeUniforms(
        resolution: .zero, mouse: .zero, time: 0, dt: 0, frameCount: 0, particleCount: 0, custom: .zero)

    /// The frame being encoded, counted as it goes: draw calls, passes, and the
    /// geometry each path carried, plus the four-way time split. The runner
    /// reads it right after `render(...)` and hands it to the extensions on
    /// `FrameInfo`, so a profiler reads the same numbers the renderer acted on.
    var profile = FrameProfile()

    /// Whether to record the name of each pass as it is encoded. Off by default
    /// and armed for a single frame by the GPU capture, so a normal frame pays
    /// one boolean test per pass.
    var logsPassNames = false
    /// The names of the passes encoded while `logsPassNames` was on, in order.
    var passLog: [String] = []

    /// The last finished command buffer's GPU time, in milliseconds. Written
    /// from the completed handler, which runs off the main actor, so it uses a
    /// lock rather than the renderer's own (main-actor) state. Read one or two
    /// frames later, which the smoothing in `FrameStats` hides.
    let gpuFrameMS = OSAllocatedUnfairLock(initialState: 0.0)

    /// What finished frames said about themselves: a failed live command
    /// buffer is written to standard error, a failed headless one is handed
    /// back to its drive, and an overflow of memoryless attachments turns
    /// every later pass to backed ones (`attachmentStorage`).
    let gpuFailures = GPUFailures()

    /// Why the last headless frame failed on the GPU, or nil when it came
    /// back. Cleared as each headless frame starts, and read by the exports
    /// for the sentence their error carries.
    private(set) var lastHeadlessFailure: String?

    /// How many headless frames failed on the GPU and could not be drawn
    /// again. Only ever grows, so an export notes it at its start and refuses
    /// to write a frame once it has moved: a frame whose picture builds on the
    /// one before is spoiled by any failure before it, a warmup's included.
    private(set) var unrecoveredFailures = 0

    /// How many times a headless frame the GPU threw away is drawn again
    /// before the drive is told. A command buffer is discarded when another
    /// program's work faults the GPU, which passes, so one more try usually
    /// draws it.
    static let headlessRedraws = 2

    /// The headless commits, counted from this renderer's first, a test plants
    /// as discarded: each is dropped unrun, the way the GPU drops another
    /// program's victim, without anything having to fault the GPU. Empty in a
    /// normal run.
    var plantedDiscards: Set<Int> = []
    /// How many live frames have had their completion armed, counted as each
    /// is; the planted hang below is read against it.
    private var liveCommits = 0
    /// The live frame whose completion is read as a GPU hang although it ran,
    /// planted by a test of the recovery; `nil` outside one.
    var plantedLiveHang: Int?
    /// How many times a spent command queue was replaced (`replaceSpentQueue`).
    private(set) var queueReplacements = 0
    /// The last replacement's sentence, until the runner takes it for the stats.
    private var pendingRecoveryNotice: String?
    private var headlessCommits = 0

    /// Make a render encoder and count the pass. Every pass in the renderer
    /// goes through here, so the profile's pass count stays honest as passes
    /// are added: a new shadow, probe, or filter pass counts itself.
    func countedEncoder(_ buffer: MTLCommandBuffer,
                        _ descriptor: MTLRenderPassDescriptor,
                        caller: String = #function) -> MTLRenderCommandEncoder? {
        // Naming the caller costs nothing at a call site (the compiler fills it
        // in), and it turns the pass count into a pass *list* for one frame when
        // something asks: the GPU capture prints it, so a sketch can see which
        // passes it is paying for and not only how many.
        if logsPassNames { passLog.append(caller) }
        profile.passes += 1
        return buffer.namedRenderEncoder(descriptor: descriptor, caller)
    }

    /// A command buffer for one frame. With `reportingPasses`, it keeps each
    /// pass's outcome, so a frame the GPU throws away says which pass failed
    /// (`GPUFailures.passReport`). A drive that waits for its frame always asks:
    /// an export, a figure, and a test are where a failure is read by someone.
    /// The live window asks once a frame of its own has failed, so a healthy
    /// window's frames keep no record and name no pass.
    func makeCommandBuffer(reportingPasses: Bool = true) -> MTLCommandBuffer? {
        guard reportingPasses else { return commandQueue.makeCommandBuffer() }
        let descriptor = MTLCommandBufferDescriptor()
        descriptor.errorOptions = .encoderExecutionStatus
        return commandQueue.makeCommandBuffer(descriptor: descriptor)
    }

    /// Triple-buffered vertex storage, gated by a semaphore so the CPU never
    /// overwrites vertices the GPU is still reading. Writing one shared buffer
    /// every frame with no synchronization tears the on-screen geometry (e.g.
    /// gaps in a stroked ring) because the next frame stomps it mid-draw. Each
    /// slot is grown on demand to keep steady-state frames allocation-free.
    /// How many frames the GPU may hold at once. Not private: an effect that
    /// rewrites a shared buffer every frame (`LineSpray`) sizes its own ring
    /// by it, since a slot written once per frame is then read only by frames
    /// that have completed.
    nonisolated static let maxFramesInFlight = 3
    private let frameBoundary = DispatchSemaphore(value: MetalRenderer.maxFramesInFlight)

    /// The largest point primitive the GPU rasterizes, in texels (Metal's
    /// `[[point_size]]` cap). A particle batch whose largest named size would
    /// need a larger point keeps its quads.
    static let maxPointSize: Float = 511

    /// Whether a particle batch whose largest size the sketch named draws each
    /// particle as one point primitive. On, always, outside a test: off, every
    /// such batch keeps its four-vertex quad, which is what a probe draws beside
    /// the points to show they land on the same pixels.
    nonisolated(unsafe) static var drawsParticlesAsPoints = true

    /// Whether a volume's march strides through the blocks of its grid that
    /// hold no medium. On, always, outside a test: off, every march reads its
    /// grid step by step, which is what a probe draws beside the skipping march
    /// to show the two leave the same bytes.
    nonisolated(unsafe) static var skipsEmptyVolumeBlocks = true

    /// Whether a solid glass body's walk through the scene behind it
    /// (`sceneThroughGlass()`) passes over the blocks of the layer its ray cannot
    /// meet anything in. On, always, outside a test: off, every walk reads every
    /// pixel on its ray, which is what a probe draws beside the skipping walk to
    /// show the two leave the same bytes.
    nonisolated(unsafe) static var skipsSceneBlocks = true

    /// Whether a particle batch's covering square is drawn as one point
    /// primitive for `style` at this pass's `pixelScale` (texels per canvas
    /// point), given the largest particle it holds in points: the square the
    /// shader sizes for it, the disc plus its margin on the coarser axis, has
    /// to fit the GPU's cap. A one-texel light point is a one-texel square
    /// whatever the scale, so a spray of sub-pixel points always fits.
    static func particlePointFits(maxSize: Float, style: ParticleStyle, pixelScale: SIMD2<Float>) -> Bool {
        guard drawsParticlesAsPoints, maxSize.isFinite, maxSize >= 0 else { return false }
        let scale = max(pixelScale.x, pixelScale.y)
        let side: Float
        switch style {
        case .marks: side = max(maxSize * scale, 0.5) + 2.5
        case .light: side = max(maxSize * scale + 2, 2.125)
        }
        return side <= maxPointSize
    }
    /// How many of those slots the GPU still holds, kept beside the semaphore
    /// because a semaphore cannot be asked: waiting on it is the only way to
    /// learn, and that wait lands on whichever thread starts the frame. On the
    /// live path that is the main thread, which is also the one AppKit and
    /// SwiftUI run on, so a frame the GPU has no room for freezes the window
    /// rather than merely slowing the picture. `canStartFrame` is the question
    /// asked instead; every slot claimed and every slot handed back below moves
    /// this with the semaphore, the GPU's completed handler included.
    private let framesInFlight = OSAllocatedUnfairLock(initialState: 0)
    /// Whether a frame can start without the caller waiting on the GPU.
    ///
    /// False means every buffer in the ring is still in flight. A caller that
    /// draws anyway is not wrong, only blocked: it stops until the GPU hands a
    /// slot back. The live path asks first and skips the whole refresh instead,
    /// so a sketch heavy enough to fall behind gives slow frames and a window
    /// that still answers the mouse, rather than a picture and a window that
    /// both stop. Nothing else in the frame is skipped by asking: a skipped
    /// refresh does not draw, so it has nothing to throw away.
    var canStartFrame: Bool {
        framesInFlight.withLock { $0 } < MetalRenderer.maxFramesInFlight
    }

    /// How many live frames the GPU still holds, for the tests.
    var inFlightFrames: Int { framesInFlight.withLock { $0 } }

    /// Count a live frame whose completion is being armed, and say whether a
    /// test planted a hang on it.
    private func armLiveCommit() -> Bool {
        defer { liveCommits += 1 }
        return plantedLiveHang == liveCommits
    }

    /// Replace the command queue when the GPU has stopped taking its work. A
    /// hang the system blames on one of this process's frames resets the GPU
    /// and then refuses every later submission on the queue that carried it,
    /// so a window that kept drawing showed its last finished frame for good;
    /// a fresh queue from the same device is taken again at once, with every
    /// texture and pipeline untouched (none is bound to a queue), so the sketch
    /// carries on and only the frames between the hang and this call are lost.
    /// Called at the top of a live frame, on the thread that draws, where every
    /// frame of the old queue has either finished or been refused and handed
    /// its slot back. Returns the sentence said for it, or `nil` when the queue
    /// is fine.
    @discardableResult
    func replaceSpentQueue() -> String? {
        guard gpuFailures.queueIsSpent, let queue = device.makeCommandQueue() else { return nil }
        commandQueue = queue
        gpuFailures.clearSpent()
        // The readbacks the refused frames owed will never be delivered.
        dropPendingLayerReadbacks()
        queueReplacements += 1
        let sentence = "the GPU hung on a frame and stopped taking this window's queue; "
            + "the window carried on with a new one"
        gpuFailures.note(sentence)
        pendingRecoveryNotice = sentence
        return sentence
    }

    /// The last replacement's sentence, once: the runner hands it to the stats.
    func takeRecoveryNotice() -> String? {
        defer { pendingRecoveryNotice = nil }
        return pendingRecoveryNotice
    }

    /// Take a slot in the ring, blocking until one is free. Paired with
    /// `returnFrameSlot()`, and the two must stay in lockstep or the count the
    /// live path reads drifts from the semaphore it mirrors.
    private func takeFrameSlot() {
        frameBoundary.wait()
        framesInFlight.withLock { $0 += 1 }
    }

    /// Hand a slot back on a frame that encoded nothing. The GPU's own
    /// completed handler does the same pair inline, since it runs off-actor.
    private func returnFrameSlot() {
        framesInFlight.withLock { $0 -= 1 }
        frameBoundary.signal()
    }
    var vertexBuffers: [MTLBuffer?] = Array(repeating: nil, count: MetalRenderer.maxFramesInFlight)
    /// Parallel ring for SDF instance data, advanced with `frameIndex` alongside
    /// `vertexBuffers` (one semaphore gates both — they're written and read
    /// together each frame).
    var sdfBuffers: [MTLBuffer?] = Array(repeating: nil, count: MetalRenderer.maxFramesInFlight)
    var frameIndex = 0

    /// A separate vertex buffer for off-screen `image(of:)` renders, so headless
    /// export never shares a slot with the on-screen ring. Export is synchronous
    /// (it waits for the GPU before reading back), so one reusable buffer is
    /// enough — no ring needed — but it must not be a ring slot the live loop
    /// could still be reading for an in-flight frame.
    var exportBuffer: MTLBuffer?
    var sdfExportBuffer: MTLBuffer?

    /// Parallel ring + export buffers for the SDF-combinator group instances and
    /// their flat node programs, advanced with `frameIndex` like the others.
    var sdfGroupBuffers: [MTLBuffer?] = Array(repeating: nil, count: MetalRenderer.maxFramesInFlight)
    var sdfNodeBuffers: [MTLBuffer?] = Array(repeating: nil, count: MetalRenderer.maxFramesInFlight)
    var sdfGroupExportBuffer: MTLBuffer?
    var sdfNodeExportBuffer: MTLBuffer?
    var sdf3DGroupBuffers: [MTLBuffer?] = Array(repeating: nil, count: MetalRenderer.maxFramesInFlight)
    var sdf3DNodeBuffers: [MTLBuffer?] = Array(repeating: nil, count: MetalRenderer.maxFramesInFlight)
    var sdf3DGroupExportBuffer: MTLBuffer?
    var sdf3DNodeExportBuffer: MTLBuffer?

    /// Parallel ring + export buffer for textured-quad (image) vertices, advanced
    /// with `frameIndex` like the others.
    var imageBuffers: [MTLBuffer?] = Array(repeating: nil, count: MetalRenderer.maxFramesInFlight)
    var imageExportBuffer: MTLBuffer?

    /// Parallel ring + export buffer for SDF-atlas text quads (also
    /// `OllinImageVertex`), advanced with `frameIndex` like the others.
    var glyphBuffers: [MTLBuffer?] = Array(repeating: nil, count: MetalRenderer.maxFramesInFlight)
    var glyphExportBuffer: MTLBuffer?

    /// Parallel ring + export buffer for 3D point-cloud splats (`OllinPoint`),
    /// advanced with `frameIndex` like the others.
    var pointBuffers: [MTLBuffer?] = Array(repeating: nil, count: MetalRenderer.maxFramesInFlight)
    var pointExportBuffer: MTLBuffer?
    /// Ring + export buffers for the lines drawn through the 3D camera: each
    /// frame's core vertices, then its fringe vertices, in one buffer.
    var lineBuffers: [MTLBuffer?] = Array(repeating: nil, count: MetalRenderer.maxFramesInFlight)
    var lineExportBuffer: MTLBuffer?

    /// Parallel ring + export buffer for solid 3D mesh vertices (`OllinMeshVertex`),
    /// advanced with `frameIndex` like the others.
    var meshBuffers: [MTLBuffer?] = Array(repeating: nil, count: MetalRenderer.maxFramesInFlight)
    var meshExportBuffer: MTLBuffer?

    /// Parallel rings + export buffers for the tiled light grid: the frame's whole
    /// light set (`OllinLight`) and the per-tile index lists the cull kernel writes.
    /// Allocated only once a frame carries more than `OLLIN_MAX_LIGHTS`, so an
    /// ordinary 3D frame pays nothing for them. `lightGridStandIn` is the never-read
    /// one-element buffer the fragments' declared arguments take otherwise.
    /// Keyed by ring slot *and* light set (`MetalRenderer.gridKey`): two sets past
    /// the inline count are two culls, and an in-flight frame may still be reading
    /// either, so they never share a buffer.
    var lightBuffers: [Int: MTLBuffer] = [:]
    var lightTileBuffers: [Int: MTLBuffer] = [:]
    var lightGridStandIn: MTLBuffer?

    /// The tiled light grids this frame resolved, by light set (empty on the inline
    /// path), filled by `encodeLightCull` at the top of the frame and read by every
    /// lit pass that binds one. Frame state, like the resolved IBL: one cull per set
    /// that needs one, and every pass of that size shades against the same lists.
    var currentLightGrids: [Int: LightGrid] = [:]
    /// The camera this frame's light grids were culled over (the frame's). A
    /// pass looking through another one never reads them.
    var currentLightGridCamera: Camera3D?

    /// The frame's own set's grid, which is what every reader outside the per-batch bind
    /// means by "the frame's grid".
    var currentLightGrid: LightGrid? { currentLightGrids[0] }

    /// Parallel rings + export buffers for instanced mesh draws: the local-space
    /// base-mesh vertices (`OllinMeshVertex`) and the per-copy placements
    /// (`OllinMeshInstance`), advanced with `frameIndex` like the others.
    var instancedMeshBuffers: [MTLBuffer?] = Array(repeating: nil, count: MetalRenderer.maxFramesInFlight)
    var instancedMeshExportBuffer: MTLBuffer?
    var meshInstanceBuffers: [MTLBuffer?] = Array(repeating: nil, count: MetalRenderer.maxFramesInFlight)
    var meshInstanceExportBuffer: MTLBuffer?

    /// Depth-stencil states for the 3D path, built once. 3D geometry z-tests
    /// (as near or nearer, `CameraDepth`) and writes depth; 2D batches in a 3D pass
    /// leave depth alone (always-pass, no write) so they composite over in draw order.
    lazy var depthTestState: MTLDepthStencilState? = {
        let d = MTLDepthStencilDescriptor()
        d.depthCompareFunction = CameraDepth.asNearOrNearer
        d.isDepthWriteEnabled = true
        return device.makeDepthStencilState(descriptor: d)
    }()
    /// The same test for a shadow map, whose depth is a light's and runs the other
    /// way: 0 at the light, 1 at the end of its reach.
    lazy var shadowDepthTestState: MTLDepthStencilState? = {
        let d = MTLDepthStencilDescriptor()
        d.depthCompareFunction = .lessEqual
        d.isDepthWriteEnabled = true
        return device.makeDepthStencilState(descriptor: d)
    }()
    lazy var noDepthState: MTLDepthStencilState? = {
        let d = MTLDepthStencilDescriptor()
        d.depthCompareFunction = .always
        d.isDepthWriteEnabled = false
        return device.makeDepthStencilState(descriptor: d)
    }()
    // The ground-grid overlay: z-tests (so scene meshes occlude it) but does *not* write
    // depth, so its transparent gaps (and the plane itself) occlude nothing.
    lazy var depthTestNoWriteState: MTLDepthStencilState? = {
        let d = MTLDepthStencilDescriptor()
        d.depthCompareFunction = CameraDepth.asNearOrNearer
        d.isDepthWriteEnabled = false
        return device.makeDepthStencilState(descriptor: d)
    }()

    /// Depth-stencil states for the stencil-clipping path (`withClip`), built on first
    /// use. The three content depth configs above each gain a variant that stencil-tests
    /// `equal` against the batch's clip level (the reference value set per batch); the
    /// two clip-write ops raise (`push`: increment where the enclosing level passes) and
    /// lower (`pop`: decrement the popped level) the stencil without touching depth.
    /// Only a stencil-carrying pass ever sets one, so the no-clip paths never look here.
    struct ClipStateKey: Hashable {
        enum Depth { case always, test, testNoWrite }
        /// `equal`/`push`/`pop` are the clip levels. `coat` is a stroke medium's
        /// one coat: the sample must sit at the clip level with the top bit clear,
        /// and the first triangle of the stroke to reach it sets that bit, so the
        /// stroke's later triangles over the same sample are rejected.
        /// `coatClear` lowers the bit again under the same triangles, so the next
        /// stroke starts clear and the clip levels below are never touched.
        enum Stencil { case equal, push, pop, coat, coatClear }
        var depth: Depth
        var stencil: Stencil
    }
    private var clipDepthStencilStates: [ClipStateKey: MTLDepthStencilState] = [:]
    func clipDepthStencilState(_ key: ClipStateKey) -> MTLDepthStencilState? {
        if let cached = clipDepthStencilStates[key] { return cached }
        let d = MTLDepthStencilDescriptor()
        switch key.depth {
        case .always:
            d.depthCompareFunction = .always
            d.isDepthWriteEnabled = false
        case .test:
            d.depthCompareFunction = CameraDepth.asNearOrNearer
            d.isDepthWriteEnabled = true
        case .testNoWrite:
            d.depthCompareFunction = CameraDepth.asNearOrNearer
            d.isDepthWriteEnabled = false
        }
        let s = MTLStencilDescriptor()
        s.stencilCompareFunction = .equal
        switch key.stencil {
        case .equal: s.depthStencilPassOperation = .keep
        case .push:  s.depthStencilPassOperation = .incrementClamp
        case .pop:   s.depthStencilPassOperation = .decrementClamp
        case .coat:
            s.depthStencilPassOperation = .invert
            s.writeMask = MetalRenderer.coatStencilBit
        case .coatClear:
            s.stencilCompareFunction = .always
            s.depthStencilPassOperation = .zero
            s.depthFailureOperation = .zero
            s.writeMask = MetalRenderer.coatStencilBit
        }
        d.frontFaceStencil = s
        d.backFaceStencil = s
        let made = device.makeDepthStencilState(descriptor: d)
        clipDepthStencilStates[key] = made
        return made
    }

    /// The pipeline a stroke medium's run draws through: the pass's key for its
    /// fringe batch (blend, depth, stencil, color format, sample count) with the
    /// ribbon's vertex stage and the medium fragment.
    static func mediumKey(_ key: PipelineKey) -> PipelineKey {
        var k = key
        k.vertex = "ollin_ribbon_vertex"
        k.fragment = "ollin_medium_fragment"
        return k
    }

    /// The pipeline a fill medium's run draws through: the pass's key for its
    /// triangle batch with the fill medium's vertex stage and fragment.
    static func fillMediumKey(_ key: PipelineKey) -> PipelineKey {
        var k = key
        k.vertex = "ollin_fill_medium_vertex"
        k.fragment = "ollin_fill_medium_fragment"
        return k
    }

    /// The stencil bit a stroke medium's coat claims (see `ClipStateKey.Stencil.coat`).
    /// Clip levels count up from 0 in the bits below it and never reach it.
    static let coatStencilBit: UInt32 = 0x80

    /// Cached MSAA stencil attachments for clipping passes, one per size and storage
    /// (see `clipStencilTexture`). Cleared by every pass and never stored, so reuse
    /// across passes and frames is safe.
    var clipStencilTextures: [MTLTexture] = []

    /// Shadow mapping (opt-in via `castShadows()`). The depth pass from the casting
    /// light renders into `shadowMap` — a square `.private` depth texture sampled in
    /// the lit mesh fragment. `shadowMapResolution` must match `Drawer`'s (which uses
    /// it to size the normal-offset bias in world units). `dummyShadowMap` is a 1×1
    /// depth texture bound when shadows are off, so the mesh fragment's declared
    /// `depth2d` argument is always satisfied without a separate pipeline variant.
    /// `shadowSampler` is a comparison sampler (lessEqual) for hardware PCF.
    static let shadowMapResolution = 2048
    var shadowMap: MTLTexture?
    var dummyShadowMap: MTLTexture?
    var dummyDepth: MTLTexture?
    /// The omnidirectional (point) shadow maps: a **cube array** rendered by the layered
    /// six-face pass and sampled by direction, one cube per point caster in the frame (a
    /// point light casts from any slot). Per-face resolution; allocated lazily on the
    /// first point-casting frame and re-made wider when a frame wants more cubes.
    /// `dummyPointShadowMap` is a 1x1 single-cube array bound when no point caster is
    /// active, so the fragment's declared `texturecube_array` is always satisfied.
    static let pointShadowMapResolution = Int(OLLIN_POINT_SHADOW_RESOLUTION)
    var pointShadowMap: MTLTexture?
    var dummyPointShadowMap: MTLTexture?
    /// The far plane the cube pass fitted to the frame's geometry, per casting light
    /// (keyed by its index in the packed light array), carried from that pass to the
    /// lighting the fragment reads (the packing's own guess is the camera's framing
    /// radius, which the light does not respect). Empty whenever no cube was rendered,
    /// which is every frame on a device that traces its point casters.
    var pointShadowFars: [Int32: Float] = [:]
    /// Whether this device can trace rays from the render stages. When true, a point
    /// caster is shadowed by *ray tracing* (an exact visibility ray against a per-frame
    /// acceleration structure built from the shadow casters) instead of the mid-point
    /// cube — no depth compare, so no acne/peter-pan/teeth tradeoff. The `Shader3D.metal`
    /// mesh fragments are compiled with `OLLIN_RT_SHADOWS` set from this, and the cube
    /// path stays the byte-identical fallback on devices without it.
    let rayTracedShadows: Bool
    /// Whether render-stage ray tracing is available *and* wanted. `OLLIN_NO_RAY_TRACING=1`
    /// in the environment answers false on a device that can trace, which is the only way
    /// to exercise the rasterized fallbacks (chiefly the point caster's mid-point cube) on
    /// a machine that always traces instead. Read in the two places that decide the render
    /// path: this initializer, and the shader compile that sets `OLLIN_RT_SHADOWS`.
    static func rayTracingAvailable(on device: MTLDevice) -> Bool {
        if ProcessInfo.processInfo.environment["OLLIN_NO_RAY_TRACING"] == "1" { return false }
        return device.supportsRaytracing && device.supportsRaytracingFromRender
    }
    /// Whether a point or area caster is shadowed by tracing on this renderer:
    /// the device traces from the render stages and nothing has switched traced
    /// shadows off. `OLLIN_NO_TRACED_SHADOWS=1` in the environment answers false
    /// on a device that traces, and each such caster then casts through its
    /// rasterized map, the way a device without ray tracing draws it, while
    /// reflections, global illumination, caustics, and the traced export go on
    /// tracing. It is the switch for a machine whose GPU cannot be trusted with
    /// traced shadows. Read once, in this initializer, like the device check;
    /// a variable only so a test can turn it off on a renderer of its own.
    var tracesShadows: Bool
    static func tracedShadowsWanted() -> Bool {
        ProcessInfo.processInfo.environment["OLLIN_NO_TRACED_SHADOWS"] != "1"
    }
    /// Whether the window's own frames carry the canvas's coverage as their
    /// alpha: true for a run whose window is see-through (a sketch over the
    /// desktop), where what the canvas left clear is whatever is behind the
    /// window. False everywhere else, where the window's present is opaque and
    /// byte-identical.
    var windowKeepsAlpha = false

    /// How the window's present writes alpha this frame: premultiplied, the form
    /// the system composites a layer in, when the window is see-through and the
    /// canvas's background is; opaque otherwise.
    func windowAlpha(for drawer: Drawer) -> PresentAlpha {
        windowKeepsAlpha && drawer.hasTransparentBackground ? .premultiplied : .opaque
    }

    /// Whether a pass with nothing to trace against draws its lit kinds through
    /// the pipelines built without the traced paths (`PipelineKey.untraced`).
    /// Always true in a run; a variable only so a test can draw one scene through
    /// both variants on a renderer of its own and compare them.
    var usesUntracedPipelines = true
    /// Whether this GPU multisamples a single-precision float layer. Every
    /// Apple GPU blends `rgba32Float`; multisampling it and resolving it is the
    /// newer ones' (the device's own `supports32BitMSAA`). An accumulator that
    /// asked for a single-precision pass gets one where this is true and the
    /// half-float pass where it is not. Read once, in the initializer; a
    /// variable only so a test can turn it off on a renderer of its own.
    var multisamplesSinglePrecision: Bool
    /// How many frames in this process cast a shadow through a map that this
    /// device would have traced, because traced shadows are switched off. A
    /// drive that needs the traced picture reads it around a render to learn
    /// that the frame it got is the other one (`OllinApp.tracedShadowFallbacks`).
    static var tracedShadowFallbacks: Int { shadowFallbackTally.withLock { $0 } }
    private static let shadowFallbackTally = OSAllocatedUnfairLock(initialState: 0)
    /// Count one such frame, and say what is happening the first time.
    static func noteTracedShadowFallback() {
        let first = shadowFallbackTally.withLock { count -> Bool in
            count += 1
            return count == 1
        }
        if first {
            FileHandle.standardError.write(Data(("Ollin: traced shadows are switched off "
                + "(OLLIN_NO_TRACED_SHADOWS), so a point or area light casts through its "
                + "shadow map, as it does on a GPU that cannot trace\n").utf8))
        }
    }
    /// Whether this device can actually be *driven* through a mesh pipeline: the
    /// strand fields' gate, and the only thing standing between a virtual machine
    /// and a killed process.
    ///
    /// `metal3` is the family the mesh stages require, and it is the only signal
    /// here that tells the truth. A paravirtualized GPU (what a virtual machine
    /// hands through, and what a hosted runner has) reports it false and then
    /// accepts everything built on it anyway: it compiles the `[[object]]` and
    /// `[[mesh]]` stages, builds an `MTLMeshRenderPipelineDescriptor` without
    /// complaint, and its encoder answers `respondsToSelector:` with true for
    /// every one of the calls below. The first one made then raises
    /// `unrecognized selector`, which is an Objective-C exception rather than an
    /// error Swift can catch, so the process dies where a missing feature should
    /// merely have drawn nothing.
    ///
    /// Measured on the hosted runner, 2026-09-01: `Apple Paravirtual device`,
    /// `apple5` and `mac2` true, `apple6` through `apple9` and `metal3` false,
    /// the pipeline built, all four selectors answered true, and
    /// `setObjectBytes` exited 134. So neither building the pipeline nor asking
    /// the encoder can stand in for the family, and both were tried.
    nonisolated static func meshShadersAvailable(on device: MTLDevice) -> Bool {
        if ProcessInfo.processInfo.environment["OLLIN_NO_MESH_SHADERS"] == "1" { return false }
        return device.supportsFamily(.metal3)
    }
    /// Whether the strand fields' mesh pipeline can be driven on this device
    /// (`meshShadersAvailable(on:)`, resolved once at init).
    let hasMeshShaders: Bool
    /// Whether the GPU has *dedicated* ray-tracing units (the A17/M3 generation and later,
    /// `MTLGPUFamily.apple9`+). The M1/M2 trace in software, ~5-10× slower, so the hardware-
    /// relative `Quality` tiers map to a higher ray count here than on a software-RT GPU.
    let hasHardwareRayTracing: Bool
    /// The per-frame acceleration structure (rebuilt each point-RT-shadow frame from the
    /// shadow-caster triangles) and its scratch buffer, both grown in place as the scene
    /// size demands. `dummyShadowAccel` is a 1-triangle structure bound to the lit mesh
    /// fragment whenever no RT point shadow is active this frame, so its declared
    /// `instance_acceleration_structure` argument is always satisfied (the fragment only
    /// traces it when `shadowKind == 2`).
    var shadowAccel: MTLAccelerationStructure?
    var shadowAccelScratch: MTLBuffer?
    var shadowAccelCapacity = 0
    var dummyShadowAccel: MTLAccelerationStructure?
    /// The traced scene is an *instance* structure over the structures above: one
    /// instance for every mesh drawn on its own (`shadowAccel`, its vertices already
    /// placed) and one per copy of an instanced draw, each referring to its base
    /// mesh's own structure (`rtCopyAccels`, one per instanced batch) and carrying
    /// that copy's matrix. That is what puts a copy in a mirror, in a traced shadow,
    /// and in the bounce light, all of which see one structure. Same grow-in-place
    /// rule as the scene structure, and the descriptors use the per-frame ring
    /// because the build reads them on the GPU.
    var rtCopyAccels: [MTLAccelerationStructure] = []
    var rtCopyAccelCapacities: [Int] = []
    var rtInstanceAccel: MTLAccelerationStructure?
    var rtInstanceAccelCapacity = 0
    var rtInstanceDescriptorBuffers: [MTLBuffer?] = Array(repeating: nil, count: MetalRenderer.maxFramesInFlight)
    var dummyInstanceAccel: MTLAccelerationStructure?
    /// The structures the traced scene's instance structure is built over. An instance
    /// structure reaches them indirectly, so an encoder that binds the top one has to
    /// mark these resident itself, which `useTracedScene` does at every bind site.
    var rtReferencedAccels: [MTLAccelerationStructure] = []
    /// The pictures this frame's traced scene names in its finish records, made
    /// resident wherever the scene is bound (`useTracedScene`).
    var rtMapTextures: [MTLTexture] = []
    /// A layer's picture a traced geometry carries: the finish record that names it,
    /// filled in once the layer is drawn (`tracedPictureTable`), and the gate to raise.
    struct PendingTracedPicture {
        var record: Int
        var image: Image
        var gate: Float
    }
    /// The layer pictures this frame's traced scene names, with the table and the
    /// word its finish records start at.
    struct PendingTracedPictures {
        var table: MTLBuffer
        var finishBase: Int
        var entries: [PendingTracedPicture]
    }
    var rtPendingPictures: PendingTracedPictures?
    /// The main passes' copies of the hit table with layer pictures filled in, and
    /// the records staged for them, one of each per frame in flight.
    var tracedPictureTables: [MTLBuffer?] = Array(repeating: nil, count: MetalRenderer.maxFramesInFlight)
    var tracedPictureStages: [MTLBuffer?] = Array(repeating: nil, count: MetalRenderer.maxFramesInFlight)
    /// The base-vertex value that marks the plain-mesh instance in the hit-lookup
    /// table: it reads the per-geometry table instead of carrying one vertex of its
    /// own. Mirrors `OLLIN_RT_PLAIN_MESH` in the shader library.
    static let rtPlainMesh: UInt32 = 0xFFFF_FFFF
    /// Ray-traced reflections: per-geometry base-vertex offsets (one `UInt32` per coalesced
    /// caster geometry in `shadowAccel`) so a reflection hit's `(geometryId, primitiveId)`
    /// resolves to a vertex in the flat mesh buffer. Filled CPU-side in `buildShadowAccel`,
    /// so it uses the same per-frame ring as every other CPU-written buffer: an in-flight
    /// frame may still be tracing with the previous offsets while the next frame encodes.
    /// `dummyGeoOffsets` is the 1-element stand-in bound when reflections are off, so the
    /// RT-compiled mesh fragment's declared offsets argument is always satisfied.
    var meshGeoOffsetBuffers: [MTLBuffer?] = Array(repeating: nil, count: MetalRenderer.maxFramesInFlight)
    var dummyGeoOffsets: MTLBuffer?
    /// Per-geometry caustic materials (`OllinCausticGeo`, parallel to the offsets):
    /// what the photon trace needs at a hit that the baked vertex slots don't carry
    /// (transmission, index of refraction, the interior attenuation). CPU-filled at
    /// accel-build time, so it uses the same per-frame ring as the offsets.
    var causticGeoMatBuffers: [MTLBuffer?] = Array(repeating: nil, count: MetalRenderer.maxFramesInFlight)
    /// The probe trace's per-slot materials (`OllinGIGeo`), one buffer per in-flight
    /// frame like the caustic table beside it.
    var giGeoMatBuffers: [MTLBuffer?] = Array(repeating: nil, count: MetalRenderer.maxFramesInFlight)
    /// Per-geometry full batch finishes (`OllinMaterial`, parallel to the offsets) for
    /// the offline path-traced export: the accel build breaks its coalesced runs where
    /// the finish changes while path tracing, so a hit resolves its whole material.
    /// Same per-frame ring rule as the offsets and the caustic materials.
    var ptGeoMatBuffers: [MTLBuffer?] = Array(repeating: nil, count: MetalRenderer.maxFramesInFlight)
    /// The offline path-traced export settings, set only by the headless export
    /// drivers (`--path-traced`); nil live and everywhere else, which is what keeps
    /// the raster pipeline byte-identical whenever the mode is off.
    var pathTracing: PathTracing?
    /// The instanced and field batches this frame's traced scene took, by index into
    /// the drawer's batch list. Filled by the path-traced build, read by the geometry
    /// pass: a batch in the set is already in the traced layer and skips its raster
    /// draw, while one that fell out (an over-budget field, a matcap prop) rasters
    /// instead, depth-tested against the traced depth. Empty whenever the mode is
    /// off, so nothing outside the export ever consults it.
    var pathTracedCopyBatches: Set<Int> = []
    /// Whether the trace prints its rewriting progress line. The still export leaves
    /// it on (a minutes-long render should say where it is); the sequence and video
    /// drivers turn it off and keep their own per-frame line instead.
    var pathTraceReportsProgress = true
    /// What the last frame's trace reported about itself (its settings, the minimum
    /// it resolved, the mean count its pixels reached under adaptive sampling), for
    /// the export's recipe. Reset at the top of every frame's pass, so a frame that
    /// was not traced (the mode off, no traceable scene, a GPU that cannot) reads nil.
    var lastPathTraceReport: PathTraceReport?
    /// What a reusing traced sequence (`PathTracing.reusedFrames`) carries from one
    /// frame to the next: the previous frame's blended sums and, per pixel, the
    /// count it held and its primary view depth. nil before the first traced frame
    /// of a run, whenever the mode is off, and after a frame at another size or for
    /// another drawer, so a run never reads a history that is not its own.
    var pathTraceHistory: PathTraceHistory?
    /// Export-only spatial supersampling: the frame is drawn `renderScale` times
    /// across the canvas, then averaged back down to canvas size in linear light,
    /// ahead of the tone map. 1 (the default, and always the live window) renders
    /// exactly as before. `--render-scale` sets it through `OllinApp.exportRenderScale`.
    var renderScale = 1
    /// Set while a linear-light export runs (`--export-exr`): the frame keeps the
    /// float canvas the present pass is about to read, and the scene's own depth
    /// beside it, in `lastLinearFrame`. Off otherwise, so no other export pays for
    /// the copy.
    var capturesLinearFrame = false
    /// The frame kept by the last render under `capturesLinearFrame`.
    var lastLinearFrame: LinearFrame?
    /// One moment of an export's subframe average (`--subframes`), set by the
    /// drive around each moment's render. The moment's linear frame (after the
    /// overlay, before the tone map) is folded into a running mean, and only the
    /// last moment presents that mean and reads it back; a moment before the
    /// last leaves its read-back buffer unwritten, so the drive keeps the last
    /// moment's alone. The canvas motion blur stands down while it is set, since
    /// the moments are the blur. nil (the default, and always the live window)
    /// renders each frame once, as before.
    var subframe: Subframe?
    /// Where a moment sits in its frame's subframe average.
    struct Subframe: Equatable {
        let index: Int
        let count: Int
        var isLast: Bool { index == count - 1 }
    }
    /// The running subframe mean, in single precision so many half-float
    /// moments add without losing their low bits, ping-ponged because a pass
    /// cannot read the texture it writes.
    var subframeMean: (front: MTLTexture, back: MTLTexture)?
    /// Whether the clamp notice was printed, so a sequence says it once, not per frame.
    private var reportedRenderScaleClamp = false
    /// The same, for the notice that a piling canvas does not take the supersample.
    private var reportedAccumulationScale = false
    /// The ceiling on the supersample. 4x is already 16x the fragment work.
    static let maxRenderScale = 4
    /// The widest a Metal 2D texture can be on the supported devices.
    static let maxTextureSide = 16384

    /// How much of the asked-for `renderScale` a frame of this size can take: at
    /// most `maxRenderScale`, and never wider than a texture can be. A reduction
    /// is said out loud once, never silently.
    func supersampleScale(width: Int, height: Int) -> Int {
        let asked = max(1, renderScale)
        guard asked > 1 else { return 1 }
        var scale = min(asked, MetalRenderer.maxRenderScale)
        while scale > 1, max(width, height) * scale > MetalRenderer.maxTextureSide { scale -= 1 }
        if scale < asked, !reportedRenderScaleClamp {
            reportedRenderScaleClamp = true
            print("Ollin: a render scale of \(asked)x is more than this canvas can take; rendering at \(scale)x.")
        }
        return scale
    }
    /// The environment-sampling tables (luminance CDFs + solid-angle pdf grid) the
    /// path-traced export builds per equirect, cached by texture identity so a
    /// sequence export builds them once. Each entry holds its texture as well, so
    /// the identity cannot be handed to another texture while the tables built
    /// from this one are kept; and the cache is bounded, because an environment
    /// that changes every frame (a live feed) makes a new texture every frame.
    var ptEnvTableCache: [ObjectIdentifier: (texture: MTLTexture, tables: MTLBuffer,
                                              filtered: MTLTexture?)] = [:]
    /// The most environments `ptEnvTableCache` keeps tables for at once.
    static let maxEnvironmentTables = 4
    lazy var shadowSampler: MTLSamplerState? = {
        let d = MTLSamplerDescriptor()
        d.minFilter = .linear
        d.magFilter = .linear
        d.sAddressMode = .clampToEdge
        d.tAddressMode = .clampToEdge
        d.compareFunction = .lessEqual
        return device.makeSamplerState(descriptor: d)
    }()
    /// A plain (non-comparison) sampler for the point-shadow cube, which stores linear
    /// distance and is read with `.sample()` rather than `.sample_compare()`. Nearest
    /// (a `depth32Float` cube isn't linearly filterable); the manual PCF taps soften it.
    lazy var shadowCubeSampler: MTLSamplerState? = {
        let d = MTLSamplerDescriptor()
        d.minFilter = .nearest
        d.magFilter = .nearest
        d.sAddressMode = .clampToEdge
        d.tAddressMode = .clampToEdge
        return device.makeSamplerState(descriptor: d)
    }()

    /// The on-screen geometry targets: this frame's geometry composites into a
    /// linear-float MSAA target (`mainMSAA`), resolves into a single-sample float
    /// texture (`mainResolve`), and the present pass then tone-maps that into the
    /// drawable. The MSAA target is memoryless: it lives only in tile memory, since
    /// the frame clears each time and the samples aren't needed after the resolve.
    /// A frame too heavy to bin whole takes a private one (`attachmentStorage`).
    /// Reused across frames; rebuilt on a size or storage change.
    private var mainMSAA: MTLTexture?
    private var mainResolve: MTLTexture?
    private var mainSize = (width: 0, height: 0)

    /// The depth target for the live 3D path, paired with `mainMSAA` (same size +
    /// sample count). Allocated lazily only when a 3D camera is active — a 2D
    /// sketch never makes one. Memoryless: depth lives only in tile memory.
    private var mainDepth: MTLTexture?

    /// The half-resolution color + depth targets for the `.performance` raymarch tier: the
    /// field is sphere-traced into these at half the drawable size, then a fullscreen pass
    /// upsamples + composites them at full res (writing depth so meshes still occlude it).
    /// Both are sampleable single-sample textures, cached and rebuilt only on a size change.
    var halfResColor: MTLTexture?
    var halfResDepth: MTLTexture?
    var halfResSize = (width: 0, height: 0)

    /// The half-resolution point/RT field-cast shadow target (the live RenderQuality path): the
    /// receiver meshes are re-rendered into it (depth-tested) with only their field-shadow factor,
    /// and the full-res mesh pass samples it instead of marching per pixel. `color` is single-
    /// channel-by-convention (R holds the factor); `depth` keeps the front surface's factor.
    var halfResFieldShadow: MTLTexture?
    var halfResFieldShadowDepth: MTLTexture?
    var halfResFieldShadowSize = (width: 0, height: 0)

    /// The contact-shadow pre-pass targets (`contactShadows()`): the frame's solid canvas
    /// meshes re-rendered depth-only from the camera, then the fullscreen march writes the
    /// per-pixel visibility toward the caster into `mask` (R holds the factor, 1 = lit),
    /// which the mesh fragments sample by screen position. Cached by size, rewritten whole
    /// each frame the feature is on.
    var contactShadowMaskTex: MTLTexture?
    var contactShadowDepthTex: MTLTexture?
    var contactShadowSize = (width: 0, height: 0)

    /// The scene-behind pre-pass targets (`sceneThroughGlass()`): the whole frame drawn
    /// once more with every transmissive run left out, into the same MSAA color format
    /// and depth the main pass uses, resolving into a *mipmapped* texture the glass reads
    /// (the mip chain is the roughness blur, so a frosted body softens the scene the way
    /// it softens the environment). Cached by size, rewritten whole each frame the
    /// feature is on. `.private`, so nothing round-trips to the CPU.
    ///
    /// Beside them, the lens walk's skip table (`sceneBehindBoundsTex`,
    /// `ollin_scene_depth_bounds`): for each block of the resolved depth's pixels a
    /// plane nothing in it is nearer than and its farthest depth, with the same for
    /// each region of blocks in the rows under those. Two small passes fill it
    /// after the pre-pass (the blocks from the pixels into `sceneBehindBlocksTex`,
    /// the table from the blocks), and a solid body's walk reads it to pass over
    /// the stretches of its ray that meet nothing.
    ///
    /// And how far each pixel's own surface runs on in depth (`sceneBehindSpanTex`,
    /// `ollin_scene_depth_spans`), measured from the pre-pass's depth samples before
    /// they are resolved to one a pixel. In a frame with a solid body in it the
    /// multisample depth is kept for that one pass to read, `.private` whatever the
    /// color attachment is; a frame of thin walls alone, which never walk, keeps
    /// nothing and runs none of the three passes.
    var sceneBehindMSAATex: MTLTexture?
    var sceneBehindDepthTex: MTLTexture?
    var sceneBehindDepthResolveTex: MTLTexture?
    var sceneBehindResolveTex: MTLTexture?
    var sceneBehindBlocksTex: MTLTexture?
    var sceneBehindBoundsTex: MTLTexture?
    var sceneBehindSpanTex: MTLTexture?
    var sceneBehindSize = (width: 0, height: 0)

    /// The wet-ground pre-pass targets (`encodeStrokeGroundPass`): the frame drawn
    /// once more without its wet strokes, resolved for the wet stroke media to read.
    /// Cached by size, rewritten whole each frame a wet stroke is drawn.
    var strokeGroundMSAATex: MTLTexture?
    var strokeGroundDepthTex: MTLTexture?
    var strokeGroundResolveTex: MTLTexture?
    var strokeGroundSize = (width: 0, height: 0)

    /// The hidden layer of the canvas depth of field (`encodeHiddenLayerPass`): the
    /// 3D scene drawn once more keeping only what lies behind the first layer, into
    /// the main pass's MSAA color format and depth, both resolved for the gather to
    /// read. Cached by size, rewritten whole each frame a near-field blur is on
    /// screen. `.private`, so nothing round-trips to the CPU.
    var hiddenLayerMSAATex: MTLTexture?
    var hiddenLayerDepthTex: MTLTexture?
    var hiddenLayerDepthResolveTex: MTLTexture?
    var hiddenLayerResolveTex: MTLTexture?
    var hiddenLayerSize = (width: 0, height: 0)
    /// Whether the last frame drew the hidden layer, and the pixels it drew (the
    /// scissor the near field's bounds gave it); what the tests read.
    var hiddenLayerDrawnLastFrame = false
    var hiddenLayerExtentLastFrame = MTLScissorRect(x: 0, y: 0, width: 0, height: 0)

    /// The overlay pass's targets (`applyOverlay`): the multisample color and
    /// depth at the finished frame's size and format, kept across frames like the
    /// hidden layer's. Whether the last frame drew the pass is what the tests read.
    var overlayMSAATex: MTLTexture?
    var overlayDepthTex: MTLTexture?
    var overlaySize = (width: 0, height: 0)
    var overlayFormat: MTLPixelFormat = .invalid
    var overlayDrawnLastFrame = false

    /// How far into the frame the scene-behind read fades out, in uv. A screen-space
    /// lookup knows only what the camera drew, so rather than smearing the border pixel
    /// across a body's edge, the sample eases back into the refracted environment across
    /// this band. Two percent of the frame is wide enough to read as a soft handover and
    /// narrow enough to leave the middle of a picture untouched.
    var sceneBehindEdgeFade: Float { 0.02 }

    /// Per-frame-ring pools of effects-layer textures, reused across frames so a
    /// sketch that uses render targets every frame allocates them once. Keyed by the
    /// ring slot (`frameIndex`) so a texture is never reused while an in-flight frame
    /// still reads it: the same discipline as the vertex-buffer ring. `*Next` is the
    /// per-frame acquisition cursor, reset at the start of the effects graph.
    var targetTexPool: [[(msaa: MTLTexture, resolve: MTLTexture, w: Int, h: Int, format: MTLPixelFormat)]] =
        Array(repeating: [], count: MetalRenderer.maxFramesInFlight)
    var filterTexPool: [[(tex: MTLTexture, w: Int, h: Int, format: MTLPixelFormat)]] =
        Array(repeating: [], count: MetalRenderer.maxFramesInFlight)
    /// The `rg32Float` pair a measured distance field ping-pongs through, pooled on the
    /// same ring discipline (a flood writes them every pass, so sharing one across frames
    /// in flight would tear the field).
    var fieldTexPool: [[(tex: MTLTexture, w: Int, h: Int)]] =
        Array(repeating: [], count: MetalRenderer.maxFramesInFlight)
    /// The `rgba32Float` pair a summed-area table scans through, pooled on the same ring
    /// discipline. Wide because the table holds sums rather than colors: a canvas of ones
    /// adds up past a million, and a half float cannot count that far in whole numbers.
    var satTexPool: [[(tex: MTLTexture, w: Int, h: Int)]] =
        Array(repeating: [], count: MetalRenderer.maxFramesInFlight)
    /// Depth attachments for a render target that holds a 3D scene: an MSAA depth
    /// buffer (in the pass's storage, `attachmentStorage`) that resolves into a single-sample sampleable
    /// `depth32Float`, the `depth` layer reads from. Pooled like the color targets,
    /// but only a depth-carrying target ever pulls from it, so 2D targets cost nothing.
    var targetDepthPool: [[(msaa: MTLTexture, resolve: MTLTexture, w: Int, h: Int)]] =
        Array(repeating: [], count: MetalRenderer.maxFramesInFlight)
    var targetTexNext = 0
    var filterTexNext = 0
    /// The slots of this frame's filter pool handed back before the frame ended
    /// (`releaseFilterTexture`), taken again ahead of a new one.
    var filterTexFree: [Int] = []
    /// The depth of field's sprite slots (`OllinLensSprite`, one per block of the
    /// picture a lens pass blurs), one buffer per ring slot like the filter
    /// textures, so a frame in flight never reads a list the next frame is writing.
    /// Two lens passes in one frame share it: each pass's collect and its draw are
    /// encoded before the next pass's collect, and the GPU runs them in that order.
    var lensSpritePool: [(buffer: MTLBuffer, slots: Int)?] = Array(repeating: nil, count: MetalRenderer.maxFramesInFlight)
    /// Whether a lens pass (the canvas depth of field, the `.defocus` layer op)
    /// draws its small bright sources as discs of their own; off, every source
    /// gathers. A test's A/B switch, on everywhere else.
    var lensSpritesEnabled = true
    /// The last lens pass's sprite list and its block grid, for a test to read back
    /// (a headless list is shared storage for that; a live one is private).
    var lastLensSprites: (list: MTLBuffer, slots: Int, blocksW: Int)?
    /// The format a filter or combine op's passes acquire their textures in while
    /// it runs: its output layer's (`RenderTarget.precision`, which follows the
    /// layer it reads), nil for the shared linear format. Set only around each op
    /// in the filter list and around the filters over a kept canvas, which follow
    /// the pile's, so an ordinary frame filter or a simulation step never sees it.
    var filterChainFormat: MTLPixelFormat?
    var fieldTexNext = 0
    var satTexNext = 0
    var targetDepthNext = 0

    /// One `Feedback` layer's persistent ping-pong pair: two single-sample
    /// linear-float resolve textures. Each frame the block renders into the *back*
    /// (`flipped ? a : b`) while the sketch reads the *front* (`flipped ? b : a`),
    /// then `flipped` toggles so the back becomes next frame's front. `owner` is held
    /// weakly so the slot is pruned once the sketch releases its `Feedback` (a live
    /// reload, or a layer no longer used) and to catch an address reused by a new
    /// layer.
    final class FeedbackSlot {
        let a: MTLTexture, b: MTLTexture
        let w: Int, h: Int
        /// The pair's pixel format (`LayerPrecision`): a layer remade at another
        /// precision reallocates rather than reading a mismatched pair.
        let format: MTLPixelFormat
        var flipped = false
        /// Frames this slot has been stepped, handed to the step passes as a seed
        /// so a per-pass hash (the falling sand's friction coin) is fresh each
        /// frame rather than fixed to a place. The renderer's own frame index
        /// cycles with the in-flight ring, so it cannot serve.
        var age = 0
        /// The stateful encode (`statefulEncodeSerial`) that last drew a feedback
        /// layer's block into this pair, so a second encode of the same frame
        /// knows the pair has already flipped for it.
        var writtenIn = -1
        weak var owner: AnyObject?
        init(a: MTLTexture, b: MTLTexture, w: Int, h: Int, format: MTLPixelFormat, owner: AnyObject) {
            self.a = a; self.b = b; self.w = w; self.h = h; self.format = format; self.owner = owner
        }
    }

    /// One `Accumulator`'s persistent state: the running sum in single-precision
    /// float (a value that only ever grows wants every bit half float would drop),
    /// and the mean the sketch reads, rewritten from the sum every frame a pass is
    /// added. Both are written by a compute pass in place (each thread its own
    /// texel), so there is no pair to flip; Metal's hazard tracking orders one
    /// frame's write after the previous frame's read. `owner` is weak so the slot
    /// is pruned once the sketch releases its `Accumulator`.
    final class AccumulatorSlot {
        let sum: MTLTexture, mean: MTLTexture
        let w: Int, h: Int
        weak var owner: AnyObject?
        init(sum: MTLTexture, mean: MTLTexture, w: Int, h: Int, owner: AnyObject) {
            self.sum = sum; self.mean = mean; self.w = w; self.h = h; self.owner = owner
        }
    }
    /// Persistent accumulator storage, kept across frames like `feedbackSlots`
    /// and pruned the same way.
    var accumulatorSlots: [ObjectIdentifier: AccumulatorSlot] = [:]

    /// The accumulate pass: add this frame's pass into the running sum (or replace
    /// it, after a reset) and write the mean beside it. `params.x` is one over the
    /// passes so far, `params.y` is 1 to replace.
    static let accumulateKernel = ComputeKernel(entry: "ollin_accumulate", """
        kernel void ollin_accumulate(texture2d<float, access::read> frame [[texture(0)]],
                                     texture2d<float, access::read_write> sum [[texture(1)]],
                                     texture2d<float, access::write> mean [[texture(2)]],
                                     constant float4 &params [[buffer(0)]],
                                     uint2 gid [[thread_position_in_grid]]) {
            if (gid.x >= sum.get_width() || gid.y >= sum.get_height()) { return; }
            float4 pass = frame.read(gid);
            float4 total = params.y > 0.5 ? pass : sum.read(gid) + pass;
            sum.write(total, gid);
            mean.write(total * params.x, gid);
        }
        """)
    /// Persistent feedback storage, kept across frames (and across the live `pooled`
    /// ring and the headless path alike), distinct from the per-frame pools above,
    /// which is the whole point of feedback. Feedback is inherently serial (frame
    /// N+1 reads frame N's output), so Metal's automatic GPU↔GPU hazard tracking
    /// across command buffers serializes the dependency with no extra semaphore.
    var feedbackSlots: [ObjectIdentifier: FeedbackSlot] = [:]
    /// Feedback layers drawn into this frame, so only those flip after the frame
    /// (a layer skipped this frame keeps its content as the next front).
    var feedbackUsedThisFrame: Set<ObjectIdentifier> = []
    /// The frame's compute dispatches, by index, that ran among the layer
    /// passes, ahead of a layer that draws their points: what `encodeCompute`
    /// leaves out when it runs the rest after the layers (see `ComputePart`).
    var computeRanAmongLayers: Set<Int> = []

    /// The filtered and combined layers one simulation field reads as inputs, as
    /// they resolved at the end of the frame before. Filters resolve after the
    /// sims step, so a field cannot read this frame's; each frame copies the
    /// resolve into a texture of the field's own, which the next step reads.
    /// A slot's index is the input's index; `nil` reads as zero (the first
    /// frame, or a frame where the layer did not resolve). Written by a blit in
    /// place: Metal's hazard tracking orders it after this frame's read, as for
    /// the accumulators. Pruned once the sketch releases the field.
    final class DelayedInputSlot {
        var textures: [MTLTexture?] = Array(repeating: nil, count: SimField.maxInputs)
        weak var owner: AnyObject?
        init(owner: AnyObject) { self.owner = owner }
    }
    var delayedInputSlots: [ObjectIdentifier: DelayedInputSlot] = [:]
    /// The filtered layers this frame's sims named as inputs, to be copied into
    /// their fields' slots once the filters have resolved.
    var delayedInputsThisFrame: [(field: SimField, index: Int, layer: RenderTarget)] = []

    /// One `LayerHistory`'s ring: a texture array of `capacity` slices in the
    /// scanned layer's format, each a past frame, written by a blit of the
    /// layer into the `next` slice once a frame (Metal's hazard tracking orders
    /// the write after the frame before's read, as for the accumulators). The
    /// newest frame is the slice before `next`; `count` says how many slices
    /// hold a frame while the ring fills. `owner` is weak so the slot is pruned
    /// once the sketch releases its history.
    final class LayerHistorySlot {
        let array: MTLTexture
        let w: Int, h: Int
        let format: MTLPixelFormat
        let capacity: Int
        var count = 0
        var next = 0
        /// The frame last appended, so two scans of one history in a frame
        /// append it once, and a repeated encode of a frame appends nothing.
        var lastAppend: (drawer: UInt64, frame: Int)?
        weak var owner: AnyObject?
        init(array: MTLTexture, w: Int, h: Int, format: MTLPixelFormat, capacity: Int, owner: AnyObject) {
            self.array = array; self.w = w; self.h = h; self.format = format
            self.capacity = capacity; self.owner = owner
        }
        /// The slice holding the newest frame.
        var newest: Int { (next - 1 + capacity) % capacity }
    }
    /// Persistent slit-scan storage, kept across frames like `feedbackSlots` and
    /// pruned the same way.
    var layerHistorySlots: [ObjectIdentifier: LayerHistorySlot] = [:]

    /// One frame's layer readbacks between their encode and their delivery:
    /// per request, the shared buffer the bytes were copied to, the display
    /// texture a pixel read was presented into (put back for a later frame once
    /// the delivery has run), and the request's kind and size; `nil` for a
    /// request whose layer the frame did not fill. `@unchecked Sendable` so the
    /// completed handler, off the main thread, can carry it back to the main
    /// queue, where the drawer is touched.
    final class LayerReadbackBatch: @unchecked Sendable {
        struct Item {
            let kind: LayerReadbackRequest.Kind
            let width: Int, height: Int
            let buffer: MTLBuffer
            let texture: MTLTexture?
        }
        let items: [Item?]
        weak var drawer: Drawer?
        /// Set by whichever delivery runs first: the headless drive's, right
        /// after its wait, or the run loop's, once the GPU is done.
        var delivered = false
        init(items: [Item?], drawer: Drawer) {
            self.items = items
            self.drawer = drawer
        }
    }
    /// The batches encoded and not yet delivered, oldest first.
    var pendingLayerReadbacks: [LayerReadbackBatch] = []
    /// Display textures and shared buffers a readback is written into, each
    /// handed to one delivery and put back when it has run, so nothing here is
    /// written while a consumer still reads it. Let go of on a frame nobody
    /// asks for.
    var readbackTextures: [MTLTexture] = []
    var readbackBuffers: [MTLBuffer] = []

    /// The 3D lookup textures a live soft proof samples, one per printing
    /// condition. Baking the lattice costs milliseconds and uploading it costs
    /// half a megabyte, while a sketch proofs against the same condition every
    /// frame, so the texture is kept and keyed by the lattice's own identity
    /// (`ProofLUTCache` hands back the same object for the same condition). The
    /// owner is held beside it, as the feedback slots do, so an identity can
    /// never be read as a match for a different lattice.
    var proofLUTTextures: [ObjectIdentifier: (owner: ProofLUT, texture: MTLTexture)] = [:]
    /// The cube looks uploaded as 3D textures, by the table's contents (see `colorLUTTexture`).
    var colorLUTTextures: [UInt64: MTLTexture] = [:]

    /// One fluid `SimField`'s persistent state: the velocity and dye ping-pong pairs
    /// that carry across frames. These are the only fields a fluid must keep — pressure,
    /// divergence, and curl are recomputed each frame from pooled scratch. Each frame
    /// reads the current front of each pair and writes the evolved field into the back,
    /// then `flipped` toggles, exactly like `FeedbackSlot` (just two pairs instead of
    /// one). `owner` is weak so the slot is pruned once the sketch releases the field.
    final class FluidSlot {
        let velA: MTLTexture, velB: MTLTexture
        let dyeA: MTLTexture, dyeB: MTLTexture
        let w: Int, h: Int
        var flipped = false
        weak var owner: AnyObject?
        init(velA: MTLTexture, velB: MTLTexture, dyeA: MTLTexture, dyeB: MTLTexture,
             w: Int, h: Int, owner: AnyObject) {
            self.velA = velA; self.velB = velB; self.dyeA = dyeA; self.dyeB = dyeB
            self.w = w; self.h = h; self.owner = owner
        }
    }
    /// Persistent fluid storage, kept across frames like `feedbackSlots` and pruned the
    /// same way. Separate map because a fluid keeps two pairs, not the single one a
    /// `FeedbackSlot` holds.
    var fluidSlots: [ObjectIdentifier: FluidSlot] = [:]
    var fluidUsedThisFrame: Set<ObjectIdentifier> = []

    /// One watercolor `SimField`'s persistent state: three ping-pong pairs (flow =
    /// velocity/pressure/wet mask, pig = suspended pigment + paper saturation, dep =
    /// settled pigment), the generated paper height field, the dried-glaze stack
    /// (Kubelka-Munk reflectance and transmittance, rebuilt wholesale by `dry()`:
    /// fresh textures each bake, never rewritten in place while a frame may read
    /// them), and the rendered painting the field's `image` serves. `paperSeed` /
    /// `paperGrain` remember what the paper was generated from, so retuning either
    /// live regenerates the sheet without touching the painting's state.
    final class WatercolorSlot {
        let flowA: MTLTexture, flowB: MTLTexture
        let pigA: MTLTexture, pigB: MTLTexture
        let depA: MTLTexture, depB: MTLTexture
        let paper: MTLTexture
        var driedR: MTLTexture, driedT: MTLTexture
        let display: MTLTexture
        let w: Int, h: Int
        var paperSeed: Float, paperGrain: Float
        var flipped = false
        weak var owner: AnyObject?
        init(flowA: MTLTexture, flowB: MTLTexture, pigA: MTLTexture, pigB: MTLTexture,
             depA: MTLTexture, depB: MTLTexture, paper: MTLTexture,
             driedR: MTLTexture, driedT: MTLTexture, display: MTLTexture,
             w: Int, h: Int, paperSeed: Float, paperGrain: Float, owner: AnyObject) {
            self.flowA = flowA; self.flowB = flowB
            self.pigA = pigA; self.pigB = pigB
            self.depA = depA; self.depB = depB
            self.paper = paper
            self.driedR = driedR; self.driedT = driedT
            self.display = display
            self.w = w; self.h = h
            self.paperSeed = paperSeed; self.paperGrain = paperGrain
            self.owner = owner
        }
    }
    /// Persistent watercolor storage, kept and pruned like `fluidSlots`.
    var watercolorSlots: [ObjectIdentifier: WatercolorSlot] = [:]
    var watercolorUsedThisFrame: Set<ObjectIdentifier> = []

    /// One self-warp `SimField`'s persistent state: the previous frame's clean source
    /// (what this frame's motion is measured against), the motion-field ping-pong pair
    /// (kept across frames so the estimate can be temporally steadied, at a quarter of
    /// the field's resolution: motion is a smooth quantity, and the coarser grid both
    /// regularizes the fit and extends the reach of the window), and the history
    /// ping-pong pair the warp accumulates into. `primed` defers the first-frame fill
    /// (source and history start as the first drawn seed, so the first frame measures
    /// zero motion instead of a jump from black). `owner` is weak so the slot is
    /// pruned once the sketch releases the field.
    final class SelfWarpSlot {
        let source: MTLTexture
        let flowA: MTLTexture, flowB: MTLTexture
        let histA: MTLTexture, histB: MTLTexture
        let w: Int, h: Int
        let flowW: Int, flowH: Int
        var primed = false
        var flipped = false
        /// The frames a datamosh has decoded on this state, its blocks' clock.
        var frames = 0
        weak var owner: AnyObject?
        init(source: MTLTexture, flowA: MTLTexture, flowB: MTLTexture,
             histA: MTLTexture, histB: MTLTexture,
             w: Int, h: Int, flowW: Int, flowH: Int, owner: AnyObject) {
            self.source = source
            self.flowA = flowA; self.flowB = flowB
            self.histA = histA; self.histB = histB
            self.w = w; self.h = h; self.flowW = flowW; self.flowH = flowH
            self.owner = owner
        }
    }
    /// Persistent self-warp storage, kept and pruned like `fluidSlots`.
    var selfWarpSlots: [ObjectIdentifier: SelfWarpSlot] = [:]
    var selfWarpUsedThisFrame: Set<ObjectIdentifier> = []

    /// How many blur-pyramid rungs a multi-scale Turing step is handed. Must stay equal
    /// to `OLLIN_TURING_LEVELS` in `ShaderSim.metal`, which sizes the texture binding:
    /// twelve rungs cover a field up to 4096 texels on its longest side, and a shallower
    /// pyramid repeats its top rung to fill the binding.
    static let turingPyramidLevels = 12

    /// One screen-space-reflections layer's temporal-accumulation history: the ping-pong pair
    /// carrying the reflection across frames (the back is written this frame and becomes the
    /// front next frame), plus the previous frame's scene view·projection used to reproject it,
    /// and a `valid` flag gating the very first frame (no history yet). Keyed by the SSR op's
    /// call site rather than a layer identity: a sketch makes its render target fresh each
    /// frame, so there is no stable owner to key on the way feedback and fluid do.
    final class SSRHistorySlot {
        let a: MTLTexture, b: MTLTexture
        let w: Int, h: Int
        var flipped = false
        var valid = false
        var previousViewProjection = matrix_identity_float4x4
        /// Where the camera stood on the frame `previousViewProjection` saw: the
        /// far backdrop is a direction, so its reprojection needs the eye the
        /// previous frame looked out from beside the matrix.
        var previousEye = SIMD3<Float>(0, 0, 0)
        /// The two values above as a frame wrote them, with the origin it measured
        /// from, and as the last move left them (`measureKeptState(from:)`).
        var asWritten: (viewProjection: simd_float4x4, eye: SIMD3<Float>, origin: Vector3)?
        var asMoved: (viewProjection: simd_float4x4, eye: SIMD3<Float>)?
        init(a: MTLTexture, b: MTLTexture, w: Int, h: Int) {
            self.a = a; self.b = b; self.w = w; self.h = h
        }
    }
    /// The point every place kept from an earlier frame is measured from: the
    /// histories' view·projections and eyes, and the bounce-light probes.
    private var keptOrigin = Vector3.zero

    /// Measure what earlier frames left from this frame's origin
    /// (`Drawer.worldOrigin`), before anything reads it. The pictures themselves
    /// stay as they are: only the numbers that say where they were taken move.
    /// Each move starts from the numbers as a frame wrote them, never from the
    /// last move's, so a history no pass used while frames were measured far from
    /// it comes back with every digit it had.
    func measureKeptState(from origin: Vector3) {
        guard origin != keptOrigin else { return }
        // A pass that wrote a value since the last move measured it from the
        // origin then in force.
        let before = keptOrigin
        keptOrigin = origin
        let slots = Array(ssrHistorySlots.values) + [taaHistory, rtReflectHistory, causticsHistory].compactMap { $0 }
        for slot in slots {
            if slot.asWritten == nil || slot.asMoved?.viewProjection != slot.previousViewProjection
                || slot.asMoved?.eye != slot.previousEye {
                slot.asWritten = (slot.previousViewProjection, slot.previousEye, before)
            }
            guard let written = slot.asWritten else { continue }
            let moved = origin - written.origin
            slot.previousViewProjection = written.viewProjection.taking(placesFrom: moved)
            slot.previousEye = written.eye - moved.simd3
            slot.asMoved = (slot.previousViewProjection, slot.previousEye)
        }
        if let probes = giState {
            let cascades = probes.cascades.map(\.origin)
            if probes.asWritten == nil || probes.asMoved?.origin != probes.origin || probes.asMoved?.cascades != cascades {
                probes.asWritten = (probes.origin, cascades, before)
            }
            if let written = probes.asWritten, written.cascades.count == probes.cascades.count {
                let moved = (origin - written.measuredFrom).simd3
                probes.origin = written.origin - moved
                for i in probes.cascades.indices { probes.cascades[i].origin = written.cascades[i] - moved }
                probes.asMoved = (probes.origin, probes.cascades.map(\.origin))
            }
        }
    }

    /// An SSR op's history identity: the call site that built the `Combine` plus its
    /// occurrence index among same-site ops this frame (one call in a loop records
    /// several). NOT a frame-wide ordinal: a sketch that records an *earlier* SSR
    /// combine only conditionally would shift every later op's ordinal, handing it
    /// another op's history until the clamp reconverged (the cross-wire). A call-site
    /// key holds steady however many other SSR ops come and go; only same-site ops
    /// can still shift among themselves, the structural-identity limit.
    struct SSRSlotKey: Hashable {
        let source: String
        let occurrence: Int
    }
    /// Persistent SSR history, kept across frames like `feedbackSlots`, keyed by the op's
    /// call site. Not pruned per frame (a skipped SSR frame keeps its history; the
    /// reprojection clamp reconverges if it went stale), but bounded in `ssrHistorySlot`
    /// against orphaned keys (a live-reload edit can move a call site's line).
    var ssrHistorySlots: [SSRSlotKey: SSRHistorySlot] = [:]
    /// SSR ops resolved this frame, so only those flip their ping-pong.
    var ssrHistoryUsedThisFrame: Set<SSRSlotKey> = []
    /// Occurrence counters per SSR call site this frame; reset at the start of
    /// `encodeEffectTargets`, so both encodes of a repeated frame (a settled
    /// export frame) resolve identical keys.
    var ssrOccurrenceThisFrame: [String: Int] = [:]

    /// The deferred ray-traced reflection's temporal history (the live on-screen path):
    /// one slot for the main canvas, reusing the SSR slot shape (ping-pong pair +
    /// previous view·projection + first-frame gate). The headless/export path never
    /// touches it (it supersamples within the frame instead), so an export beside
    /// a running window can't double-step the accumulation.
    var rtReflectHistory: SSRHistorySlot?

    /// The temporal anti-aliasing history (the live on-screen path): the same
    /// ping-pong-plus-previous-view·projection slot shape as `rtReflectHistory`, but
    /// over the whole resolved frame. The headless/export path never touches it (it
    /// averages N deterministically jittered renders within the frame instead), so an
    /// export beside a running window can't double-step the accumulation.
    var taaHistory: SSRHistorySlot?
    /// The single-sample depth the main geometry pass resolves (the nearest sample, the front
    /// surface) when temporal AA is on, read by the resolve's camera reprojection.
    /// Cached by size; a TAA-off frame attaches no resolve and stays byte-identical.
    var mainDepthResolve: MTLTexture?
    /// The baked star pattern, the blade count, and the amount of wear (in
    /// twentieths) it was baked for. The opening only changes when those do, and the
    /// f-number scales the drawn size rather than the pattern, so one bake serves
    /// every frame.
    var flareStarCache: (blades: Int, wear: Int, texture: MTLTexture)?

    /// The lens the flare is drawn through, worked out: its ghosts, its level, and
    /// its coating table. None of it moves when the light does, so a sketch that
    /// holds one lens pays for all three once rather than per frame.
    var flareLensCache: FlareLens?

    /// The triangles of the ray grid a followed ghost is drawn as, and the number of
    /// rays along a side they were built for. Every ghost shares them.
    var flareGridCache: [Int: (indices: MTLBuffer, count: Int)] = [:]

    /// The multisampled canvas the followed ghosts are drawn on before they are
    /// resolved, kept for the size it was made at. It holds nothing between passes.
    var flareSampleCache: MTLTexture?

    /// The mover-velocity pass's textures: the multisampled rg16Float screen
    /// motion and its own depth the pass draws into, at the geometry pass's
    /// sample count so a pixel's coverage is the color's, and the single-sample
    /// texture `ollin_mesh_velocity_resolve` keeps each pixel's nearest sample in,
    /// which is what every consumer reads. Cached by size like `scatterMaskCache`.
    /// Only allocated the first frame that runs the pass (live TAA + declared
    /// movers, or the blur), so a frame without `withMotion` costs nothing.
    var velocityCache: (tex: MTLTexture, msaa: MTLTexture, msaaDepth: MTLTexture, w: Int, h: Int)?
    /// The deforming movers' previous world positions (`drawMesh(_:previous:)`),
    /// uploaded by the velocity pass itself: a ring of two slots per frame in
    /// flight, advanced per encode, because the pass runs at most twice a frame
    /// (once for the temporal resolve, once for the blur or the upscaler) and a
    /// slot must never be rewritten while a frame still in flight reads it.
    var velocityPreviousBuffers = [MTLBuffer?](repeating: nil, count: 2 * MetalRenderer.maxFramesInFlight)
    var velocityPreviousCursor = 0
    /// The velocity pass's own upload of the frame's instanced copies (base
    /// meshes, this frame's placements, and last frame's for the movers), one
    /// ring slot per encode like the previous-position ring above, so a slot is
    /// never rewritten under a frame still reading it.
    var velocityInstancedBuffers = [MTLBuffer?](repeating: nil, count: 2 * MetalRenderer.maxFramesInFlight)
    var velocityInstancedCursor = 0
    /// The temporal upscaler's persistent state (the live on-screen path): the
    /// platform scaler object (whose accumulation history lives inside it), the
    /// sizes it was built for, its full-screen motion fill and full-resolution
    /// output textures, and the last presented output for same-frame repeats
    /// (a repeat must not step the scaler's internal history, the `taaHistory`
    /// rule). Rebuilt when the render or output size changes; the headless
    /// path never touches it (it renders full-resolution instead).
    var fxSlot: FXScalerSlot?
    /// Whether this GPU supports the platform temporal scaler, resolved once.
    var fxSupportChecked = false
    var fxSupported = false
    /// The frame interpolator and the textures it works between (see
    /// `frameInterpolation`). Rebuilt on a size change; the headless path never
    /// touches it, since an export writes only the frames the sketch drew.
    var interpolationSlot: FXInterpolatorSlot?
    /// Whether this GPU supports the platform frame interpolator, resolved once.
    var interpolationSupportChecked = false
    var interpolationSupported = false
    /// The drawn frame waiting for the next refresh, set when a made frame went
    /// to the screen in its place. Read by the runner through `hasHeldFrame`.
    var heldFrame: MTLTexture?
    /// Whether an export asked for slow motion out of made frames, which is what
    /// makes the headless render keep the picture and the depth a made frame is
    /// built from. Its own slot rather than the live one: the two drives never
    /// run together, and an export starts with no history to carry.
    var exportMadeFrames = false
    var exportInterpolationSlot: FXInterpolatorSlot?
    /// The depth the last export render resolved and the mesh buffer it drew
    /// from, which the made frame's motion fill reads. Held only between one
    /// render and the made frame built right after it.
    var exportInterpolationDepth: MTLTexture?
    var exportInterpolationMesh: MTLBuffer?
    /// Whether the host can give up a refresh to a made frame. The renderer
    /// cannot see the conditions that decide it (a take being played or
    /// recorded, a still sketch, a wall of displays that all want every frame),
    /// so the runner sets it each frame.
    var hostAllowsInterpolation = false
    /// Seconds between the last two drawn frames, which is what a made frame is
    /// placed in the middle of. Set by the host each frame, like `presentCeiling`.
    var frameDelta: Double = 1.0 / 60
    /// The reflection G-buffer's cached targets (world normal + coverage, metal/rough,
    /// own depth), reallocated on a size change. GPU-private and fully rewritten by the
    /// pass each frame, so reuse across in-flight frames is safe (command buffers on
    /// one queue serialize the writes and reads).
    var rtReflectGBuf: (normal: MTLTexture, material: MTLTexture, depth: MTLTexture, w: Int, h: Int)?

    /// The caustics chain's persistent state (`caustics()`, ray-tracing devices).
    /// The G-buffer adds the baked albedo to the reflection G-buffer's recipe; the
    /// GPU-private buffers hold the adaptive-emission state (light-space density,
    /// feedback accumulators, the quadtree task buffer, leaf ray counts), the
    /// photon records, and the splat pass's indirect-draw arguments. All GPU-written
    /// and frame-serialized on the one queue, so none of them use the CPU ring.
    var causticsGBuf: (normal: MTLTexture, material: MTLTexture, albedo: MTLTexture,
                       depth: MTLTexture, w: Int, h: Int)?
    var causticsDensity: MTLBuffer?      // float per emission texel (live adaptivity)
    var causticsFeedback: MTLBuffer?     // 4 uints per texel: area, variance, count, spare
    var causticsTotals: MTLBuffer?       // 1 uint: the density map's fixed-point sum
    var causticsQuadtree: MTLBuffer?     // uint4 per node, levels 0..depth-1 breadth-first
    var causticsLeafCounts: MTLBuffer?   // uint per texel (a perfect square)
    var causticsLeafWeights: MTLBuffer?  // float per texel: the flux scale its photons carry
    var causticsPhotons: MTLBuffer?      // OllinPhoton records (capacity = ray budget)
    var causticsArgs: MTLBuffer?         // MTLDrawPrimitivesIndirectArguments (GPU-reset)
    /// The emission-map edge the buffers were sized for (a quality change reallocates).
    var causticsMapEdge = 0
    var causticsPhotonCapacity = 0
    /// Whether the density map holds a converged distribution from a previous live
    /// frame (false forces the uniform seed, e.g. first frame or after a reset).
    var causticsDensityValid = false
    /// The live temporal history (the `rtReflectHistory` shape): resolved caustics
    /// ping-pong + previous view·projection. The headless path never touches it.
    var causticsHistory: SSRHistorySlot?

    /// Compute pipelines built from the *main* shader library (the caustics kernels),
    /// cached by entry name; distinct from `computePipelines`, whose kernels compile
    /// from their own user source. Cleared on live shader reload with the rest.
    var libComputePipelines: [String: MTLComputePipelineState] = [:]

    /// The global-illumination probe field's persistent state (the `rtReflectHistory`
    /// shape, doubled): ping-ponged irradiance + visibility atlases and the *held* probe
    /// volume. The volume holds until the scene's geometry escapes it or shrinks well
    /// inside it, so probe positions stay put across frames and the hysteresis has a
    /// stable field to converge into; a refit moves every probe, so it invalidates the
    /// history (the next update writes fresh values at full weight).
    /// One camera-anchored probe cascade of the vast-scene ladder (the scene-fitted
    /// volume stays cascade 0 on `GIProbeState` itself). `phase` is the infinite-
    /// scroll wrap: grid coordinate g stores into physical tile (g + phase) mod
    /// counts inside the cascade's own 512-probe atlas slot, so a camera move
    /// re-labels only the scrolled-in planes and the field's interior never
    /// re-converges. Axes whose span already covers the scene's slab are pinned
    /// (centered, `scrolls` 0), so a flat scene's cascades never scroll vertically.
    struct GICascadeState: Equatable {
        var origin: SIMD3<Float>
        var spacing: Float
        var counts: SIMD3<Int32>
        var scrolls: SIMD3<Int32>
        var phase = SIMD3<Int32>.zero
        /// Structural equality (spacing/counts/scroll axes): what decides whether a
        /// freshly derived ladder is the same ladder (origins move by scrolling and
        /// phases wrap, neither is a reason to restart the field).
        func matches(_ other: GICascadeState) -> Bool {
            spacing == other.spacing && counts == other.counts && scrolls == other.scrolls
        }
    }

    final class GIProbeState {
        let irrA: MTLTexture, irrB: MTLTexture
        let depA: MTLTexture, depB: MTLTexture
        /// Per-probe relocation offsets (xyz) + validity (w), one texel per physical
        /// probe, ping-ponged like the atlases: the trace reads the front, the
        /// relocation pass writes the back from this update's surfels, so a probe that
        /// landed inside geometry walks out over the next few updates. The offsets
        /// carry their own flip (`offFlipped`) because the live scroll pass advances
        /// them mid-frame without touching the atlases.
        let offA: MTLTexture, offB: MTLTexture
        /// How many 512-probe atlas slots this allocation holds (1 while no camera
        /// cascades exist, 1 + the ladder size otherwise). A capacity change swaps the
        /// whole state (rare: the coarseness threshold crossing is a refit event), so
        /// the single-volume allocation, and the exact sampling UVs its sizes produce,
        /// stay byte-identical to the pre-cascade path.
        let slotCapacity: Int
        var flipped = false
        var offFlipped = false
        var valid = false
        var origin = SIMD3<Float>.zero
        var spacing = SIMD3<Float>(repeating: 1)
        var counts = SIMD3<Int32>(repeating: 2)
        /// The camera-anchored cascade ladder, coarsest first (empty = the shipped
        /// single-volume path); entry i's probes live at atlas slot i + 1.
        var cascades: [GICascadeState] = []
        /// The eye-to-target distance the ladder derived from: held live until it
        /// drifts past the re-derivation band, so cascade spacings stay put and the
        /// fields converge (the volume-hold rule's ladder twin).
        var ladderScale: Float = 0
        /// The offsets the most recent trace actually used: what the carriers must
        /// sample probe positions with (the freshly relocated front is one step ahead
        /// of the atlas content).
        var lastTraceOffsets: MTLTexture?
        /// The grid's place and its cascades' as a frame wrote them, with the origin
        /// it measured from, and as the last move left them (`measureKeptState(from:)`).
        var asWritten: (origin: SIMD3<Float>, cascades: [SIMD3<Float>], measuredFrom: Vector3)?
        var asMoved: (origin: SIMD3<Float>, cascades: [SIMD3<Float>])?
        init(irrA: MTLTexture, irrB: MTLTexture, depA: MTLTexture, depB: MTLTexture,
             offA: MTLTexture, offB: MTLTexture, slotCapacity: Int = 1) {
            self.irrA = irrA; self.irrB = irrB; self.depA = depA; self.depB = depB
            self.offA = offA; self.offB = offB
            self.slotCapacity = slotCapacity
        }
        var irrFront: MTLTexture { flipped ? irrB : irrA }
        var irrBack: MTLTexture { flipped ? irrA : irrB }
        var depFront: MTLTexture { flipped ? depB : depA }
        var depBack: MTLTexture { flipped ? depA : depB }
        var offFront: MTLTexture { offFlipped ? offB : offA }
        var offBack: MTLTexture { offFlipped ? offA : offB }
    }
    var giState: GIProbeState?

    /// What a frame's GI pass resolved: the atlases + probe offsets the carriers sample
    /// plus the volume the lighting struct describes them with (packed identically at
    /// every consumer by `packGI`, the `resolveFieldLighting`-mirroring rule).
    /// `cascades` is the camera-anchored ladder (empty = single volume).
    struct GIResolved {
        var irradiance: MTLTexture
        var depth: MTLTexture
        var offsets: MTLTexture
        var origin: SIMD3<Float>
        var spacing: SIMD3<Float>
        var counts: SIMD3<Int32>
        var biasScale: Float
        var cascades: [GICascadeState] = []
    }

    /// The subsurface-scatter mask pass's cached targets (the per-pixel step/depth
    /// mask plus its own depth attachment), reallocated on a size change; rewritten
    /// whole by the pass each frame like the reflection G-buffer above.
    var scatterMaskCache: (mask: MTLTexture, depth: MTLTexture, w: Int, h: Int)?
    /// Diffusion-blur kernels, cached by quantized (falloff, strength) profile: a
    /// kernel is a pure function of the two, so a sketch reusing a material never
    /// rebuilds its taps.
    var scatterKernels: [ScatterProfileKey: [SIMD4<Float>]] = [:]

    /// The (drawer, frame) whose stateful passes (feedback / sim fields / fluid / SSR
    /// temporal) have already advanced, the drawer named by its `serial` rather than
    /// its address, which a later drawer can be handed once this one is freed, so a same-frame re-encode (a settled export
    /// frame, a benchmark loop) reuses their results instead of stepping them again.
    /// Without this, a frame encoded twice steps the sims twice (feedback runs at 2x
    /// speed) and blends the SSR history twice (the second encode one temporal step
    /// ahead of the first). Keyed by the sketch's frame count (`performDraw` stamps
    /// it once per frame), so headless warmup frames each still advance exactly
    /// once. Note for a future benchmark: re-rendering one frame in a timing loop
    /// skips these passes after the first iteration.
    var lastStatefulEncode: (drawer: UInt64, frame: Int)?
    /// Whether the encode in progress is such a same-frame repeat (set at the top of
    /// `encodeEffectTargets`, read by the stateful blocks and `applyCombine`).
    var statefulEncodeIsRepeat = false
    /// How many stateful encodes have advanced the persistent layers: one per
    /// frame, a same-frame repeat not counted. What a feedback pair is stamped
    /// with when a block is drawn into it.
    var statefulEncodeSerial = 0

    /// Baked image-based-lighting maps, cached by environment source so the bake (a few
    /// fullscreen passes) runs once, not per frame. Bounded: entries carry their GPU
    /// footprint and last-use tick, and the least-recently-used are evicted past
    /// `iblCacheBudgetBytes` (an 8K HDRI's maps are ~270 MB, so a sketch cycling
    /// environments, a gallery or a varying URL, would otherwise grow without bound; an
    /// evicted source re-bakes from its disk blob in a blink). `iblBRDFLUT` is
    /// environment-independent (the split-sum scale/bias integral) so it's baked once
    /// globally. `currentIBL` is the set resolved for the frame being encoded, bound to
    /// the mesh fragment.
    var iblCache: [IBLKey: IBLCacheEntry] = [:]
    /// The tiling 3D noise volumes the procedural sky's cloud march samples, baked once
    /// per process by compute the first time a `.sky` environment carries clouds (a pure
    /// function of a fixed lattice, so every process bakes identical fields).
    var cloudNoiseTextures: (base: MTLTexture, detail: MTLTexture)?
    /// Monotonic resolve counter: bumped once per `resolveIBL`, stamped on cache entries
    /// (LRU order) and equirect-pixel requests (staleness pruning).
    var iblResolveTick: UInt64 = 0
    /// Test seam: overrides `iblCacheBudgetBytes` so eviction is observable without
    /// baking gigabytes.
    var iblCacheBudgetOverride: Int?
    /// Per-feed bake state for `.feed` environments: the frame last baked and the
    /// generation its cache key carries (see `bakeFeed`).
    var feedBakeStates: [Int: FeedBakeState] = [:]
    var iblBRDFLUT: MTLTexture?
    /// The sheen directional-albedo LUT, environment-independent like the BRDF LUT but
    /// needed with plain lights too, so it bakes on its own trigger: the first frame
    /// whose batches carry a sheen material (`ensureSheenLUT`). Bound at mesh fragment
    /// texture 12 whenever real (a never-sampled stand-in otherwise; the material's
    /// sheen color gates the read).
    var sheenLUT: MTLTexture?
    var currentIBL: IBLMaps?
    /// A 1×1 cube bound at the IBL texture slots when no environment is set, so the mesh
    /// fragment's declared cube samplers are always bound (never sampled in that case).
    var iblPlaceholderCube: MTLTexture?
    /// The two 64×64 LTC lookup tables for area-light shading (`ensureLTCTables()`), loaded
    /// once from the bundled fit (`Resources/LTC/ltc_tables.bin`). Bound at mesh fragment
    /// textures 8/9 whenever real (with a never-sampled stand-in otherwise); the read is
    /// gated by `OllinLighting.ltcEnabled`, so a frame with no area light never samples them.
    var ltcMatTexture: MTLTexture?
    var ltcAmpTexture: MTLTexture?
    /// A failed table load (a corrupt bundle) logs once and stays failed; area lights then
    /// contribute nothing rather than shading through garbage.
    var ltcLoadFailed = false
    /// The frame's baked IES-profile array (one layer per distinct profile among the
    /// lights, in `Drawer.usedIESProfiles` order), bound at mesh fragment texture 10;
    /// `iesArrayKey` is the content-hash list it was baked from, so an unchanged frame
    /// reuses it and a changed one gets a *fresh* texture (never replaced in place; an
    /// in-flight frame may still read the old one, which its command buffer retains).
    var iesArrayTexture: MTLTexture?
    var iesArrayKey: [Int] = []
    /// The cookie sibling (`Drawer.usedLightCookies` order), bound at texture 11.
    var cookieArrayTexture: MTLTexture?
    var cookieArrayKey: [Int] = []
    /// The decal sibling (`Drawer.usedDecals` order, a placement's `params.x` the
    /// layer), bound at mesh fragment texture 24; same fresh-texture cache rule.
    var decalArrayTexture: MTLTexture?
    var decalArrayKey: [Int] = []
    /// A 1×1×1 `texture2d_array` stand-in for the two light-shaping slots when a frame
    /// carries none (the declared array samplers must always be bound; never sampled
    /// with the gates down). The 2D `strip` stand-in can't serve here: the slot's
    /// declared type is an array, and Metal validation rejects a plain 2D texture.
    var lightShapingStandIn: MTLTexture?
    /// A 1×1 white texture for the base-color slot of a normal-map-only mesh: the
    /// textured fragment multiplies its sample onto the surface color, so white is
    /// the identity and the mesh draws in its plain base color under the bent
    /// normals. Built lazily, kept for the session (the `iblPlaceholderCube` shape).
    var whiteStandInTexture: MTLTexture?

    /// The 1×1 white stand-in, built on first use.
    func whiteStandIn() -> MTLTexture? {
        if let whiteStandInTexture { return whiteStandInTexture }
        let desc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .rgba8Unorm_srgb, width: 1, height: 1, mipmapped: false)
        desc.usage = .shaderRead
        desc.storageMode = ollinUploadStorageMode
        guard let tex = device.makeTexture(descriptor: desc) else { return nil }
        var white: [UInt8] = [255, 255, 255, 255]
        tex.replace(region: MTLRegionMake2D(0, 0, 1, 1), mipmapLevel: 0,
                    withBytes: &white, bytesPerRow: 4)
        whiteStandInTexture = tex
        return tex
    }
    /// Processed equirect pixels ready to bake, keyed by source. A heavy `.url` HDRI decodes
    /// off the render thread (live) and lands here for the next frame to upload + bake; the
    /// bundled placeholder shows meanwhile. Locked because the background decode writes it.
    let equirectReady = OSAllocatedUnfairLock(initialState: [Environment.Source: EquirectBytes]())
    /// Sources whose off-thread decode is in flight, so a repeat request each frame doesn't
    /// start a second decode.
    let equirectLoading = OSAllocatedUnfairLock(initialState: Set<Environment.Source>())
    /// Sources whose decode failed (a corrupt or unreadable file), with the file's
    /// (size, mtime) stamp at failure. The request repeats every frame while unresolved, so
    /// without this memo a broken HDRI would re-attempt the multi-second decode and log
    /// continuously; the same bytes won't decode differently, so the memo holds until the
    /// file on disk changes (replacing a broken HDRI retries without a relaunch).
    let equirectFailed = OSAllocatedUnfairLock(initialState: [Environment.Source: EquirectStamp]())
    /// The resolve tick each source's pixels were last requested (`equirectBytes`), so
    /// decoded-but-never-baked pixels (the environment moved on before its off-thread
    /// decode landed) are freed instead of held for the session. Main-thread only (the
    /// background decode never touches it).
    var equirectLastRequest: [Environment.Source: UInt64] = [:]

    /// What the live loop wants of a frame besides showing it: the finished
    /// picture, brought to the canvas's own size, as a CPU image, a GPU texture,
    /// or both. The grab is encoded into the frame's own command buffer (one
    /// tone-map pass and, for an image, one copy) and delivered once the GPU has
    /// finished the frame, so the frame is drawn once and the render loop never
    /// waits for it.
    struct FrameGrabRequest {
        /// The canvas size, which is the size every delivered frame has.
        let width: Int
        let height: Int
        let wantsImage: Bool
        let wantsTexture: Bool
        /// Runs on the main queue, in frame order, with whichever of the two was
        /// asked for. The texture is the renderer's again once this returns.
        let deliver: @MainActor (CGImage?, MTLTexture?) -> Void
    }

    /// A grab between its encode and its delivery: the texture the present pass
    /// wrote, the buffer the image was copied to, and where to hand them.
    /// `@unchecked Sendable` so the completed handler, which runs off the main
    /// thread, can carry it back to the main queue.
    private final class FrameGrabInFlight: @unchecked Sendable {
        let request: FrameGrabRequest
        let texture: MTLTexture
        let buffer: MTLBuffer?
        /// The present kept the canvas's coverage as alpha (a see-through
        /// background), so the image is tagged premultiplied rather than opaque.
        let transparent: Bool
        init(request: FrameGrabRequest, texture: MTLTexture, buffer: MTLBuffer?, transparent: Bool) {
            self.request = request
            self.texture = texture
            self.buffer = buffer
            self.transparent = transparent
        }
    }

    /// Display textures and read-back buffers a grab is written into, each handed
    /// to exactly one delivery and put back when that delivery has run, so nothing
    /// here is written while a consumer still reads it. Let go of on a frame
    /// nobody asks for.
    private var grabTextures: [MTLTexture] = []
    private var grabBuffers: [MTLBuffer] = []
    /// A mipmapped copy of the finished picture for a grab smaller than it, so the
    /// present pass's sampler minifies through the chain rather than skipping
    /// texels. Kept while the picture keeps its size.
    private var grabMipped: MTLTexture?

    /// The persistent accumulation surface (`Drawer.accumulates` / `noClear`): a
    /// render target the frame *doesn't* clear, so additive samples pile up across
    /// frames. `accumTarget` is an MSAA target kept private (so its samples persist
    /// — never `.memoryless`); each frame loads it, draws this frame's geometry,
    /// and resolves into `accumResolve` (single-sample, `.shaderRead`+blit) for
    /// presentation and read-back. Kept at the active draw size and reset (the next
    /// frame clears) when the size changes or the sketch calls `background(_:)`.
    /// Reusing the same MSAA target keeps the existing pipelines (no new sample-count
    /// variant) and preserves edge anti-aliasing while accumulating. The targets are
    /// linear half float by default, so faint additive samples (below 1/255) sum
    /// instead of quantizing away while a pixel is dark; once a sample falls under
    /// roughly one part in a thousand of what the pixel holds it stops counting,
    /// which is what `noClear(precision: .float32)` is for: both targets in
    /// `rgba32Float`, and every pipeline drawn onto them keyed on that format
    /// (`accumFormat`, `canvasColorFormat`). `accumResolve`
    /// holds the raw linear pile; the present pass (and a frame grab) tone-maps it
    /// into display bytes, so a consumer never sees the raw HDR float.
    private var accumTarget: MTLTexture?
    private var accumResolve: MTLTexture?
    private var accumSize = (width: 0, height: 0)
    /// The format the accumulation targets were made in: the drawer's
    /// `accumulationPrecision` when they were last allocated.
    private var accumFormat: MTLPixelFormat = .rgba16Float
    /// The display texture the headless accumulation export tone-maps the pile
    /// into and reads back, made when that path first runs at a size.
    private var accumExportDisplay: MTLTexture?
    private var accumNeedsClear = true

    /// Sampler for the image pipeline: linear filtering, clamp to edge. Built once.
    /// Also samples the gradient strip (the same filtering is exactly what a LUT
    /// row wants), and every screen-space pass in the effect chain.
    let imageSampler: MTLSamplerState?

    /// The same sampler for a picture that lies on a *surface*, where the pixel's
    /// footprint on the picture is a real shape rather than one texel. A floor
    /// running away from the camera covers a long thin strip of its texture in one
    /// screen pixel, and a level picked for the long side of that strip softens it
    /// along the view; sixteen readings taken along that axis hold the sharpness
    /// instead. Bound by the draws of a mesh that carries a picture and by a
    /// picture laid on points of space or painted on a mesh, whose fragments
    /// derive the footprint from an interpolated uv every lane carries. See
    /// `imageSampler` above for why the chain must not have it.
    let surfaceSampler: MTLSamplerState?

    /// The gradient strip: one row per distinct gradient ramp this frame, baked
    /// on the CPU (see `BakedGradient`) and sampled by the SDF fragment. Reused
    /// while the frame's rows are unchanged (the common case — a steady sketch
    /// uploads nothing); a *new* texture is made when they change, because the
    /// old one may still be read by an in-flight frame (the command buffer
    /// retains it until completion, so swapping the reference is safe where
    /// rewriting the contents is not).
    var gradientStrip: MTLTexture?
    var gradientStripRows: [[UInt8]] = []

    init(device: MTLDevice, pixelFormat: MTLPixelFormat, sampleCount: Int,
         encoding: PresentEncoding = .srgb8) throws {
        self.device = device
        self.pixelFormat = pixelFormat
        self.sampleCount = sampleCount
        self.presentEncoding = encoding
        // An extended frame starts unbounded, so an off-screen render keeps its
        // highlights; a live host pulls this down to the display's real headroom
        // every frame. Every other encoding stops at white.
        self.presentCeiling = encoding == .linearDisplayP3Extended
            ? .greatestFiniteMagnitude : 1

        guard let queue = device.makeCommandQueue() else {
            throw RendererError.commandQueue
        }
        self.commandQueue = queue
        self.rayTracedShadows = MetalRenderer.rayTracingAvailable(on: device)
        self.tracesShadows = rayTracedShadows && MetalRenderer.tracedShadowsWanted()
        self.multisamplesSinglePrecision = device.supports32BitMSAA
        self.hasHardwareRayTracing = device.supportsFamily(.apple9)
        self.hasMeshShaders = MetalRenderer.meshShadersAvailable(on: device)

        // The sampler every picture is read through: the image quads, a mesh's
        // maps, and the effect chain's own targets. `mipFilter` is what a texture
        // standing away from the camera needs: one screen pixel covers many
        // texels there, and reading a single one of them makes the surface crawl
        // as the camera moves. A target the chain renders into carries one level,
        // so it reads exactly as it did; only a texture that *has* smaller levels
        // can land on one.
        //
        // `maxAnisotropy` stays at 1 on this one, and the second sampler below is
        // the reason. A chain pass reads its input one texel to one pixel: there is
        // no long thin footprint to resolve, the extra readings would buy nothing,
        // and asking for them makes the sampler work out a *derivative* that
        // several of those passes cannot give it. A filter that returns early for a
        // pixel it does not touch (the scatter blur's mark test, the sandpile's
        // open edge, a disoccluded pixel in the temporal resolve) leaves the four
        // neighbors the derivative is formed across missing some of their number,
        // and what the sampler reads then is undefined. That is what made a plain
        // lit box render *differently on every run* on a scene with no picture in
        // it at all: about 450 bytes at up to 12 of 255 between two renders of one
        // frame, which the reproducibility probes caught at once. Those passes name
        // level 0 instead, and the footprint lives where a footprint means something.
        let samplerDesc = MTLSamplerDescriptor()
        samplerDesc.minFilter = .linear
        samplerDesc.magFilter = .linear
        samplerDesc.mipFilter = .linear
        samplerDesc.sAddressMode = .clampToEdge
        samplerDesc.tAddressMode = .clampToEdge
        self.imageSampler = device.makeSamplerState(descriptor: samplerDesc)
        samplerDesc.maxAnisotropy = 16
        self.surfaceSampler = device.makeSamplerState(descriptor: samplerDesc)

        self.library = try MetalRenderer.loadLibrary(device: device)

        // Build the pipelines we know we need now; `pipeline(_:)` builds any
        // added later on first use. Building here surfaces shader errors at
        // startup rather than mid-frame.
        _ = try pipeline(.solid(.normal))
        _ = try pipeline(.sdf(.normal))
        _ = try pipeline(.image(.normal))
        _ = try pipeline(.glyphAtlas(.normal))
        _ = try pipeline(.present)
    }

    /// What size to render the frame at, given the drawable it will be presented
    /// into. The drawable's own size, until the piece is fitted to a wall.
    ///
    /// A fitted piece fills the display, and the picture inside it is placed by
    /// the present pass rather than by the window, so the geometry must not take
    /// its shape from the drawable: a square canvas rendered across a wide screen
    /// and then squared back up would carry oval dots and strokes of two
    /// thicknesses. It renders at the canvas's own proportions instead, as large
    /// as fits the drawable, which is the same count of pixels a window holding
    /// the canvas's shape hands over.
    func pictureSize(_ drawableSize: CGSize, canvas: SIMD2<Float>) -> (Int, Int) {
        let drawable = (Int(drawableSize.width.rounded()), Int(drawableSize.height.rounded()))
        guard projection != nil, canvas.x > 0, canvas.y > 0,
              drawable.0 > 0, drawable.1 > 0 else { return drawable }
        // A piece on a wall is drawn once for every display it goes on, so it is
        // the wall that says how large, not the display that happens to be
        // drawing it. Off a wall the two are the same number.
        let asked = wallDemand ?? drawableSize
        let output = (max(1, Int(asked.width.rounded())), max(1, Int(asked.height.rounded())))
        let aspect = Double(canvas.x) / Double(canvas.y)
        let w = Double(output.0), h = Double(output.1)
        let wide = aspect > w / h
        return (max(1, Int((wide ? w : h * aspect).rounded())),
                max(1, Int((wide ? w / aspect : h).rounded())))
    }

    /// One more display the frame is put on, besides the one being drawn in.
    ///
    /// The canvas is drawn once and presented as many times as there are
    /// displays, each with its own placement, so a wall costs one drawing and
    /// one tone-map per beam.
    struct ExtraDisplay {
        let drawable: any CAMetalDrawable
        /// What this display carries, worked out against its own size. Nil
        /// presents the whole canvas straight, as a desk does.
        let placement: ProjectionPlacement?
        /// The layer this display shows in place of the canvas (a window of the
        /// sketch's own, `SketchWindow`). Nil shows the canvas.
        var layer: RenderTarget? = nil
    }

    /// What a display that shows a layer is given this frame: the texture the
    /// layer was drawn into, or an empty one in a frame the sketch drew nothing
    /// into it. A layer holds what this frame drew into it, on the canvas and
    /// in its window alike, so a frame that leaves it alone shows it empty.
    /// Never the texture the handle still names from an earlier frame: that one
    /// is pooled, and may hold another layer's picture by now.
    func presentedTexture(for layer: RenderTarget, drawer: Drawer) -> MTLTexture {
        guard drawer.renderTargets.contains(where: { $0 === layer }), let texture = layer.texture
        else { return blankInput() }
        return texture
    }

    /// What a display is presented this frame: the canvas for a display of a
    /// wall, and its own layer for a window of one.
    func presentSource(layer: RenderTarget?, canvas: MTLTexture, drawer: Drawer) -> MTLTexture {
        layer.map { presentedTexture(for: $0, drawer: drawer) } ?? canvas
    }

    /// Encode and present one frame's worth of recorded geometry: composite into
    /// the linear-float intermediate, then run the present pass to tone-map it into
    /// the drawable.
    ///
    /// - Parameter also: the other displays the same frame goes on. They are
    ///   presented from the same command buffer as the drawing display, so every
    ///   beam of a wall carries the same frame rather than one a step behind.
    /// - Parameter grab: what of this frame is wanted besides showing it (a
    ///   recorder's image, a shared texture), delivered once the GPU is done.
    func render(_ drawer: Drawer, viewport: SIMD2<Float>, in view: MTKView,
                also: [ExtraDisplay] = [], grab: FrameGrabRequest? = nil) {
        replaceSpentQueue()
        if drawer.accumulates {
            renderAccumulating(drawer, viewport: viewport, in: view, also: also, grab: grab)
            return
        }
        var (width, height) = pictureSize(view.drawableSize, canvas: viewport)
        // A frame being handed out is drawn no smaller than the canvas: the take
        // is the canvas, so a window smaller than it shows the frame scaled
        // rather than deciding how sharp the recording is. A larger window keeps
        // its size, and the grab is minified from it.
        if let grab, width < grab.width || height < grab.height {
            (width, height) = (grab.width, grab.height)
        }
        guard width > 0, height > 0, let drawable = view.currentDrawable else { return }

        // The temporal upscaler renders the whole frame at a reduced size and
        // reconstructs the full canvas from the jittered history, so every
        // geometry-side pass below uses the render size; the scaler bridges
        // back to the drawable's full size ahead of the motion blur, the frame
        // filters, and the present. Off, the two sizes are equal and the frame
        // is byte-identical by construction.
        let fxActive = temporalUpscalingActive(drawer)
        let (renderWidth, renderHeight) = fxActive
            ? upscaleInputSize(width: width, height: height,
                               quality: drawer.temporalUpscalingQuality)
            : (width, height)

        // (Re)allocate the cached float geometry targets on a size change. The MSAA
        // target is memoryless (tile-only) unless this frame's canvas pass holds more
        // geometry than tile memory alone can bin; the resolve is sampled by the
        // present pass.
        let storage = attachmentStorage(for: drawer, target: nil)
        if mainSize != (renderWidth, renderHeight) || mainMSAA == nil || mainResolve == nil
            || mainMSAA?.storageMode != storage {
            guard let msaa = makeFloatMSAA(width: renderWidth, height: renderHeight, storage: storage),
                  let resolve = makeFloatResolve(width: renderWidth, height: renderHeight) else { return }
            mainMSAA = msaa; mainResolve = resolve; mainSize = (renderWidth, renderHeight)
        }
        guard let msaa = mainMSAA, let resolve = mainResolve else { return }

        // Block until a vertex-buffer slot frees up, then advance to the next one
        // in the ring, so this frame's upload can't stomp a buffer the GPU is
        // still reading for an in-flight frame. The wait is timed apart from the
        // encode: it is the display's pace rather than work, and counting it as
        // CPU cost pins the number to 1/fps and says nothing (the lesson the
        // frame-time readout already learned).
        profile.resetCounts()
        profile.batches = drawer.batches.count
        let waitStart = CACurrentMediaTime()
        takeFrameSlot()
        let encodeStart = CACurrentMediaTime()
        profile.waitMS = (encodeStart - waitStart) * 1000
        frameIndex = (frameIndex + 1) % MetalRenderer.maxFramesInFlight

        let geomPass = MTLRenderPassDescriptor()
        geomPass.colorAttachments[0].texture = msaa
        geomPass.colorAttachments[0].resolveTexture = resolve
        geomPass.colorAttachments[0].loadAction = .clear
        geomPass.colorAttachments[0].clearColor = drawer.backgroundColor.mtlClearColor
        geomPass.colorAttachments[0].storeAction = .multisampleResolve

        // A 3D camera *or* a depth scene adds a depth attachment, paired to mainMSAA
        // (allocated lazily; a plain 2D sketch never allocates one). Memoryless,
        // cleared to the far plane. Temporal AA additionally resolves the depth
        // (the nearest sample, the front surface) for its reprojection, and motion blur, the
        // upscaler, the lens flare, and the frame interpolator read the same
        // resolve; a frame using none of them attaches no resolve and stays
        // byte-identical.
        let taaActive = temporalAAActive(drawer)
        let blurActive = motionBlurActive(drawer)
        let interpolationActive = frameInterpolationActive(drawer)
        var passDepthFormat: MTLPixelFormat? = nil
        if drawer.usesDepthBuffer {
            if mainDepth?.width != renderWidth || mainDepth?.height != renderHeight
                || mainDepth?.storageMode != storage {
                mainDepth = makeDepthMSAA(width: renderWidth, height: renderHeight, storage: storage)
            }
            if let depth = mainDepth {
                geomPass.depthAttachment.texture = depth
                geomPass.depthAttachment.loadAction = .clear
                geomPass.depthAttachment.clearDepth = CameraDepth.far
                geomPass.depthAttachment.storeAction = .dontCare
                passDepthFormat = depthPixelFormat
                if taaActive || blurActive || fxActive || interpolationActive || lensFlareActive(drawer)
                    || depthOfFieldActive(drawer) || drawer.hasVolumes(for: nil) {
                    if mainDepthResolve?.width != renderWidth || mainDepthResolve?.height != renderHeight {
                        mainDepthResolve = makeDepthResolve(width: renderWidth, height: renderHeight)
                    }
                    if let resolve = mainDepthResolve {
                        geomPass.depthAttachment.resolveTexture = resolve
                        geomPass.depthAttachment.storeAction = .multisampleResolve
                        geomPass.depthAttachment.depthResolveFilter = CameraDepth.nearest
                    }
                }
            }
        }
        // A clipping frame (`withClip` on the canvas) adds a stencil attachment the
        // same lazy way; an unclipped frame allocates none and stays byte-identical.
        let passHasStencil = attachClipStencil(to: geomPass, active: drawer.usesCanvasStencil,
                                               width: renderWidth, height: renderHeight,
                                               storage: storage)

        guard let commandBuffer = makeCommandBuffer(reportingPasses: gpuFailures.hasFailed) else {
            returnFrameSlot()   // nothing encoded; hand the slot back
            return
        }
        // The sky's sun through its clouds, before anything packs the frame's lights
        // (what the last completed bake landed; never a wait, on the live path).
        syncSkySunTransmittance(drawer, blocking: false)
        // Sim steps before the render pass; a step that reads a layer waits for the layers.
        encodeCompute(drawer, into: commandBuffer, part: .beforeLayers)
        prepareVolumes(drawer, into: commandBuffer)  // the clouds' grids, lit, ahead of every pass
        encodeMeshFieldCulling(drawer, into: commandBuffer,
                               viewport: SIMD2<Float>(Float(width), Float(height)))
        // Many lights: cull the frame's light set into the screen tile grid, ahead of
        // everything that shades. Returns nil (and leaves every lit pass inline) for a
        // frame of `OLLIN_MAX_LIGHTS` or fewer.
        _ = encodeLightCull(drawer, into: commandBuffer,
                            renderWidth: renderWidth, renderHeight: renderHeight,
                            frameIndex: frameIndex)
        // Bake the IBL environment maps (once, cached) ahead of the geometry pass, so the
        // mesh fragments can sample them. A no-op when no environment is set.
        _ = resolveIBL(for: drawer.environment, sunLit: drawer.skySunLit, commandBuffer: commandBuffer)
        ensureSheenLUT(for: drawer, commandBuffer: commandBuffer)
        ensureBRDFLUT(for: drawer, commandBuffer: commandBuffer)
        // Shadow depth pass from the casting light, ahead of the geometry pass in the
        // same command buffer (a no-op returning nil when this frame casts no shadow).
        // It shares the mesh vertex buffer the geometry pass uses.
        let meshBuf = meshBuffer(at: frameIndex, for: tracedMeshVertexCount(drawer))
        var renderedShadow = encodeShadowPass(
            drawer, into: commandBuffer, meshBuffer: meshBuf,
            instancedMeshBuffer: drawer.instancedMeshVertices.isEmpty ? nil
                : instancedMeshBuffer(at: frameIndex, for: drawer.instancedMeshVertices.count),
            meshInstanceBuffer: drawer.meshInstances.isEmpty ? nil
                : meshInstanceBuffer(at: frameIndex, for: drawer.meshInstances.count),
            sdf3DGroupBuffer: sdf3DGroupBuffer(at: frameIndex, for: drawer.sdf3DGroups.count),
            sdf3DNodeBuffer: sdf3DNodeBuffer(at: frameIndex, for: drawer.sdf3DNodes.count))

        // Effects layers fill before the main pass (which samples them via drawImage),
        // sharing this frame's geometry buffers. A no-op when the frame used none.
        let buffers = GeometryBuffers(
            triangle: vertexBuffer(at: frameIndex, for: drawer.vertices.count),
            sdf: sdfBuffer(at: frameIndex, for: drawer.sdfInstances.count),
            image: imageBuffer(at: frameIndex, for: drawer.imageVertices.count),
            glyph: glyphBuffer(at: frameIndex, for: drawer.glyphVertices.count),
            point: pointBuffer(at: frameIndex, for: drawer.points.count),
            mesh: meshBuf,
            sdfGroup: sdfGroupBuffer(at: frameIndex, for: drawer.sdfGroups.count),
            sdfNode: sdfNodeBuffer(at: frameIndex, for: drawer.sdfNodes.count),
            sdf3DGroup: sdf3DGroupBuffer(at: frameIndex, for: drawer.sdf3DGroups.count),
            sdf3DNode: sdf3DNodeBuffer(at: frameIndex, for: drawer.sdf3DNodes.count),
            instancedMesh: drawer.instancedMeshVertices.isEmpty ? nil
                : instancedMeshBuffer(at: frameIndex, for: drawer.instancedMeshVertices.count),
            meshInstance: drawer.meshInstances.isEmpty ? nil
                : meshInstanceBuffer(at: frameIndex, for: drawer.meshInstances.count),
            line: drawer.lineVertexCount == 0 ? nil
                : lineBuffer(at: frameIndex, for: drawer.lineVertexCount))
        beginStatefulEncode(drawer)
        // The frame's temporal sub-pixel jitter (zero when neither temporal AA
        // nor the upscaler is on): the live path cycles the sequence by frame
        // count, and every main-canvas 3D pass below carries the same offset so
        // nothing misaligns. A same-frame repeat reads the same frame count, so
        // it re-renders under the same jitter. The upscaler cycles more phases
        // than TAA's 8 (it reconstructs more output pixels per rendered one)
        // and expresses the offsets on the *render* pixel grid.
        let jitterPhases = fxActive
            ? fxJitterPhaseCount(inputWidth: renderWidth, outputWidth: width)
            : 8
        let jitterIndex = Int(frameComputeUniforms.frameCount % UInt32(jitterPhases))
        let taaJitter: SIMD2<Float> = (taaActive || fxActive)
            ? taaJitterNDC(index: jitterIndex, width: renderWidth, height: renderHeight)
            : .zero
        // Global illumination (live): one probe-field update, hysteresis-accumulated
        // into the persistent atlases. Nil when GI isn't active this frame; the
        // carriers' GI branches then stay untaken (byte-identical). Encoded ahead of
        // the effect layers: the field is world-space and frame-wide, so a target
        // drawing 3D samples the same update the main pass does.
        let gi = encodeGIPass(drawer, into: commandBuffer, meshBuffer: meshBuf,
                              accel: renderedShadow.giAccel,
                              geoOffsets: renderedShadow.giGeoOffsets,
                              geoMats: renderedShadow.giGeoMats,
                              supersample: false, pooled: true)
        encodeEffectTargets(drawer, into: commandBuffer, buffers: buffers, pooled: true, gi: gi,
                            shadows: renderedShadow)
        if drawer.environment?.feedsALayer == true {
            // A layer fed to the environment was drawn by the pass above, so its bake
            // comes after it: the scene reflects this frame's layer, not an empty one.
            _ = resolveIBL(for: drawer.environment, sunLit: drawer.skySunLit, commandBuffer: commandBuffer)
        }
        encodeCompute(drawer, into: commandBuffer, part: .afterLayers)
        // The layers are drawn, so the passes from here on find their pictures on the
        // surfaces a traced ray reaches.
        renderedShadow.reflectGeoOffsets = tracedPictureTable(renderedShadow.reflectGeoOffsets,
                                                              into: commandBuffer)

        // Half-res raymarch pre-pass (the `.performance` tier): sphere-trace the fields at half
        // resolution into a sampleable color+depth that the main pass upsamples + composites.
        // `nil` on the full-res tiers or a frame with no fields, so those stay byte-identical.
        // Carries the frame's TAA jitter so a reduced-res field shifts with the meshes.
        let halfResField = makeRaymarchUniforms3D(drawer, viewport: viewport, jitter: taaJitter).flatMap { u3 in
            let fieldLight = resolveFieldLighting(drawer, shadowMap: renderedShadow.twoD,
                                                  shadowCube: renderedShadow.cube,
                                                  shadowAccelPresent: renderedShadow.accel != nil,
                                                  reflectAccelPresent: renderedShadow.reflectAccel != nil,
                                                  gi: gi)
            return encodeRaymarchHalfRes(drawer, into: commandBuffer,
                groupBuffer: buffers.sdf3DGroup, nodeBuffer: buffers.sdf3DNode,
                uniforms3D: u3, lighting: fieldLight.lighting,
                shadowTexture: fieldLight.shadowTexture, shadowCubeTexture: fieldLight.shadowCubeTexture,
                traceAccel: renderedShadow.accel ?? renderedShadow.reflectAccel,
                meshBuffer: buffers.mesh, reflectGeoOffsets: renderedShadow.reflectGeoOffsets,
                giTextures: gi.map { ($0.irradiance, $0.depth, $0.offsets) },
                fullWidth: renderWidth, fullHeight: renderHeight)
        }
        // Half-res field-cast shadow pre-pass (the live RenderQuality path): the point/RT field
        // cast onto meshes is per-pixel-marched, so compute it once at reduced resolution and let
        // the mesh pass sample it. `nil` at the full-res tier / no point-RT caster (inline → byte-identical).
        let halfResFieldShadow = makeRaymarchUniforms3D(drawer, viewport: viewport, jitter: taaJitter).flatMap { u3 -> MTLTexture? in
            var fl = resolveFieldLighting(drawer, shadowMap: renderedShadow.twoD, shadowCube: renderedShadow.cube,
                                          shadowAccelPresent: renderedShadow.accel != nil).lighting
            fl.fieldCasterCount = resolveFieldCasterCount(fl, drawer)
            return encodeFieldShadowHalfRes(drawer, into: commandBuffer, meshBuffer: buffers.mesh,
                groupBuffer: buffers.sdf3DGroup, nodeBuffer: buffers.sdf3DNode,
                uniforms3D: u3, lighting: fl, fullWidth: renderWidth, fullHeight: renderHeight)
        }
        // Deferred ray-traced reflections (live): trace one jittered ray per pixel and
        // temporally accumulate it, so the reflection edges (a pillar's mirror image on a
        // polished floor) converge to anti-aliased instead of staying 1px-hard. Nil when
        // reflections aren't active this frame; the mesh fragments then keep the inline path.
        // At `.performance` the layer renders at half the drawable and the fragments read
        // it scaled, which is where a reflective scene buys back most of its frame time.
        let reflectionScale = resolveReflectionScale(drawer.reflectionQualitySetting)
        let reflectionWidth = max(1, Int((Double(renderWidth) * reflectionScale).rounded()))
        let reflectionHeight = max(1, Int((Double(renderHeight) * reflectionScale).rounded()))
        let deferredReflection = encodeReflectionPass(
            drawer, into: commandBuffer, meshBuffer: meshBuf,
            reflectAccel: renderedShadow.reflectAccel,
            reflectGeoOffsets: renderedShadow.reflectGeoOffsets,
            width: reflectionWidth, height: reflectionHeight, supersample: false, pooled: true,
            gi: gi, taaJitter: taaJitter)
            .map { (texture: $0.traced, guide: $0.guide, scale: Float(reflectionScale)) }
        // Caustics (live): trace this frame's photons through the specular casters,
        // splat them, and temporally resolve the layer the mesh fragments add by
        // screen position. Nil when caustics aren't active this frame; the carriers'
        // branch then stays untaken (byte-identical).
        let caustics = encodeCausticsPass(
            drawer, into: commandBuffer, meshBuffer: meshBuf,
            causticAccel: renderedShadow.causticAccel,
            causticGeoOffsets: renderedShadow.causticGeoOffsets,
            causticGeoMats: renderedShadow.causticGeoMats,
            width: renderWidth, height: renderHeight, supersample: false, pooled: true,
            taaJitter: taaJitter)
        // Contact shadows: march the scene's own depth toward the caster once per
        // frame; the mesh fragments sample the verdict by screen position. nil when
        // inactive (their gate then zeroes, byte-identical). Carries the frame's
        // jitter so the mask stays aligned under temporal AA (the scatter-mask rule).
        let contactShadow = encodeContactShadowPass(
            drawer, into: commandBuffer, meshBuffer: buffers.mesh,
            width: renderWidth, height: renderHeight, taaJitter: taaJitter)
        // The scene behind the glass: the frame drawn once more with every transmissive
        // run left out, for a transmissive surface to read along its refracted direction.
        // nil when the sketch didn't ask, when nothing transmits, or when the reflection
        // trace already covers the same view (its gate then zeroes, byte-identical).
        let sceneBehind = encodeSceneBehindPass(
            drawer, into: commandBuffer, viewport: viewport, buffers: buffers,
            width: renderWidth, height: renderHeight,
            shadowMap: renderedShadow.twoD, shadowCube: renderedShadow.cube,
            shadowAccel: renderedShadow.accel,
            reflectAccel: renderedShadow.reflectAccel,
            reflectGeoOffsets: renderedShadow.reflectGeoOffsets,
            halfResField: halfResField, halfResFieldShadow: halfResFieldShadow,
            contactShadow: contactShadow, gi: gi, caustics: caustics)
        // The ground a wet stroke drags: the frame without its wet strokes. nil,
        // and nothing is drawn twice, when no stroke reads it.
        let strokeGround = encodeStrokeGroundPass(
            drawer, into: commandBuffer, viewport: viewport, buffers: buffers,
            width: renderWidth, height: renderHeight,
            shadowMap: renderedShadow.twoD, shadowCube: renderedShadow.cube,
            shadowAccel: renderedShadow.accel,
            reflectAccel: renderedShadow.reflectAccel,
            reflectGeoOffsets: renderedShadow.reflectGeoOffsets,
            halfResField: halfResField, halfResFieldShadow: halfResFieldShadow,
            contactShadow: contactShadow, gi: gi, caustics: caustics)

        guard let geomEncoder = countedEncoder(commandBuffer, geomPass, caller: "canvas") else {
            returnFrameSlot()   // nothing encoded; hand the slot back
            return
        }
        // Runs off the main actor when the GPU finishes, so it touches only the
        // semaphore and the lock. The GPU's own timestamps are the honest half
        // of the frame split: everything else here is measured on the CPU.
        let plantedHang = armLiveCommit()
        commandBuffer.addCompletedHandler { [frameBoundary, framesInFlight, gpuFrameMS, gpuFailures] buffer in
            // Read the timestamps out first: the command buffer is not `Sendable`,
            // so it must not be captured by the lock's own closure.
            let ms = (buffer.gpuEndTime - buffer.gpuStartTime) * 1000
            gpuFrameMS.withLock { $0 = ms }
            gpuFailures.check(buffer, plantedHang: plantedHang)
            framesInFlight.withLock { $0 -= 1 }
            frameBoundary.signal()
        }

        encode(drawer, viewport: viewport, attachment: SIMD2<Float>(Float(width), Float(height)),
               renderSize: SIMD2<Float>(Float(renderWidth), Float(renderHeight)), into: geomEncoder,
               triangleBuffer: buffers.triangle, sdfBuffer: buffers.sdf,
               imageBuffer: buffers.image, glyphBuffer: buffers.glyph,
               pointBuffer: buffers.point, meshBuffer: buffers.mesh, lineBuffer: buffers.line,
               instancedMeshBuffer: buffers.instancedMesh,
               meshInstanceBuffer: buffers.meshInstance,
                   sdfGroupBuffer: buffers.sdfGroup, sdfNodeBuffer: buffers.sdfNode,
                   sdf3DGroupBuffer: buffers.sdf3DGroup, sdf3DNodeBuffer: buffers.sdf3DNode,
               depthFormat: passDepthFormat, stencil: passHasStencil,
               shadowMap: renderedShadow.twoD,
               shadowCube: renderedShadow.cube,
               shadowAccel: renderedShadow.accel,
               reflectAccel: renderedShadow.reflectAccel,
               reflectGeoOffsets: renderedShadow.reflectGeoOffsets,
               halfResField: halfResField,
               halfResFieldShadow: halfResFieldShadow,
               deferredReflection: deferredReflection,
               contactShadow: contactShadow,
               gi: gi,
               caustics: caustics,
               sceneBehind: sceneBehind,
               strokeGround: strokeGround,
               taaJitter: taaJitter)
        geomEncoder.endEncoding()
        // The hidden layer for the depth of field: the scene drawn once more
        // keeping only what lies behind the first layer, over the pixels the near
        // field covers, after the main pass whose resolved depth it peels against
        // and under the same jitter. nil, and the gather keeps its guess, when
        // nothing reaches into the near field.
        let hiddenLayer = encodeHiddenLayerPass(
            drawer, into: commandBuffer, viewport: viewport, buffers: buffers,
            width: renderWidth, height: renderHeight, firstDepth: mainDepthResolve,
            shadowMap: renderedShadow.twoD, shadowCube: renderedShadow.cube,
            shadowAccel: renderedShadow.accel,
            reflectAccel: renderedShadow.reflectAccel,
            reflectGeoOffsets: renderedShadow.reflectGeoOffsets,
            halfResField: halfResField, halfResFieldShadow: halfResFieldShadow,
            deferredReflection: deferredReflection,
            contactShadow: contactShadow, gi: gi, caustics: caustics,
            sceneBehind: sceneBehind, taaJitter: taaJitter)

        // The subsurface-scattering diffusion (returns `resolve` untouched when no
        // material asked for it), then the temporal-AA accumulation resolve (which
        // returns its input untouched when TAA is off), then the whole-frame
        // postProcess filters, run over the resolved frame before present. TAA sits
        // ahead of the filters so a bloom or grade reads the stabilized frame, not
        // the jittered one.
        let scattered = applySubsurfaceScattering(drawer, resolved: resolve, meshBuffer: meshBuf,
                                                  into: commandBuffer, width: renderWidth, height: renderHeight,
                                                  pooled: true, taaJitter: taaJitter)
        // The volumes, over the finished solids and under everything the frame
        // does to itself after: each temporal sample shifts their start offsets
        // so the resolve averages the march's grain away.
        encodeVolumes(drawer, target: nil, color: scattered, depth: mainDepthResolve,
                      phase: (taaActive || fxActive) ? volumeJitterPhase(jitterIndex) : 0,
                      into: commandBuffer)
        // The temporal upscaler replaces TAA's own resolve when it runs (the
        // scaler *is* the jittered accumulation, and it bridges the render size
        // back to the drawable's full size); otherwise the plain TAA chain.
        let stabilized: MTLTexture
        var blurMover: MTLTexture?
        var blurMoverScale = SIMD2<Float>(1, 1)
        if fxActive, let fx = applyTemporalUpscaling(drawer, resolved: scattered,
                                                     depth: mainDepthResolve,
                                                     meshBuffer: meshBuf, into: commandBuffer,
                                                     inputWidth: renderWidth, inputHeight: renderHeight,
                                                     outputWidth: width, outputHeight: height,
                                                     jitterIndex: jitterIndex) {
            stabilized = fx.output
            blurMover = fx.mover
            blurMoverScale = SIMD2(Float(width) / Float(renderWidth),
                                   Float(height) / Float(renderHeight))
        } else {
            // The mover-velocity pass (nil without TAA + declared movers + history),
            // encoded before the resolve updates the slot's previous view·projection
            // so both reproject through the same matrices.
            let velocity = encodeVelocityPass(drawer, into: commandBuffer, meshBuffer: meshBuf,
                                              width: renderWidth, height: renderHeight)
            stabilized = applyTemporalAA(drawer, resolved: scattered,
                                         depth: taaActive ? mainDepthResolve : nil,
                                         velocity: velocity,
                                         jitter: taaJitter, into: commandBuffer,
                                         width: renderWidth, height: renderHeight)
            blurMover = velocity
        }
        // Motion blur streaks the stabilized frame (after the temporal resolve,
        // so the blur reads settled edges; before the filters, so a bloom or
        // grade reads the streaks). Returns its input untouched when off. Under
        // the upscaler it runs at the full output size, reading the
        // render-resolution depth and mover velocity by normalized coordinates
        // (the mover's pixel values rescaled by `moverScale`).
        // Depth of field goes on the settled frame, after the temporal resolve
        // (its gather is a fixed pattern, so the history has nothing to clean up
        // and the resolve's clamp never fights a blur it did not see) and before
        // the motion blur (a moving defocused shape streaks as one soft shape).
        let focused = applyDepthOfField(drawer, resolved: stabilized, depth: mainDepthResolve,
                                        hidden: hiddenLayer,
                                        into: commandBuffer, width: width, height: height,
                                        pointScale: viewport.y > 0 ? Float(height) / viewport.y : 1,
                                        pooled: true)
        let blurred = applyMotionBlur(drawer, resolved: focused,
                                      depth: blurActive ? mainDepthResolve : nil,
                                      moverVelocity: blurMover, meshBuffer: meshBuf,
                                      into: commandBuffer, width: width, height: height,
                                      pooled: true, moverScale: blurMoverScale)
        // The lens flare, after the blur (a flare is the camera's own light, so
        // the scene's motion never streaks it) and before the filters (so a bloom
        // reads the ghosts as light, which is what they are).
        let flared = applyLensFlare(drawer, resolved: blurred, depth: mainDepthResolve,
                                    into: commandBuffer, width: width, height: height,
                                    pooled: true)
        // The window's frame is as large as the drawable, so its filters are
        // told how many of its texels make a canvas pixel and keep their sizes.
        let filtered = applyFrameFilters(drawer, resolved: flared, width: width, height: height,
                                         scale: viewport.y > 0 ? Double(height) / Double(viewport.y) : 1,
                                         into: commandBuffer, pooled: true)
        // The overlay, over everything the frame did to itself. Untouched when
        // the frame drew none.
        let presented = applyOverlay(drawer, resolved: filtered, viewport: viewport,
                                     buffers: buffers, into: commandBuffer, pooled: true)
        // Frame interpolation keeps this frame back one refresh and shows the
        // frame that belongs between it and the one before. Returns nil (and
        // holds nothing) whenever it is not running, and then the drawable
        // carries the frame just drawn, byte-identically.
        let toPresent = applyFrameInterpolation(drawer, drawn: presented, depth: mainDepthResolve,
                                                upscalerMotion: fxActive ? fxSlot?.motion : nil,
                                                meshBuffer: meshBuf, into: commandBuffer,
                                                inputWidth: renderWidth, inputHeight: renderHeight,
                                                outputWidth: width, outputHeight: height) ?? presented
        if let presentEncoder = countedEncoder(commandBuffer, presentPass(into: drawable.texture), caller: "present") {
            encodePresent(from: toPresent, drawer: drawer, into: presentEncoder, projected: true,
                          alpha: windowAlpha(for: drawer))
            presentEncoder.endEncoding()
        }
        commandBuffer.present(drawable)
        encodeExtraDisplays(also, from: presented, drawer: drawer, into: commandBuffer)
        // The frame grab reads the drawn frame (not a made in-between one), the
        // same picture the other displays of a wall carry.
        if let grab {
            encodeFrameGrab(grab, from: presented, drawer: drawer, into: commandBuffer)
        } else {
            releaseFrameGrabStorage()
        }
        commandBuffer.commit()
        // The encode ends at the commit (the GPU runs on its own clock after it).
        // The GPU time is the last frame the device finished, one or two frames
        // back, which the reader's smoothing hides.
        profile.cpuEncodeMS = (CACurrentMediaTime() - encodeStart) * 1000
        profile.gpuMS = gpuFrameMS.withLock { $0 }
    }

    // MARK: Accumulation surface (noClear)

    /// Live accumulation path: render this frame's geometry onto the persistent
    /// accumulation surface — loading the prior pile unless this frame resets — then
    /// blit the resolved canvas to the drawable to present it. Reuses the
    /// triple-buffer vertex ring and its semaphore exactly like `render`, so the
    /// upload still can't stomp a buffer an in-flight frame is reading.
    private func renderAccumulating(_ drawer: Drawer, viewport: SIMD2<Float>, in view: MTKView,
                                    also: [ExtraDisplay] = [], grab: FrameGrabRequest? = nil) {
        let (width, height) = pictureSize(view.drawableSize, canvas: viewport)
        guard width > 0, height > 0, let drawable = view.currentDrawable else { return }

        profile.resetCounts()
        profile.batches = drawer.batches.count
        let waitStart = CACurrentMediaTime()
        takeFrameSlot()
        let encodeStart = CACurrentMediaTime()
        profile.waitMS = (encodeStart - waitStart) * 1000
        frameIndex = (frameIndex + 1) % MetalRenderer.maxFramesInFlight

        guard let pass = accumulationPass(drawer, width: width, height: height),
              let resolve = accumResolve,
              let commandBuffer = makeCommandBuffer(reportingPasses: gpuFailures.hasFailed) else {
            returnFrameSlot()      // nothing encoded; hand the slot back
            return
        }
        // Clipping works while accumulating too: the stencil is per-frame (cleared
        // each pass) even though the color pile persists.
        let passHasStencil = attachClipStencil(to: pass, active: drawer.usesCanvasStencil,
                                               width: width, height: height,
                                               storage: attachmentStorage(for: drawer, target: nil))
        beginStatefulEncode(drawer)   // the filters' textures and a shader's error start over
        encodeCompute(drawer, into: commandBuffer)   // sim steps before the render pass
        prepareVolumes(drawer, into: commandBuffer)  // the clouds' grids, lit, ahead of every pass
        // The accumulating path culls its own lights too. Even a frame that has none
        // has to make the call, or a lit pass here would read whatever grid the last
        // frame through another path left behind.
        _ = encodeLightCull(drawer, into: commandBuffer, renderWidth: width, renderHeight: height,
                            frameIndex: frameIndex)
        // The ground a wet stroke drags: the pile so far (when this frame keeps it)
        // plus this frame's other marks.
        let strokeGround = encodeStrokeGroundPass(
            drawer, into: commandBuffer, viewport: viewport,
            buffers: GeometryBuffers(
                triangle: vertexBuffer(at: frameIndex, for: drawer.vertices.count),
                sdf: sdfBuffer(at: frameIndex, for: drawer.sdfInstances.count),
                image: imageBuffer(at: frameIndex, for: drawer.imageVertices.count),
                glyph: glyphBuffer(at: frameIndex, for: drawer.glyphVertices.count),
                point: pointBuffer(at: frameIndex, for: drawer.points.count),
                mesh: meshBuffer(at: frameIndex, for: tracedMeshVertexCount(drawer)),
                sdfGroup: sdfGroupBuffer(at: frameIndex, for: drawer.sdfGroups.count),
                sdfNode: sdfNodeBuffer(at: frameIndex, for: drawer.sdfNodes.count),
                sdf3DGroup: sdf3DGroupBuffer(at: frameIndex, for: drawer.sdf3DGroups.count),
                sdf3DNode: sdf3DNodeBuffer(at: frameIndex, for: drawer.sdf3DNodes.count),
                line: lineBuffer(at: frameIndex, for: drawer.lineVertexCount)),
            width: width, height: height,
            pile: pass.colorAttachments[0].loadAction == .load ? accumTarget : nil,
            colorFormat: accumCanvasFormat)
        guard let encoder = countedEncoder(commandBuffer, pass, caller: "canvas (accumulating)") else {
            returnFrameSlot()      // nothing encoded; hand the slot back
            return
        }
        let plantedHang = armLiveCommit()
        commandBuffer.addCompletedHandler { [frameBoundary, framesInFlight, gpuFrameMS, gpuFailures] buffer in
            let ms = (buffer.gpuEndTime - buffer.gpuStartTime) * 1000
            gpuFrameMS.withLock { $0 = ms }
            gpuFailures.check(buffer, plantedHang: plantedHang)
            framesInFlight.withLock { $0 -= 1 }
            frameBoundary.signal()
        }

        encode(drawer, viewport: viewport, attachment: SIMD2<Float>(Float(width), Float(height)), into: encoder,
               triangleBuffer: vertexBuffer(at: frameIndex, for: drawer.vertices.count),
               sdfBuffer: sdfBuffer(at: frameIndex, for: drawer.sdfInstances.count),
               imageBuffer: imageBuffer(at: frameIndex, for: drawer.imageVertices.count),
               glyphBuffer: glyphBuffer(at: frameIndex, for: drawer.glyphVertices.count),
               pointBuffer: pointBuffer(at: frameIndex, for: drawer.points.count),
               meshBuffer: meshBuffer(at: frameIndex, for: tracedMeshVertexCount(drawer)),
               lineBuffer: lineBuffer(at: frameIndex, for: drawer.lineVertexCount),
               sdfGroupBuffer: sdfGroupBuffer(at: frameIndex, for: drawer.sdfGroups.count),
               sdfNodeBuffer: sdfNodeBuffer(at: frameIndex, for: drawer.sdfNodes.count),
               sdf3DGroupBuffer: sdf3DGroupBuffer(at: frameIndex, for: drawer.sdf3DGroups.count),
               sdf3DNodeBuffer: sdf3DNodeBuffer(at: frameIndex, for: drawer.sdf3DNodes.count),
               depthFormat: nil,   // 3D + accumulation isn't supported in M1
               stencil: passHasStencil,
               strokeGround: strokeGround,
               canvasColorFormat: accumCanvasFormat)
        encoder.endEncoding()
        // The filters and then the overlay go over the pile without joining it: what
        // is shown is a copy, and the pile keeps summing. The pile has the window's
        // pixels, so the filters are told how many make a canvas pixel.
        let filtered = applyFrameFilters(
            drawer, overPile: resolve, width: width, height: height,
            scale: viewport.y > 0 ? Double(height) / Double(viewport.y) : 1,
            into: commandBuffer, pooled: true)
        let shown = applyOverlay(
            drawer, resolved: filtered, viewport: viewport,
            buffers: GeometryBuffers(
                triangle: vertexBuffer(at: frameIndex, for: drawer.vertices.count),
                sdf: sdfBuffer(at: frameIndex, for: drawer.sdfInstances.count),
                image: imageBuffer(at: frameIndex, for: drawer.imageVertices.count),
                glyph: glyphBuffer(at: frameIndex, for: drawer.glyphVertices.count),
                point: pointBuffer(at: frameIndex, for: drawer.points.count),
                mesh: meshBuffer(at: frameIndex, for: tracedMeshVertexCount(drawer)),
                sdfGroup: sdfGroupBuffer(at: frameIndex, for: drawer.sdfGroups.count),
                sdfNode: sdfNodeBuffer(at: frameIndex, for: drawer.sdfNodes.count),
                sdf3DGroup: sdf3DGroupBuffer(at: frameIndex, for: drawer.sdf3DGroups.count),
                sdf3DNode: sdf3DNodeBuffer(at: frameIndex, for: drawer.sdf3DNodes.count),
                line: lineBuffer(at: frameIndex, for: drawer.lineVertexCount)),
            into: commandBuffer, pooled: true)

        // Present: tone-map the resolved float pile into the drawable. (The pile
        // itself stays in linear float, so faint samples keep summing next frame.)
        if let presentEncoder = countedEncoder(commandBuffer, presentPass(into: drawable.texture), caller: "present") {
            encodePresent(from: shown, drawer: drawer, into: presentEncoder, projected: true,
                          alpha: windowAlpha(for: drawer))
            presentEncoder.endEncoding()
        }
        commandBuffer.present(drawable)
        encodeExtraDisplays(also, from: shown, drawer: drawer, into: commandBuffer)
        // The pile keeps its size while a grab is armed (resizing it would wipe
        // the drawing), so a grab of an accumulating sketch is the pile brought
        // to the canvas size, sharper or softer as the window is.
        if let grab {
            encodeFrameGrab(grab, from: shown, drawer: drawer, into: commandBuffer)
        } else {
            releaseFrameGrabStorage()
        }
        commandBuffer.commit()
        profile.cpuEncodeMS = (CACurrentMediaTime() - encodeStart) * 1000
        profile.gpuMS = gpuFrameMS.withLock { $0 }
    }

    /// Tone-map the frame into every other display it goes on, each through its
    /// own placement.
    ///
    /// The placement travels with the display rather than being read off the
    /// renderer, which holds the drawing display's own: reading the stored one
    /// would put the same part of the canvas on every beam of the wall.
    private func encodeExtraDisplays(_ displays: [ExtraDisplay], from source: MTLTexture,
                                     drawer: Drawer, into commandBuffer: MTLCommandBuffer) {
        for display in displays {
            // A window of one of the sketch's layers takes that layer, tone-mapped
            // as the canvas is; in a frame that drew nothing into it, the layer
            // is empty and so is its window.
            let shown = presentSource(layer: display.layer, canvas: source, drawer: drawer)
            if let encoder = countedEncoder(commandBuffer,
                                            presentPass(into: display.drawable.texture),
                                            caller: "present") {
                encodePresent(from: shown, drawer: drawer, into: encoder,
                              projected: display.placement != nil, placement: display.placement)
                encoder.endEncoding()
            }
            commandBuffer.present(display.drawable)
        }
    }

    /// The picture a window of `layer` shows, after a headless frame of `drawer`
    /// has been drawn: the layer through the same present pass the window's
    /// drawable gets, read back at the layer's own pixel size: an empty layer
    /// in a frame that drew nothing into it. The headless twin of the window,
    /// which has no drawable to read.
    func layerImage(of layer: RenderTarget, drawer: Drawer) -> CGImage? {
        let source = presentedTexture(for: layer, drawer: drawer)
        let width = layer.pixelWidth, height = layer.pixelHeight
        let bytesPerRow = width * displayBytesPerPixel, byteCount = bytesPerRow * height
        guard let displayTexture = makeDisplayTexture(width: width, height: height),
              let readback = makeReadbackBuffer(byteCount: byteCount),
              let commandBuffer = makeCommandBuffer(reportingPasses: true),
              let encoder = countedEncoder(commandBuffer, presentPass(into: displayTexture),
                                           caller: "present") else { return nil }
        encodePresent(from: source, drawer: drawer, into: encoder)
        encoder.endEncoding()
        guard let blit = commandBuffer.namedBlitEncoder() else { return nil }
        blit.copy(from: displayTexture, sourceSlice: 0, sourceLevel: 0,
                  sourceOrigin: MTLOrigin(x: 0, y: 0, z: 0),
                  sourceSize: MTLSize(width: width, height: height, depth: 1),
                  to: readback, destinationOffset: 0,
                  destinationBytesPerRow: bytesPerRow, destinationBytesPerImage: byteCount)
        blit.endEncoding()
        commandBuffer.commit()
        commandBuffer.waitUntilCompleted()
        guard commandBuffer.status == .completed else { return nil }
        return displayImage(from: readback, width: width, height: height)
    }

    /// Headless accumulation: render this frame's geometry onto the persistent
    /// accumulation surface (load/clear per the drawer) and read the resolved
    /// canvas back as a `CGImage`. The off-screen companion to
    /// `renderAccumulating`, used by the export drivers (still / sequence / video /
    /// GIF) — call it once per frame in order and the pile builds across the run.
    /// Synchronous: waits for the GPU before reading back.
    func accumulatedImage(of drawer: Drawer, viewport: SIMD2<Float>, width: Int, height: Int) -> CGImage? {
        guard let frame = accumulatedFrame(of: drawer, viewport: viewport, width: width, height: height)
        else { return nil }
        return displayImage(from: frame.buffer, width: width, height: height,
                            alpha: .file(transparent: drawer.hasTransparentBackground))
    }

    /// `accumulatedImage(of:…)` stopping one step earlier, at the read-back
    /// buffer. The HDR video writer takes this instead of the image: its frames
    /// are PQ code values, which no `CGImage` color space names, so the bytes
    /// themselves are the only honest form.
    func accumulatedFrame(of drawer: Drawer, viewport: SIMD2<Float>,
                          width: Int, height: Int) -> (buffer: MTLBuffer, bytesPerRow: Int)? {
        if renderScale > 1, !reportedAccumulationScale {
            reportedAccumulationScale = true
            print("Ollin: a piling canvas (noClear) keeps one surface across frames, "
                  + "so it renders at 1x and the render scale does not reach it.")
        }
        lastHeadlessFailure = nil
        if accumExportDisplay?.width != width || accumExportDisplay?.height != height {
            accumExportDisplay = makeDisplayTexture(width: width, height: height)
        }
        guard width > 0, height > 0,
              let pass = accumulationPass(drawer, width: width, height: height),
              let resolve = accumResolve, let display = accumExportDisplay,
              let commandBuffer = makeCommandBuffer() else { return nil }
        // Counted and timed like `renderedFrame`, for the extensions' report.
        profile.resetCounts()
        profile.batches = drawer.batches.count
        let encodeStart = CACurrentMediaTime()
        let passHasStencil = attachClipStencil(to: pass, active: drawer.usesCanvasStencil,
                                               width: width, height: height,
                                               storage: attachmentStorage(for: drawer, target: nil))
        beginStatefulEncode(drawer)   // the filters' textures and a shader's error start over
        encodeCompute(drawer, into: commandBuffer)   // sim steps before the render pass
        prepareVolumes(drawer, into: commandBuffer)  // the clouds' grids, lit, ahead of every pass
        // The ground a wet stroke drags (see the live path).
        let strokeGround = encodeStrokeGroundPass(
            drawer, into: commandBuffer, viewport: viewport,
            buffers: GeometryBuffers(
                triangle: exportVertexBuffer(for: drawer.vertices.count),
                sdf: exportSDFBuffer(for: drawer.sdfInstances.count),
                image: exportImageBuffer(for: drawer.imageVertices.count),
                glyph: exportGlyphBuffer(for: drawer.glyphVertices.count),
                point: exportPointBuffer(for: drawer.points.count),
                mesh: exportMeshBuffer(for: tracedMeshVertexCount(drawer)),
                sdfGroup: exportSDFGroupBuffer(for: drawer.sdfGroups.count),
                sdfNode: exportSDFNodeBuffer(for: drawer.sdfNodes.count),
                sdf3DGroup: exportSDF3DGroupBuffer(for: drawer.sdf3DGroups.count),
                sdf3DNode: exportSDF3DNodeBuffer(for: drawer.sdf3DNodes.count),
                line: exportLineBuffer(for: drawer.lineVertexCount)),
            width: width, height: height,
            pile: pass.colorAttachments[0].loadAction == .load ? accumTarget : nil,
            colorFormat: accumCanvasFormat)
        guard let encoder = countedEncoder(commandBuffer, pass, caller: "canvas (accumulating, headless)") else { return nil }

        encode(drawer, viewport: viewport, attachment: SIMD2<Float>(Float(width), Float(height)), into: encoder,
               triangleBuffer: exportVertexBuffer(for: drawer.vertices.count),
               sdfBuffer: exportSDFBuffer(for: drawer.sdfInstances.count),
               imageBuffer: exportImageBuffer(for: drawer.imageVertices.count),
               glyphBuffer: exportGlyphBuffer(for: drawer.glyphVertices.count),
               pointBuffer: exportPointBuffer(for: drawer.points.count),
               meshBuffer: exportMeshBuffer(for: tracedMeshVertexCount(drawer)),
               lineBuffer: exportLineBuffer(for: drawer.lineVertexCount),
               sdfGroupBuffer: exportSDFGroupBuffer(for: drawer.sdfGroups.count),
               sdfNodeBuffer: exportSDFNodeBuffer(for: drawer.sdfNodes.count),
               sdf3DGroupBuffer: exportSDF3DGroupBuffer(for: drawer.sdf3DGroups.count),
               sdf3DNodeBuffer: exportSDF3DNodeBuffer(for: drawer.sdf3DNodes.count),
               depthFormat: nil,   // 3D + accumulation isn't supported in M1
               stencil: passHasStencil,
               strokeGround: strokeGround,
               canvasColorFormat: accumCanvasFormat)
        encoder.endEncoding()

        // The filters and the overlay over the pile, without joining it (see the live path).
        let filtered = applyFrameFilters(drawer, overPile: resolve, width: width, height: height,
                                         scale: 1, into: commandBuffer, pooled: false)
        let shown = applyOverlay(
            drawer, resolved: filtered, viewport: viewport,
            buffers: GeometryBuffers(
                triangle: exportVertexBuffer(for: drawer.vertices.count),
                sdf: exportSDFBuffer(for: drawer.sdfInstances.count),
                image: exportImageBuffer(for: drawer.imageVertices.count),
                glyph: exportGlyphBuffer(for: drawer.glyphVertices.count),
                point: exportPointBuffer(for: drawer.points.count),
                mesh: exportMeshBuffer(for: tracedMeshVertexCount(drawer)),
                sdfGroup: exportSDFGroupBuffer(for: drawer.sdfGroups.count),
                sdfNode: exportSDFNodeBuffer(for: drawer.sdfNodes.count),
                sdf3DGroup: exportSDF3DGroupBuffer(for: drawer.sdf3DGroups.count),
                sdf3DNode: exportSDF3DNodeBuffer(for: drawer.sdf3DNodes.count),
                line: exportLineBuffer(for: drawer.lineVertexCount)),
            into: commandBuffer, pooled: false)
        // The linear pile itself is what a linear-light export wants (a piling
        // canvas draws no 3D, so it carries no depth).
        let linearCapture = capturesLinearFrame
            ? beginLinearCapture(shown, depth: nil, into: commandBuffer,
                                 width: width, height: height)
            : nil
        // Tone-map the float pile into the sRGB display texture, then read that back.
        if let presentEncoder = countedEncoder(commandBuffer, presentPass(into: display)) {
            encodePresent(from: shown, drawer: drawer, into: presentEncoder,
                          alpha: .file(transparent: drawer.hasTransparentBackground))
            presentEncoder.endEncoding()
        }

        let bytesPerRow = width * displayBytesPerPixel, byteCount = bytesPerRow * height
        guard let readbackBuffer = makeReadbackBuffer(byteCount: byteCount),
              let blit = commandBuffer.namedBlitEncoder() else { return nil }
        blit.copy(from: display, sourceSlice: 0, sourceLevel: 0,
                  sourceOrigin: MTLOrigin(x: 0, y: 0, z: 0),
                  sourceSize: MTLSize(width: width, height: height, depth: 1),
                  to: readbackBuffer, destinationOffset: 0,
                  destinationBytesPerRow: bytesPerRow, destinationBytesPerImage: byteCount)
        blit.endEncoding()
        // A pile cannot be drawn again: the discarded buffer may have
        // deposited part of the frame already.
        guard commitHeadless(commandBuffer, encodeStart: encodeStart) else {
            unrecoveredFailures += 1
            return nil
        }
        if let linearCapture {
            lastLinearFrame = finishLinearCapture(linearCapture, drawer: drawer,
                                                  width: width, height: height)
        }
        return (readbackBuffer, bytesPerRow)
    }

    /// The canvas color format the accumulating encode builds its pipelines
    /// against: nil (the shared linear format) for a half-float pile, the
    /// pile's own format otherwise.
    private var accumCanvasFormat: MTLPixelFormat? {
        accumFormat == linearFormat ? nil : accumFormat
    }

    /// Wipe the accumulated canvas on the next accumulating frame — for a live
    /// reload, so a freshly swapped-in sketch starts from a clean surface rather
    /// than inheriting the previous sketch's pile (the fresh-restart reload model).
    func resetAccumulation() { accumNeedsClear = true }

    /// Build the render pass for one accumulation frame, (re)allocating the
    /// persistent target on a size change and choosing load vs clear. The frame
    /// clears (to the background color) only when the target was just (re)allocated
    /// or the sketch called `background(_:)` this frame; otherwise it loads the
    /// accumulated pile. Always resolves to `accumResolve` and stores the samples
    /// back so they persist to the next frame.
    private func accumulationPass(_ drawer: Drawer, width: Int, height: Int) -> MTLRenderPassDescriptor? {
        let format = drawer.accumulationPrecision.pixelFormat
        if accumSize != (width, height) || accumTarget == nil || accumResolve == nil
            || accumFormat != format {
            // The MSAA target is `.private` (never memoryless) so its samples
            // persist across frames; both it and the resolve are linear float so
            // faint additive samples accumulate without quantizing away. A change
            // of precision starts a fresh pile, as a change of size does.
            guard let msaa = makeFloatMSAA(width: width, height: height, storage: .private, format: format),
                  let resolve = makeFloatResolve(width: width, height: height, format: format) else { return nil }
            accumTarget = msaa
            accumResolve = resolve
            accumSize = (width, height)
            accumFormat = format
            accumNeedsClear = true         // fresh memory: clear before the first load
        }
        guard let msaa = accumTarget, let resolve = accumResolve else { return nil }

        let reset = accumNeedsClear || drawer.backgroundSetThisFrame
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = msaa
        pass.colorAttachments[0].resolveTexture = resolve
        pass.colorAttachments[0].loadAction = reset ? .clear : .load
        pass.colorAttachments[0].clearColor = drawer.backgroundColor.mtlClearColor
        pass.colorAttachments[0].storeAction = .storeAndMultisampleResolve
        accumNeedsClear = false
        return pass
    }

    /// How many bytes one pixel of the display texture takes: four for the 8-bit
    /// sRGB drawable, eight for the float one a wide-gamut or HDR sketch
    /// presents into.
    var displayBytesPerPixel: Int { pixelFormat == .rgba16Float ? 8 : 4 }

    /// The read-back display bytes as a `CGImage`, in whatever form the present
    /// pass left them. The 8-bit path is untouched; a float display texture
    /// comes back as half-float components tagged extended-linear Display P3,
    /// so the wide gamut (and, in an `extended` frame, the values above 1)
    /// survive into the image. `alpha` is the mode the present ran with: an
    /// opaque frame keeps the tag it always had, and a see-through one
    /// (`Drawer.hasTransparentBackground`) is tagged with its coverage, straight
    /// for an export's 8-bit bytes and premultiplied for a grab's, so a PNG or a
    /// ProRes 4444 clip carries the transparency. Float components are
    /// premultiplied in either mode: at half precision a faint fill keeps its
    /// levels that way.
    func displayImage(from buffer: MTLBuffer, width: Int, height: Int,
                      alpha: PresentAlpha = .opaque) -> CGImage? {
        pixelFormat == .rgba16Float
            ? MetalRenderer.cgImage(fromRGBA16Float: buffer, width: width, height: height,
                                    transparent: alpha != .opaque)
            : MetalRenderer.cgImage(fromBGRA8: buffer, width: width, height: height,
                                    alpha: alpha)
    }

    /// Build a BGRA8 `CGImage` from a shared buffer of `width*height*4` bytes
    /// (the resolved-texture read-back layout), opaque unless `alpha` says the
    /// alpha byte is real coverage, beside straight color or under
    /// premultiplied color. Shared by `image(of:)` and the accumulation
    /// read-back paths.
    private static func cgImage(fromBGRA8 buffer: MTLBuffer, width: Int, height: Int,
                                alpha mode: PresentAlpha) -> CGImage? {
        let bytesPerRow = width * 4, byteCount = bytesPerRow * height
        guard let provider = frameDataProvider(copying: buffer.contents(), byteCount: byteCount) else { return nil }
        let alpha: CGImageAlphaInfo = switch mode {
        case .opaque: .noneSkipFirst
        case .premultiplied: .premultipliedFirst
        case .straight: .first
        }
        let bitmapInfo = CGBitmapInfo(rawValue: alpha.rawValue
                                      | CGBitmapInfo.byteOrder32Little.rawValue)
        return CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
                       bytesPerRow: bytesPerRow, space: CGColorSpaceCreateDeviceRGB(),
                       bitmapInfo: bitmapInfo, provider: provider, decode: nil,
                       shouldInterpolate: false, intent: .defaultIntent)
    }

    /// Build an opaque half-float `CGImage` from a shared buffer of
    /// `width*height*8` bytes, tagged **extended-linear Display P3**: the space
    /// the wide-gamut present pass writes. Extended-linear is what carries a
    /// component above 1.0, so an `extended` frame's highlights are still in
    /// here; writing it to a PNG or HEIC is where they meet the file format's
    /// own ceiling.
    private static func cgImage(fromRGBA16Float buffer: MTLBuffer, width: Int, height: Int,
                                transparent: Bool) -> CGImage? {
        let bytesPerRow = width * 8, byteCount = bytesPerRow * height
        guard let provider = frameDataProvider(copying: buffer.contents(), byteCount: byteCount),
              let space = CGColorSpace(name: CGColorSpace.extendedLinearDisplayP3) else { return nil }
        let alpha: CGImageAlphaInfo = transparent ? .premultipliedLast : .noneSkipLast
        let bitmapInfo = CGBitmapInfo(rawValue: CGBitmapInfo.floatComponents.rawValue
                                      | CGBitmapInfo.byteOrder16Little.rawValue
                                      | alpha.rawValue)
        return CGImage(width: width, height: height, bitsPerComponent: 16, bitsPerPixel: 64,
                       bytesPerRow: bytesPerRow, space: space,
                       bitmapInfo: bitmapInfo, provider: provider, decode: nil,
                       shouldInterpolate: false, intent: .defaultIntent)
    }

    /// Render `drawer`'s geometry off-screen to a `CGImage` of `width`×`height`
    /// pixels — same pipeline, MSAA, and blending as on-screen — for frame export
    /// (PNG, and later PNG sequences for video). Headless: needs no view or
    /// window. Synchronous: waits for the GPU before reading back.
    func image(of drawer: Drawer, viewport: SIMD2<Float>, width: Int, height: Int) -> CGImage? {
        guard let frame = renderedFrame(of: drawer, viewport: viewport, width: width, height: height)
        else { return nil }
        return displayImage(from: frame.buffer, width: width, height: height,
                            alpha: .file(transparent: drawer.hasTransparentBackground))
    }

    /// `image(of:…)` stopping at the read-back buffer instead of building an
    /// image (see `accumulatedFrame` for why the HDR video writer needs this).
    ///
    /// A frame the GPU throws away is drawn again, up to `headlessRedraws`
    /// times, when its picture builds on nothing carried from the frame
    /// before (`canRedraw`), with the temporal histories started fresh; past
    /// that, or for a frame that does carry something, it comes back nil and
    /// `lastHeadlessFailure` says why.
    func renderedFrame(of drawer: Drawer, viewport: SIMD2<Float>,
                       width outWidth: Int, height outHeight: Int) -> (buffer: MTLBuffer, bytesPerRow: Int)? {
        var attempt = 0
        while true {
            lastHeadlessFailure = nil
            if let frame = renderedFrameOnce(of: drawer, viewport: viewport, width: outWidth, height: outHeight) {
                return frame
            }
            guard let failure = lastHeadlessFailure else { return nil }
            guard attempt < MetalRenderer.headlessRedraws, canRedraw(drawer) else {
                unrecoveredFailures += 1
                return nil
            }
            attempt += 1
            gpuFailures.note(failure + "; the frame was drawn again")
            forgetHistoriesForRedraw()
        }
    }

    private func renderedFrameOnce(of drawer: Drawer, viewport: SIMD2<Float>,
                                   width outWidth: Int, height outHeight: Int) -> (buffer: MTLBuffer, bytesPerRow: Int)? {
        guard outWidth > 0, outHeight > 0 else { return nil }
        // The export supersample (`--render-scale`): the geometry is drawn `scale`
        // times across the canvas and averaged back down before the picture-side
        // chain (motion blur, the flare, the frame filters, the tone map), which
        // stays at canvas size and therefore reads exactly as it does at 1x. The
        // viewport is still in canvas units, so this is a sampling rate rather
        // than a size: the sketch draws in the same canvas either way.
        let scale = supersampleScale(width: outWidth, height: outHeight)
        let width = outWidth * scale, height = outHeight * scale

        // Headless renders count and time too, so a test and an export read the
        // same profile the live window reports, handed to the extensions by the
        // drive after each render (`OllinApp.reportHeadlessFrame`).
        profile.resetCounts()
        profile.batches = drawer.batches.count
        let encodeStart = CACurrentMediaTime()

        // Float MSAA target + float resolve for the geometry, plus an sRGB display
        // texture the present pass tone-maps into and we read back.
        let storage = attachmentStorage(for: drawer, target: nil)
        guard let msaaTexture = makeFloatMSAA(width: width, height: height, storage: storage),
              let resolveTexture = makeFloatResolve(width: width, height: height),
              let displayTexture = makeDisplayTexture(width: outWidth, height: outHeight) else { return nil }

        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = msaaTexture
        pass.colorAttachments[0].resolveTexture = resolveTexture
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].clearColor = drawer.backgroundColor.mtlClearColor
        pass.colorAttachments[0].storeAction = .multisampleResolve

        // A 3D camera or a depth scene adds a freshly allocated depth attachment, in
        // the pass's storage, so the headless/snapshot path z-tests exactly like the
        // live window.
        // Motion blur and the lens flare additionally resolve the depth (the nearest sample, the
        // front surface, the live path's rule) for the velocity fill and for reading
        // how much of a source the camera can see; a frame using neither attaches no
        // resolve and stays byte-identical.
        var passDepthFormat: MTLPixelFormat? = nil
        var sceneDepthResolve: MTLTexture? = nil
        if drawer.usesDepthBuffer, let depth = makeDepthMSAA(width: width, height: height, storage: storage) {
            pass.depthAttachment.texture = depth
            pass.depthAttachment.loadAction = .clear
            pass.depthAttachment.clearDepth = CameraDepth.far
            pass.depthAttachment.storeAction = .dontCare
            passDepthFormat = depthPixelFormat
            // Slow motion out of made frames reads the same resolved depth the
            // blur and the flare do, so it joins them rather than adding a pass.
            if motionBlurActive(drawer) || lensFlareActive(drawer) || exportMadeFrames
                || capturesLinearFrame || depthOfFieldActive(drawer) || drawer.hasVolumes(for: nil),
               let resolve = makeDepthResolve(width: width, height: height) {
                pass.depthAttachment.resolveTexture = resolve
                pass.depthAttachment.storeAction = .multisampleResolve
                pass.depthAttachment.depthResolveFilter = CameraDepth.nearest
                sceneDepthResolve = resolve
            }
        }
        // A clipping frame adds a stencil attachment, so exports clip like the window.
        let passHasStencil = attachClipStencil(to: pass, active: drawer.usesCanvasStencil,
                                               width: width, height: height, storage: storage)

        let bytesPerRow = outWidth * displayBytesPerPixel
        let byteCount = bytesPerRow * outHeight

        guard let readback = makeReadbackBuffer(byteCount: byteCount),
              let commandBuffer = makeCommandBuffer() else { return nil }
        // Path-traced export (`--path-traced`, headless only): trace the whole mesh
        // scene first, in its own completed command buffers, so the composite in the
        // geometry pass reads finished textures and the frame's own shadow pass can
        // safely re-fill the accel/offsets rings the trace used. nil = pure raster.
        // The sky's sun through its clouds, before anything packs the frame's lights:
        // a headless frame bakes the sky and waits, so the share is this frame's own.
        syncSkySunTransmittance(drawer, blocking: true)
        let pathTraced = encodePathTracePass(drawer, width: width, height: height)
        // Sim steps before the render pass; a step that reads a layer waits for the layers.
        encodeCompute(drawer, into: commandBuffer, part: .beforeLayers)
        prepareVolumes(drawer, into: commandBuffer)  // the clouds' grids, lit, ahead of every pass
        encodeMeshFieldCulling(drawer, into: commandBuffer,
                               viewport: SIMD2<Float>(Float(width), Float(height)))
        _ = encodeLightCull(drawer, into: commandBuffer, renderWidth: width, renderHeight: height,
                            frameIndex: nil)
        // Export blocks on a remote-environment download so the exported frame is full-res.
        _ = resolveIBL(for: drawer.environment, sunLit: drawer.skySunLit, commandBuffer: commandBuffer, blocking: true)
        ensureSheenLUT(for: drawer, commandBuffer: commandBuffer)
        ensureBRDFLUT(for: drawer, commandBuffer: commandBuffer)
        // Shadow depth pass (nil when this frame casts no shadow), sharing the export
        // mesh buffer; so the headless/snapshot path shadows exactly like the window.
        let meshBuf = exportMeshBuffer(for: tracedMeshVertexCount(drawer))
        var renderedShadow = encodeShadowPass(
            drawer, into: commandBuffer, meshBuffer: meshBuf,
            instancedMeshBuffer: drawer.instancedMeshVertices.isEmpty ? nil
                : exportInstancedMeshBuffer(for: drawer.instancedMeshVertices.count),
            meshInstanceBuffer: drawer.meshInstances.isEmpty ? nil
                : exportMeshInstanceBuffer(for: drawer.meshInstances.count),
            sdf3DGroupBuffer: exportSDF3DGroupBuffer(for: drawer.sdf3DGroups.count),
            sdf3DNodeBuffer: exportSDF3DNodeBuffer(for: drawer.sdf3DNodes.count))

        // Effects layers fill before the main pass, sharing the export buffers, so
        // the headless/snapshot path renders targets exactly like the window.
        let buffers = GeometryBuffers(
            triangle: exportVertexBuffer(for: drawer.vertices.count),
            sdf: exportSDFBuffer(for: drawer.sdfInstances.count),
            image: exportImageBuffer(for: drawer.imageVertices.count),
            glyph: exportGlyphBuffer(for: drawer.glyphVertices.count),
            point: exportPointBuffer(for: drawer.points.count),
            mesh: meshBuf,
            sdfGroup: exportSDFGroupBuffer(for: drawer.sdfGroups.count),
            sdfNode: exportSDFNodeBuffer(for: drawer.sdfNodes.count),
            sdf3DGroup: exportSDF3DGroupBuffer(for: drawer.sdf3DGroups.count),
            sdf3DNode: exportSDF3DNodeBuffer(for: drawer.sdf3DNodes.count),
            instancedMesh: drawer.instancedMeshVertices.isEmpty ? nil
                : exportInstancedMeshBuffer(for: drawer.instancedMeshVertices.count),
            meshInstance: drawer.meshInstances.isEmpty ? nil
                : exportMeshInstanceBuffer(for: drawer.meshInstances.count),
            line: drawer.lineVertexCount == 0 ? nil
                : exportLineBuffer(for: drawer.lineVertexCount))
        beginStatefulEncode(drawer)
        // Global illumination, historyless: the volume fits this frame's own bounds and
        // K whole trace+blend iterations converge the field within the frame (seed = the
        // iteration index), so the result is a pure function of the frame: byte-stable
        // snapshots, flicker-free video, and an export beside a running window can't
        // double-step the live accumulation. Ahead of the effect layers, so a target
        // drawing 3D samples the converged field.
        let gi = encodeGIPass(drawer, into: commandBuffer, meshBuffer: meshBuf,
                              accel: renderedShadow.giAccel,
                              geoOffsets: renderedShadow.giGeoOffsets,
                              geoMats: renderedShadow.giGeoMats,
                              supersample: true, pooled: false)
        encodeEffectTargets(drawer, into: commandBuffer, buffers: buffers, pooled: false, gi: gi,
                            shadows: renderedShadow)
        if drawer.environment?.feedsALayer == true {
            _ = resolveIBL(for: drawer.environment, sunLit: drawer.skySunLit, commandBuffer: commandBuffer,
                           blocking: true)
        }
        encodeCompute(drawer, into: commandBuffer, part: .afterLayers)
        // The layers are drawn, so the passes from here on find their pictures on the
        // surfaces a traced ray reaches.
        renderedShadow.reflectGeoOffsets = tracedPictureTable(renderedShadow.reflectGeoOffsets,
                                                              into: commandBuffer)

        // Half-res raymarch pre-pass: honors the resolution tier on export too, so an
        // explicit `.performance`/`.default` raymarch quality downscales here as it does live.
        // At `.detail` (the export default) the scale is 1 and this is nil (full resolution).
        let halfResField = makeRaymarchUniforms3D(drawer, viewport: viewport).flatMap { u3 in
            let fieldLight = resolveFieldLighting(drawer, shadowMap: renderedShadow.twoD,
                                                  shadowCube: renderedShadow.cube,
                                                  shadowAccelPresent: renderedShadow.accel != nil,
                                                  reflectAccelPresent: renderedShadow.reflectAccel != nil,
                                                  gi: gi)
            return encodeRaymarchHalfRes(drawer, into: commandBuffer,
                groupBuffer: buffers.sdf3DGroup, nodeBuffer: buffers.sdf3DNode,
                uniforms3D: u3, lighting: fieldLight.lighting,
                shadowTexture: fieldLight.shadowTexture, shadowCubeTexture: fieldLight.shadowCubeTexture,
                traceAccel: renderedShadow.accel ?? renderedShadow.reflectAccel,
                meshBuffer: buffers.mesh, reflectGeoOffsets: renderedShadow.reflectGeoOffsets,
                giTextures: gi.map { ($0.irradiance, $0.depth, $0.offsets) },
                fullWidth: width, fullHeight: height)
        }
        // Half-res field-cast shadow pre-pass: same tier gating as the raymarch one. `.detail`
        // (the export default) → scale 1 → nil → the mesh marches inline full-res → byte-identical.
        let halfResFieldShadow = makeRaymarchUniforms3D(drawer, viewport: viewport).flatMap { u3 -> MTLTexture? in
            var fl = resolveFieldLighting(drawer, shadowMap: renderedShadow.twoD, shadowCube: renderedShadow.cube,
                                          shadowAccelPresent: renderedShadow.accel != nil).lighting
            fl.fieldCasterCount = resolveFieldCasterCount(fl, drawer)
            return encodeFieldShadowHalfRes(drawer, into: commandBuffer, meshBuffer: buffers.mesh,
                groupBuffer: buffers.sdf3DGroup, nodeBuffer: buffers.sdf3DNode,
                uniforms3D: u3, lighting: fl, fullWidth: width, fullHeight: height)
        }
        // Deferred ray-traced reflections, historyless: N deterministic jittered rays
        // averaged within this one frame, so a single export is anti-aliased with no
        // warmup, a video export can't flicker, and an export beside a running window
        // never double-steps the on-screen accumulation.
        // Encoded once, outside any TAA sample loop (it is already supersampled
        // internally; the composite reads it at most half a pixel off, which the
        // average absorbs).
        // The same tier the live path reads. An export resolves `.default` to `.detail`, so
        // an exported frame and a snapshot render the layer full size and are never
        // downscaled; only a frame that explicitly asked for `.performance` is halved.
        let reflectionScale = resolveReflectionScale(drawer.reflectionQualitySetting)
        let reflectionWidth = max(1, Int((Double(width) * reflectionScale).rounded()))
        let reflectionHeight = max(1, Int((Double(height) * reflectionScale).rounded()))
        let deferredReflection = encodeReflectionPass(
            drawer, into: commandBuffer, meshBuffer: meshBuf,
            reflectAccel: renderedShadow.reflectAccel,
            reflectGeoOffsets: renderedShadow.reflectGeoOffsets,
            width: reflectionWidth, height: reflectionHeight, supersample: true, pooled: false,
            gi: gi)
            .map { (texture: $0.traced, guide: $0.guide, scale: Float(reflectionScale)) }
        // Caustics, historyless: uniform emission at the export budget, no history
        // slot touched, so a single export is a pure function of the frame and an
        // export beside a running window never steps the on-screen adaptation.
        let caustics = encodeCausticsPass(
            drawer, into: commandBuffer, meshBuffer: meshBuf,
            causticAccel: renderedShadow.causticAccel,
            causticGeoOffsets: renderedShadow.causticGeoOffsets,
            causticGeoMats: renderedShadow.causticGeoMats,
            width: width, height: height, supersample: true, pooled: false)
        // Contact shadows, encoded once outside any TAA sample loop (the deferred-
        // reflection rule: the mask is screen-space and unjittered; a jittered
        // composite reads it at most half a pixel off, which the average absorbs).
        let contactShadow = encodeContactShadowPass(
            drawer, into: commandBuffer, meshBuffer: buffers.mesh,
            width: width, height: height)
        // The scene behind the glass, encoded once outside any TAA sample loop for the
        // same reason the contact mask is: it is screen-space and unjittered, and a
        // jittered composite reads it at most half a pixel off.
        let sceneBehind = encodeSceneBehindPass(
            drawer, into: commandBuffer, viewport: viewport, buffers: buffers,
            width: width, height: height,
            shadowMap: renderedShadow.twoD, shadowCube: renderedShadow.cube,
            shadowAccel: renderedShadow.accel,
            reflectAccel: renderedShadow.reflectAccel,
            reflectGeoOffsets: renderedShadow.reflectGeoOffsets,
            halfResField: halfResField, halfResFieldShadow: halfResFieldShadow,
            contactShadow: contactShadow, gi: gi, caustics: caustics,
            pathTraced: pathTraced)
        // The ground a wet stroke drags, once outside the sample loop like the
        // scene behind the glass: screen-space and unjittered.
        let strokeGround = encodeStrokeGroundPass(
            drawer, into: commandBuffer, viewport: viewport, buffers: buffers,
            width: width, height: height,
            shadowMap: renderedShadow.twoD, shadowCube: renderedShadow.cube,
            shadowAccel: renderedShadow.accel,
            reflectAccel: renderedShadow.reflectAccel,
            reflectGeoOffsets: renderedShadow.reflectGeoOffsets,
            halfResField: halfResField, halfResFieldShadow: halfResFieldShadow,
            contactShadow: contactShadow, gi: gi, caustics: caustics,
            pathTraced: pathTraced)

        // Temporal AA, historyless: render the geometry N times under the fixed
        // jitter sequence and average within this one frame, the deterministic
        // within-frame equivalent of the live accumulation (the deferred-reflection
        // precedent), so a single export is anti-aliased with no warmup, a video
        // can't flicker, and two renders of one frame are byte-identical. The
        // pre-passes above (shadows, GI, effect layers, sims) run once: they are
        // viewpoint-fixed or world-space, and only the camera's rasterization
        // jitters. TAA off (or no camera) takes the single-sample path unchanged.
        // A sketch that asked for temporal *upscaling* supersamples here too: an
        // export never upscales (it renders full-resolution), and the supersample
        // is the deterministic full-quality equivalent of the live scaler.
        let taaSamples = headlessTemporalAAActive(drawer) ? resolveTAASamples() : 1
        let drawn: MTLTexture
        if taaSamples > 1,
           var accFront = makeFloatResolve(width: width, height: height),
           var accBack = makeFloatResolve(width: width, height: height) {
            clearFloatTexture(accFront, color: MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0),
                              into: commandBuffer)
            for s in 0..<taaSamples {
                let jitter = taaJitterNDC(index: s, width: width, height: height)
                guard let encoder = countedEncoder(commandBuffer, pass, caller: "canvas (headless)") else { return nil }
                encode(drawer, viewport: viewport, attachment: SIMD2<Float>(Float(width), Float(height)), into: encoder,
                       triangleBuffer: buffers.triangle, sdfBuffer: buffers.sdf,
                       imageBuffer: buffers.image, glyphBuffer: buffers.glyph,
                       pointBuffer: buffers.point, meshBuffer: buffers.mesh, lineBuffer: buffers.line,
               instancedMeshBuffer: buffers.instancedMesh,
               meshInstanceBuffer: buffers.meshInstance,
                       sdfGroupBuffer: buffers.sdfGroup, sdfNodeBuffer: buffers.sdfNode,
                       sdf3DGroupBuffer: buffers.sdf3DGroup, sdf3DNodeBuffer: buffers.sdf3DNode,
                       depthFormat: passDepthFormat, stencil: passHasStencil,
                       shadowMap: renderedShadow.twoD,
                       shadowCube: renderedShadow.cube,
                       shadowAccel: renderedShadow.accel,
                       reflectAccel: renderedShadow.reflectAccel,
                       reflectGeoOffsets: renderedShadow.reflectGeoOffsets,
                       halfResField: halfResField,
                       halfResFieldShadow: halfResFieldShadow,
                       deferredReflection: deferredReflection,
                       contactShadow: contactShadow,
                       gi: gi,
                       caustics: caustics,
                       pathTraced: pathTraced,
                       sceneBehind: sceneBehind,
                       strokeGround: strokeGround,
                       taaJitter: jitter,
                       taaPass: (s, taaSamples))
                encoder.endEncoding()
                let scattered = applySubsurfaceScattering(drawer, resolved: resolveTexture,
                                                          meshBuffer: meshBuf, into: commandBuffer,
                                                          width: width, height: height,
                                                          pooled: false, taaJitter: jitter)
                encodeVolumes(drawer, target: nil, color: scattered, depth: sceneDepthResolve,
                              phase: volumeJitterPhase(s), into: commandBuffer)
                // acc += sample / N (ping-ponged; a linear-light mean, unbiased).
                encodeEffectFragment("ollin_fx_weighted_sum", inputs: [accFront, scattered],
                                     output: accBack,
                                     params: [SIMD4(1 / Float(taaSamples), 0, 0, 0)],
                                     into: commandBuffer)
                swap(&accFront, &accBack)
            }
            // The hidden layer for the depth of field: the scene drawn once more
            // keeping only what lies behind the first layer, over the pixels the near
            // field covers, after the main pass whose resolved depth it peels against
            // and under the same jitter. nil, and the gather keeps its guess, when
            // nothing reaches into the near field.
            let hiddenLayer = encodeHiddenLayerPass(
                drawer, into: commandBuffer, viewport: viewport, buffers: buffers,
                width: width, height: height, firstDepth: sceneDepthResolve,
                shadowMap: renderedShadow.twoD, shadowCube: renderedShadow.cube,
                shadowAccel: renderedShadow.accel,
                reflectAccel: renderedShadow.reflectAccel,
                reflectGeoOffsets: renderedShadow.reflectGeoOffsets,
                halfResField: halfResField, halfResFieldShadow: halfResFieldShadow,
                deferredReflection: deferredReflection,
                contactShadow: contactShadow, gi: gi, caustics: caustics,
                pathTraced: pathTraced,
                sceneBehind: sceneBehind, taaJitter: taaJitterNDC(index: taaSamples - 1, width: width, height: height))
            // Down to the canvas first (nothing at all at scale 1), so everything
            // below measures in canvas pixels exactly as it does at 1x.
            let sampled = encodeSupersampleResolve(accFront, scale: scale,
                                                   width: outWidth, height: outHeight,
                                                   into: commandBuffer)
            // Motion blur streaks the supersampled average (the live path's
            // after-TAA slot); the depth resolve holds the last jittered pass's
            // depth, at most half a pixel off, which the average's own tolerance
            // already accepts. Untouched when the blur is off.
            // A traced frame came through the camera's lens already (the trace
            // follows the rays through the opening), so the canvas pass stands down
            // rather than blur the blur.
            let focused = pathTraced != nil
                ? sampled
                : applyDepthOfField(drawer, resolved: sampled, depth: sceneDepthResolve,
                                    hidden: hiddenLayer,
                                    into: commandBuffer, width: outWidth, height: outHeight,
                                    pointScale: 1, pooled: false)
            let blurred = applyMotionBlur(drawer, resolved: focused, depth: sceneDepthResolve,
                                          moverVelocity: nil, meshBuffer: meshBuf,
                                          into: commandBuffer, width: outWidth, height: outHeight,
                                          pooled: false)
            // The flare goes on the averaged frame, not into each jittered pass,
            // so it is added once and reads the same as it does live.
            let flared = applyLensFlare(drawer, resolved: blurred, depth: sceneDepthResolve,
                                        into: commandBuffer, width: outWidth, height: outHeight,
                                        pooled: false)
            drawn = applyFrameFilters(drawer, resolved: flared, width: outWidth, height: outHeight,
                                      into: commandBuffer, pooled: false)
        } else {
            guard let encoder = countedEncoder(commandBuffer, pass, caller: "canvas (headless supersample)") else { return nil }
            encode(drawer, viewport: viewport, attachment: SIMD2<Float>(Float(width), Float(height)), into: encoder,
                   triangleBuffer: buffers.triangle, sdfBuffer: buffers.sdf,
                   imageBuffer: buffers.image, glyphBuffer: buffers.glyph,
                   pointBuffer: buffers.point, meshBuffer: buffers.mesh, lineBuffer: buffers.line,
               instancedMeshBuffer: buffers.instancedMesh,
               meshInstanceBuffer: buffers.meshInstance,
                       sdfGroupBuffer: buffers.sdfGroup, sdfNodeBuffer: buffers.sdfNode,
                       sdf3DGroupBuffer: buffers.sdf3DGroup, sdf3DNodeBuffer: buffers.sdf3DNode,
                   depthFormat: passDepthFormat, stencil: passHasStencil,
                   shadowMap: renderedShadow.twoD,
                   shadowCube: renderedShadow.cube,
                   shadowAccel: renderedShadow.accel,
                   reflectAccel: renderedShadow.reflectAccel,
                   reflectGeoOffsets: renderedShadow.reflectGeoOffsets,
                   halfResField: halfResField,
                   halfResFieldShadow: halfResFieldShadow,
                   deferredReflection: deferredReflection,
                   contactShadow: contactShadow,
                   gi: gi,
                   caustics: caustics,
                   pathTraced: pathTraced,
                   sceneBehind: sceneBehind,
                   strokeGround: strokeGround)
            encoder.endEncoding()
            // The hidden layer for the depth of field: the scene drawn once more
            // keeping only what lies behind the first layer, over the pixels the near
            // field covers, after the main pass whose resolved depth it peels against
            // and under the same jitter. nil, and the gather keeps its guess, when
            // nothing reaches into the near field.
            let hiddenLayer = encodeHiddenLayerPass(
                drawer, into: commandBuffer, viewport: viewport, buffers: buffers,
                width: width, height: height, firstDepth: sceneDepthResolve,
                shadowMap: renderedShadow.twoD, shadowCube: renderedShadow.cube,
                shadowAccel: renderedShadow.accel,
                reflectAccel: renderedShadow.reflectAccel,
                reflectGeoOffsets: renderedShadow.reflectGeoOffsets,
                halfResField: halfResField, halfResFieldShadow: halfResFieldShadow,
                deferredReflection: deferredReflection,
                contactShadow: contactShadow, gi: gi, caustics: caustics,
                pathTraced: pathTraced,
                sceneBehind: sceneBehind, taaJitter: .zero)

            // Tone-map the resolved float frame (after the subsurface-scattering
            // diffusion, the motion blur, and the whole-frame postProcess filters)
            // into the sRGB display texture.
            let scattered = applySubsurfaceScattering(drawer, resolved: resolveTexture, meshBuffer: meshBuf,
                                                      into: commandBuffer, width: width, height: height,
                                                      pooled: false)
            encodeVolumes(drawer, target: nil, color: scattered, depth: sceneDepthResolve,
                          phase: 0, into: commandBuffer)
            // Down to the canvas first (nothing at all at scale 1), so everything
            // below measures in canvas pixels exactly as it does at 1x.
            let sampled = encodeSupersampleResolve(scattered, scale: scale,
                                                   width: outWidth, height: outHeight,
                                                   into: commandBuffer)
            // A traced frame came through the camera's lens already (the trace
            // follows the rays through the opening), so the canvas pass stands down
            // rather than blur the blur.
            let focused = pathTraced != nil
                ? sampled
                : applyDepthOfField(drawer, resolved: sampled, depth: sceneDepthResolve,
                                    hidden: hiddenLayer,
                                    into: commandBuffer, width: outWidth, height: outHeight,
                                    pointScale: 1, pooled: false)
            let blurred = applyMotionBlur(drawer, resolved: focused, depth: sceneDepthResolve,
                                          moverVelocity: nil, meshBuffer: meshBuf,
                                          into: commandBuffer, width: outWidth, height: outHeight,
                                          pooled: false)
            let flared = applyLensFlare(drawer, resolved: blurred, depth: sceneDepthResolve,
                                        into: commandBuffer, width: outWidth, height: outHeight,
                                        pooled: false)
            drawn = applyFrameFilters(drawer, resolved: flared, width: outWidth, height: outHeight,
                                      into: commandBuffer, pooled: false)
        }
        // The overlay, over everything the frame did to itself.
        let presented = applyOverlay(drawer, resolved: drawn, viewport: viewport,
                                     buffers: buffers, into: commandBuffer, pooled: false)
        // A slow-motion export that fills its gaps with made frames keeps this
        // frame's picture and depth, so the frame between this one and the next
        // can be built from the pair. Does nothing for every other export.
        keepForMadeFrame(drawer, presented: presented, depth: sceneDepthResolve,
                         meshBuffer: meshBuf, into: commandBuffer,
                         inputWidth: width, inputHeight: height,
                         outputWidth: outWidth, outputHeight: outHeight)
        // A moment of a subframe average folds in here, after everything the
        // frame did to itself and before the tone map, so the mean is taken in
        // linear light; only the last moment goes on to the present.
        var shown = presented
        if let subframe {
            guard let mean = foldSubframe(presented, step: subframe, into: commandBuffer,
                                          width: outWidth, height: outHeight) else { return nil }
            guard subframe.isLast else {
                guard commitHeadless(commandBuffer, encodeStart: encodeStart) else { return nil }
                return (readback, bytesPerRow)
            }
            shown = mean
        }
        // A linear-light export keeps what the present pass is about to read: the
        // frame one step before the tone map, the dither, and the 8-bit
        // quantization. Nothing is copied unless an export asked. Under subframes
        // the color is the mean and the depth the last moment's.
        let linearCapture = capturesLinearFrame
            ? beginLinearCapture(shown, depth: sceneDepthResolve, into: commandBuffer,
                                 width: outWidth, height: outHeight)
            : nil
        guard let presentEncoder = countedEncoder(commandBuffer, presentPass(into: displayTexture)) else { return nil }
        encodePresent(from: shown, drawer: drawer, into: presentEncoder,
                      alpha: .file(transparent: drawer.hasTransparentBackground))
        presentEncoder.endEncoding()

        // Copy the display texture into a CPU-readable buffer (works on every
        // Mac GPU, unlike texture.getBytes on discrete cards).
        guard let blit = commandBuffer.namedBlitEncoder() else { return nil }
        blit.copy(from: displayTexture, sourceSlice: 0, sourceLevel: 0,
                  sourceOrigin: MTLOrigin(x: 0, y: 0, z: 0),
                  sourceSize: MTLSize(width: outWidth, height: outHeight, depth: 1),
                  to: readback, destinationOffset: 0,
                  destinationBytesPerRow: bytesPerRow, destinationBytesPerImage: byteCount)
        blit.endEncoding()

        guard commitHeadless(commandBuffer, encodeStart: encodeStart) else { return nil }

        if let linearCapture {
            lastLinearFrame = finishLinearCapture(linearCapture, drawer: drawer,
                                                  width: outWidth, height: outHeight)
        }
        return (readback, bytesPerRow)
    }

    /// Commit a headless frame and wait for it, leaving the frame's three
    /// measured times on the profile: the encode, the drive's own wait for the
    /// GPU (a synchronous render waits on the frame itself rather than on the
    /// in-flight ring, so this covers the GPU's run), and the GPU's run from
    /// its own timestamps. Returns whether the frame ran; when it did not,
    /// `lastHeadlessFailure` says why and nothing is printed, since the drive
    /// that asked draws the frame again or throws.
    func commitHeadless(_ commandBuffer: MTLCommandBuffer, encodeStart: CFTimeInterval) -> Bool {
        let committed = CACurrentMediaTime()
        profile.cpuEncodeMS = (committed - encodeStart) * 1000
        let index = headlessCommits
        headlessCommits += 1
        if plantedDiscards.contains(index) {
            lastHeadlessFailure = "a frame failed on the GPU and came back empty: "
                + "discarded (victim of GPU error/recovery), planted by a test"
            return false
        }
        commandBuffer.commit()
        commandBuffer.waitUntilCompleted()
        profile.waitMS = (CACurrentMediaTime() - committed) * 1000
        profile.gpuMS = (commandBuffer.gpuEndTime - commandBuffer.gpuStartTime) * 1000
        if let sentence = gpuFailures.failure(of: commandBuffer) {
            lastHeadlessFailure = sentence
            dropPendingLayerReadbacks()
            return false
        }
        // A headless frame is waited for, so what it read back is delivered
        // here, before the sketch draws again: the next frame's `snapshot()`
        // is then exactly this frame's layer.
        finishPendingLayerReadbacks()
        return true
    }

    /// Whether a headless frame the GPU threw away can be drawn again from
    /// what the sketch recorded: its picture builds on nothing carried from
    /// the frame before (a piling canvas, a persistent layer, a compute step,
    /// an earlier moment of a subframe average), any of which the discarded
    /// buffer may have half-written.
    func canRedraw(_ drawer: Drawer) -> Bool {
        !drawer.accumulates && !drawer.usesFeedback && drawer.dispatches.isEmpty && subframe == nil
    }

    /// Forget the temporal histories before a frame is drawn again, so the
    /// redraw starts them fresh rather than blending with what a discarded
    /// buffer left half-written, and make its stateful passes run rather than
    /// serve the discarded encode's results as a same-frame repeat.
    private func forgetHistoriesForRedraw() {
        // The reflection pass's history slots are not in this list on
        // purpose: a frame that holds that pass builds on the frame before
        // (`Drawer.usesFeedback`), so `canRedraw` refuses it and this never
        // runs with a slot the lost attempt touched.
        taaHistory = nil
        rtReflectHistory = nil
        causticsHistory = nil
        pathTraceHistory = nil
        lastStatefulEncode = nil
    }

    /// The error an export throws for a frame that did not come back, with
    /// the GPU's own reason when it gave one.
    func unrendered(_ what: String, path: String, frame: Int) -> ExportError {
        ExportError(.unrendered, path: path, frame: frame,
                    problem: "\(what) did not come back from the GPU"
                        + (lastHeadlessFailure.map { " (\($0))" } ?? ""))
    }

    /// Throws when a headless frame failed on the GPU, and could not be drawn
    /// again, since the drive read `unrecoveredFailures` as `count`: the
    /// frame about to be written builds on it.
    func throwIfFailed(since count: Int, path: String, frame: Int) throws {
        guard unrecoveredFailures > count else { return }
        throw ExportError(.unrendered, path: path, frame: frame,
                          problem: "a frame before frame \(frame) failed on the GPU, and this sketch's "
                              + "picture builds on the frame before it (a piling canvas, a persistent "
                              + "layer, or a simulation), so it could not be drawn again"
                              + (lastHeadlessFailure.map { " (\($0))" } ?? ""))
    }

    /// Render `drawer`'s already-recorded scene `iterations` times into off-screen targets
    /// (no read-back) and return the **average GPU milliseconds per frame**, from the command
    /// buffer's GPU start/end timestamps — vsync-independent, so it measures the true frame
    /// cost the on-screen path is bounded by. For the shadow benchmark tool; the first frame
    /// is dropped as warm-up. Returns 0 on setup failure.
    func benchmarkGPUMilliseconds(_ drawer: Drawer, viewport: SIMD2<Float>,
                                  width: Int, height: Int, iterations: Int) -> Double {
        let storage = attachmentStorage(for: drawer, target: nil)
        guard width > 0, height > 0, iterations > 1,
              let msaaTexture = makeFloatMSAA(width: width, height: height, storage: storage),
              let resolveTexture = makeFloatResolve(width: width, height: height),
              let displayTexture = makeDisplayTexture(width: width, height: height) else { return 0 }
        let depthTexture = drawer.usesDepthBuffer
            ? makeDepthMSAA(width: width, height: height, storage: storage) : nil
        let meshBuf = exportMeshBuffer(for: tracedMeshVertexCount(drawer))
        // The frame's geometry uploads, shared by the effect-target passes and the main
        // pass, so a sketch that uses effects (e.g. a `.defocus` combine) is timed in full.
        let buffers = GeometryBuffers(
            triangle: exportVertexBuffer(for: drawer.vertices.count),
            sdf: exportSDFBuffer(for: drawer.sdfInstances.count),
            image: exportImageBuffer(for: drawer.imageVertices.count),
            glyph: exportGlyphBuffer(for: drawer.glyphVertices.count),
            point: exportPointBuffer(for: drawer.points.count),
            mesh: meshBuf,
            sdfGroup: exportSDFGroupBuffer(for: drawer.sdfGroups.count),
            sdfNode: exportSDFNodeBuffer(for: drawer.sdfNodes.count),
            sdf3DGroup: exportSDF3DGroupBuffer(for: drawer.sdf3DGroups.count),
            sdf3DNode: exportSDF3DNodeBuffer(for: drawer.sdf3DNodes.count),
            instancedMesh: drawer.instancedMeshVertices.isEmpty ? nil
                : exportInstancedMeshBuffer(for: drawer.instancedMeshVertices.count),
            meshInstance: drawer.meshInstances.isEmpty ? nil
                : exportMeshInstanceBuffer(for: drawer.meshInstances.count),
            line: drawer.lineVertexCount == 0 ? nil
                : exportLineBuffer(for: drawer.lineVertexCount))
        var totalMs = 0.0, counted = 0
        for i in 0..<iterations {
            let pass = MTLRenderPassDescriptor()
            pass.colorAttachments[0].texture = msaaTexture
            pass.colorAttachments[0].resolveTexture = resolveTexture
            pass.colorAttachments[0].loadAction = .clear
            pass.colorAttachments[0].clearColor = drawer.backgroundColor.mtlClearColor
            pass.colorAttachments[0].storeAction = .multisampleResolve
            var passDepthFormat: MTLPixelFormat? = nil
            let taaActive = temporalAAActive(drawer)
            let blurActive = motionBlurActive(drawer)
            if let depthTexture {
                pass.depthAttachment.texture = depthTexture
                pass.depthAttachment.loadAction = .clear
                pass.depthAttachment.clearDepth = CameraDepth.far
                pass.depthAttachment.storeAction = .dontCare
                passDepthFormat = depthPixelFormat
                // Temporal AA and motion blur (the live one-update shape): resolve the
                // depth for reprojection, so the benchmark carries the live frame's cost.
                if taaActive || blurActive || depthOfFieldActive(drawer) || drawer.hasVolumes(for: nil) {
                    if mainDepthResolve?.width != width || mainDepthResolve?.height != height {
                        mainDepthResolve = makeDepthResolve(width: width, height: height)
                    }
                    if let resolve = mainDepthResolve {
                        pass.depthAttachment.resolveTexture = resolve
                        pass.depthAttachment.storeAction = .multisampleResolve
                        pass.depthAttachment.depthResolveFilter = CameraDepth.nearest
                    }
                }
            }
            let passHasStencil = attachClipStencil(to: pass, active: drawer.usesCanvasStencil,
                                                   width: width, height: height, storage: storage)
            guard let cb = commandQueue.makeCommandBuffer() else { continue }
            syncSkySunTransmittance(drawer, blocking: true)
            encodeCompute(drawer, into: cb, part: .beforeLayers)
            prepareVolumes(drawer, into: cb)
            encodeMeshFieldCulling(drawer, into: cb,
                                   viewport: SIMD2<Float>(Float(width), Float(height)))
            _ = encodeLightCull(drawer, into: cb, renderWidth: width, renderHeight: height,
                                frameIndex: nil)
            _ = resolveIBL(for: drawer.environment, sunLit: drawer.skySunLit, commandBuffer: cb)   // bake IBL once
            ensureSheenLUT(for: drawer, commandBuffer: cb)
            ensureBRDFLUT(for: drawer, commandBuffer: cb)
            var renderedShadow = encodeShadowPass(
                drawer, into: cb, meshBuffer: meshBuf,
                instancedMeshBuffer: buffers.instancedMesh,
                meshInstanceBuffer: buffers.meshInstance,
                sdf3DGroupBuffer: buffers.sdf3DGroup, sdf3DNodeBuffer: buffers.sdf3DNode)
            // Every iteration re-encodes the same sketch frame, which the stateful passes
            // read as a repeat and skip (the frame-grab rule, so a second encode of one
            // frame never steps a history twice). Clearing the stamp makes each iteration
            // a fresh frame to them, which is what puts the reflection trace, the photons,
            // and the probe update inside the number: the passes a heavy scene spends most
            // of its frame on.
            lastStatefulEncode = nil
            beginStatefulEncode(drawer)
            let taaJitter: SIMD2<Float> = taaActive
                ? taaJitterNDC(index: Int(frameComputeUniforms.frameCount % 8),
                               width: width, height: height)
                : .zero
            // Global illumination (the live one-update path), so the benchmark measures
            // the same cost a live frame pays. nil when GI isn't active.
            let gi = encodeGIPass(drawer, into: cb, meshBuffer: meshBuf,
                                  accel: renderedShadow.giAccel,
                                  geoOffsets: renderedShadow.giGeoOffsets,
                                  geoMats: renderedShadow.giGeoMats,
                                  supersample: false, pooled: false)
            encodeEffectTargets(drawer, into: cb, buffers: buffers, pooled: false, gi: gi,
                                shadows: renderedShadow)
            if drawer.environment?.feedsALayer == true {
                _ = resolveIBL(for: drawer.environment, sunLit: drawer.skySunLit, commandBuffer: cb)
            }
            encodeCompute(drawer, into: cb, part: .afterLayers)
            // The layers are drawn, so the passes from here on find their pictures on the
            // surfaces a traced ray reaches.
            renderedShadow.reflectGeoOffsets = tracedPictureTable(renderedShadow.reflectGeoOffsets,
                                                                  into: cb)
            // Half-res raymarch pre-pass (the `.performance` tier), so the benchmark measures
            // the same cost the live path pays. nil otherwise.
            let halfResField = makeRaymarchUniforms3D(drawer, viewport: viewport).flatMap { u3 in
                let fieldLight = resolveFieldLighting(drawer, shadowMap: renderedShadow.twoD,
                                                      shadowCube: renderedShadow.cube,
                                                      shadowAccelPresent: renderedShadow.accel != nil,
                                                      reflectAccelPresent: renderedShadow.reflectAccel != nil,
                                                      gi: gi)
                return encodeRaymarchHalfRes(drawer, into: cb,
                    groupBuffer: buffers.sdf3DGroup, nodeBuffer: buffers.sdf3DNode,
                    uniforms3D: u3, lighting: fieldLight.lighting,
                    shadowTexture: fieldLight.shadowTexture, shadowCubeTexture: fieldLight.shadowCubeTexture,
                    traceAccel: renderedShadow.accel ?? renderedShadow.reflectAccel,
                    meshBuffer: buffers.mesh, reflectGeoOffsets: renderedShadow.reflectGeoOffsets,
                    giTextures: gi.map { ($0.irradiance, $0.depth, $0.offsets) },
                    fullWidth: width, fullHeight: height)
            }
            let halfResFieldShadow = makeRaymarchUniforms3D(drawer, viewport: viewport).flatMap { u3 -> MTLTexture? in
                var fl = resolveFieldLighting(drawer, shadowMap: renderedShadow.twoD, shadowCube: renderedShadow.cube,
                                              shadowAccelPresent: renderedShadow.accel != nil).lighting
                fl.fieldCasterCount = resolveFieldCasterCount(fl, drawer)
                return encodeFieldShadowHalfRes(drawer, into: cb, meshBuffer: buffers.mesh,
                    groupBuffer: buffers.sdf3DGroup, nodeBuffer: buffers.sdf3DNode,
                    uniforms3D: u3, lighting: fl, fullWidth: width, fullHeight: height)
            }
            // Contact shadows, so the benchmark pays what a live frame pays.
            let contactShadow = encodeContactShadowPass(
                drawer, into: cb, meshBuffer: buffers.mesh,
                width: width, height: height, taaJitter: taaJitter)
            // The deferred reflection layer, the same one the live drive traces. It has to
            // be here, or the fragments fall back to the inline trace and a reflective
            // scene is timed as a different frame from the one it renders.
            let reflectionScale = resolveReflectionScale(drawer.reflectionQualitySetting)
            let deferredReflection = encodeReflectionPass(
                drawer, into: cb, meshBuffer: meshBuf,
                reflectAccel: renderedShadow.reflectAccel,
                reflectGeoOffsets: renderedShadow.reflectGeoOffsets,
                width: max(1, Int((Double(width) * reflectionScale).rounded())),
                height: max(1, Int((Double(height) * reflectionScale).rounded())),
                supersample: false, pooled: false, gi: gi, taaJitter: taaJitter)
                .map { (texture: $0.traced, guide: $0.guide, scale: Float(reflectionScale)) }
            guard let encoder = countedEncoder(cb, pass) else { continue }
            encode(drawer, viewport: viewport, attachment: SIMD2<Float>(Float(width), Float(height)), into: encoder,
                   triangleBuffer: buffers.triangle, sdfBuffer: buffers.sdf,
                   imageBuffer: buffers.image, glyphBuffer: buffers.glyph,
                   pointBuffer: buffers.point, meshBuffer: buffers.mesh, lineBuffer: buffers.line,
               instancedMeshBuffer: buffers.instancedMesh,
               meshInstanceBuffer: buffers.meshInstance,
                   sdfGroupBuffer: buffers.sdfGroup, sdfNodeBuffer: buffers.sdfNode,
                   sdf3DGroupBuffer: buffers.sdf3DGroup, sdf3DNodeBuffer: buffers.sdf3DNode,
                   depthFormat: passDepthFormat, stencil: passHasStencil,
                   shadowMap: renderedShadow.twoD,
                   shadowCube: renderedShadow.cube, shadowAccel: renderedShadow.accel,
                   reflectAccel: renderedShadow.reflectAccel,
                   reflectGeoOffsets: renderedShadow.reflectGeoOffsets,
                   halfResField: halfResField,
                   halfResFieldShadow: halfResFieldShadow,
                   deferredReflection: deferredReflection,
                   contactShadow: contactShadow,
                   gi: gi,
                   taaJitter: taaJitter)
            encoder.endEncoding()
            // The hidden layer for the depth of field: the scene drawn once more
            // keeping only what lies behind the first layer, over the pixels the near
            // field covers, after the main pass whose resolved depth it peels against
            // and under the same jitter. nil, and the gather keeps its guess, when
            // nothing reaches into the near field.
            let hiddenLayer = encodeHiddenLayerPass(
                drawer, into: cb, viewport: viewport, buffers: buffers,
                width: width, height: height, firstDepth: mainDepthResolve,
                shadowMap: renderedShadow.twoD, shadowCube: renderedShadow.cube,
                shadowAccel: renderedShadow.accel,
                reflectAccel: renderedShadow.reflectAccel,
                reflectGeoOffsets: renderedShadow.reflectGeoOffsets,
                halfResField: halfResField, halfResFieldShadow: halfResFieldShadow,
                deferredReflection: deferredReflection,
                contactShadow: contactShadow, gi: gi, caustics: nil,
                sceneBehind: nil, taaJitter: taaJitter)
            let scattered = applySubsurfaceScattering(drawer, resolved: resolveTexture, meshBuffer: meshBuf,
                                                      into: cb, width: width, height: height, pooled: false,
                                                      taaJitter: taaJitter)
            encodeVolumes(drawer, target: nil, color: scattered, depth: mainDepthResolve,
                          phase: taaActive ? volumeJitterPhase(i) : 0, into: cb)
            // The mover-velocity pass, so the benchmark pays what a live frame pays.
            let velocity = encodeVelocityPass(drawer, into: cb, meshBuffer: meshBuf,
                                              width: width, height: height)
            let stabilized = applyTemporalAA(drawer, resolved: scattered,
                                             depth: taaActive ? mainDepthResolve : nil,
                                             velocity: velocity,
                                             jitter: taaJitter, into: cb,
                                             width: width, height: height)
            let focused = applyDepthOfField(drawer, resolved: stabilized, depth: mainDepthResolve,
                                            hidden: hiddenLayer,
                                            into: cb, width: width, height: height,
                                            pointScale: 1, pooled: false)
            let blurred = applyMotionBlur(drawer, resolved: focused,
                                          depth: blurActive ? mainDepthResolve : nil,
                                          moverVelocity: velocity, meshBuffer: meshBuf,
                                          into: cb, width: width, height: height,
                                          pooled: false)
            let filtered = applyFrameFilters(drawer, resolved: blurred, width: width,
                                             height: height, into: cb, pooled: false)
            let presented = applyOverlay(drawer, resolved: filtered, viewport: viewport,
                                         buffers: buffers, into: cb, pooled: false)
            if let presentEncoder = countedEncoder(cb, presentPass(into: displayTexture)) {
                encodePresent(from: presented, drawer: drawer, into: presentEncoder)
                presentEncoder.endEncoding()
            }
            cb.commit()
            cb.waitUntilCompleted()
            finishPendingLayerReadbacks()
            if i > 0 { totalMs += (cb.gpuEndTime - cb.gpuStartTime) * 1000; counted += 1 }
        }
        return counted > 0 ? totalMs / Double(counted) : 0
    }

    // MARK: The frame grab (the live frame hooks)

    /// Encode a frame grab into the frame's own command buffer: tone-map `source`
    /// (the finished linear-float picture) into a display texture of the canvas's
    /// size, copy it to a shared buffer when an image is wanted, and arrange the
    /// delivery for when the GPU is done. A source larger than the canvas is
    /// minified through a mip chain, so the present pass's sampler averages every
    /// texel it covers; one the same size presents straight, byte for byte the
    /// tone-map the drawable gets.
    private func encodeFrameGrab(_ grab: FrameGrabRequest, from source: MTLTexture,
                                 drawer: Drawer, into commandBuffer: MTLCommandBuffer) {
        guard let texture = takeGrabTexture(width: grab.width, height: grab.height) else { return }

        var presentSource = source
        if source.pixelFormat == linearFormat || source.pixelFormat == .rgba32Float,
           source.width > grab.width || source.height > grab.height {
            if grabMipped?.width != source.width || grabMipped?.height != source.height
                || grabMipped?.pixelFormat != source.pixelFormat {
                grabMipped = makeFloatResolveMipped(width: source.width, height: source.height,
                                                    format: source.pixelFormat)
            }
            if let mipped = grabMipped, let blit = commandBuffer.namedBlitEncoder() {
                blit.copy(from: source, sourceSlice: 0, sourceLevel: 0,
                          sourceOrigin: MTLOrigin(x: 0, y: 0, z: 0),
                          sourceSize: MTLSize(width: source.width, height: source.height, depth: 1),
                          to: mipped, destinationSlice: 0, destinationLevel: 0,
                          destinationOrigin: MTLOrigin(x: 0, y: 0, z: 0))
                blit.generateMipmaps(for: mipped)
                blit.endEncoding()
                presentSource = mipped
            }
        }

        guard let presentEncoder = countedEncoder(commandBuffer, presentPass(into: texture),
                                                  caller: "frame grab") else {
            grabTextures.append(texture)
            return
        }
        encodePresent(from: presentSource, drawer: drawer, into: presentEncoder,
                      alpha: drawer.hasTransparentBackground ? .premultiplied : .opaque)
        presentEncoder.endEncoding()

        // The image's bytes, copied out on the GPU (works on every Mac GPU,
        // unlike `getBytes` on a discrete card) and read on the main queue once
        // the frame is done.
        var buffer: MTLBuffer?
        if grab.wantsImage {
            let bytesPerRow = grab.width * displayBytesPerPixel
            let byteCount = bytesPerRow * grab.height
            if let readback = takeGrabBuffer(length: byteCount),
               let blit = commandBuffer.namedBlitEncoder() {
                blit.copy(from: texture, sourceSlice: 0, sourceLevel: 0,
                          sourceOrigin: MTLOrigin(x: 0, y: 0, z: 0),
                          sourceSize: MTLSize(width: grab.width, height: grab.height, depth: 1),
                          to: readback, destinationOffset: 0,
                          destinationBytesPerRow: bytesPerRow, destinationBytesPerImage: byteCount)
                blit.endEncoding()
                buffer = readback
            }
        }

        // Command buffers complete in the order they were committed and the run
        // loop runs its blocks in the order they were given, so the deliveries
        // land in frame order. They use the run loop rather than the main queue:
        // a main-queue block cannot run while another one is spinning the run
        // loop (a modal loop, a test's wait), and a run-loop block can. Every
        // common mode, so a frame lands during a drag too, and a wake-up so it
        // lands as soon as the GPU is done rather than at the next event.
        let inFlight = FrameGrabInFlight(request: grab, texture: texture, buffer: buffer,
                                         transparent: drawer.hasTransparentBackground)
        commandBuffer.addCompletedHandler { [weak self] _ in
            RunLoop.main.perform(inModes: [.common]) {
                MainActor.assumeIsolated { self?.finishFrameGrab(inFlight) }
            }
            CFRunLoopWakeUp(CFRunLoopGetMain())
        }
    }

    /// The delivery half of a grab, on the main queue once the GPU has finished
    /// the frame: build the image from the copied bytes, hand over what was
    /// asked, and put the texture and buffer back for a later frame.
    private func finishFrameGrab(_ grab: FrameGrabInFlight) {
        let request = grab.request
        let image = request.wantsImage
            ? grab.buffer.flatMap {
                displayImage(from: $0, width: request.width, height: request.height,
                             alpha: grab.transparent ? .premultiplied : .opaque)
            }
            : nil
        request.deliver(image, request.wantsTexture ? grab.texture : nil)
        if grabTextures.count <= MetalRenderer.maxFramesInFlight { grabTextures.append(grab.texture) }
        if let buffer = grab.buffer, grabBuffers.count <= MetalRenderer.maxFramesInFlight {
            grabBuffers.append(buffer)
        }
    }

    /// A display texture of the grab's size: one put back by an earlier delivery,
    /// or a fresh one. One of another size is dropped rather than kept.
    private func takeGrabTexture(width: Int, height: Int) -> MTLTexture? {
        while let texture = grabTextures.popLast() {
            if texture.width == width, texture.height == height { return texture }
        }
        return makeDisplayTexture(width: width, height: height)
    }

    /// A shared buffer of the grab's byte count, the same way.
    private func takeGrabBuffer(length: Int) -> MTLBuffer? {
        while let buffer = grabBuffers.popLast() {
            if buffer.length == length { return buffer }
        }
        return device.makeBuffer(length: length, options: .storageModeShared)
    }

    /// Let go of the grab's storage on a frame nobody asked for. A delivery still
    /// in flight puts its own back afterwards, and the next such frame lets go of
    /// that too.
    private func releaseFrameGrabStorage() {
        guard !grabTextures.isEmpty || !grabBuffers.isEmpty || grabMipped != nil else { return }
        grabTextures.removeAll()
        grabBuffers.removeAll()
        grabMipped = nil
    }

    // MARK: Quality-tier override parameters (stored here; the resolve
    // functions live in MetalRenderer+Targets.swift)

    /// An exact bokeh tap count that, when set, overrides the resolved `.defocus` quality
    /// tier — the hook `Scripts/benchmark-dof.sh` uses to sweep tap counts and measure the
    /// real per-GPU frame cost. `nil` in normal use.
    var dofTapsOverride: Int?

    /// The fallback quality for a feature the sketch left at `.default` (i.e. didn't explicitly
    /// dial). `.default` for the live window (the frame-rate-safe tier); `.detail` for export /
    /// headless (no frame-rate pressure, so best quality), overridable by `--render-quality`. A
    /// sketch that sets a *non-default* tier (`.performance`/`.detail`, or an absolute count) is
    /// treated as explicit and respected as-is on every path, so `.default` doubles as "automatic".
    var automaticQuality: RenderQuality = .default

    /// An exact ambient-occlusion sample count overriding the resolved `.ambientOcclusion`
    /// quality tier, the sweep hook mirroring `dofTapsOverride`. `nil` in normal use.
    var ssaoSamplesOverride: Int?

    /// An exact fraction of the drawable for the deferred reflection layer, overriding the
    /// tier `resolveReflectionScale` resolves: the sweep hook mirroring `ssrScaleOverride`.
    /// `nil` in normal use.
    var reflectionScaleOverride: Double?

    /// An exact SSR march-step count overriding the resolved `.screenSpaceReflections`
    /// quality tier, the sweep hook mirroring `ssaoSamplesOverride`. `nil` in normal use.
    var ssrStepsOverride: Int?

    /// A scale fraction overriding the resolved SSR tier, the sweep hook for the half-res win
    /// (`Scripts/benchmark.sh ssr`). `nil` in normal use.
    var ssrScaleOverride: Double?

    /// An exact camera-march step count overriding the resolved `drawSDF3D` quality tier: the
    /// hook `Scripts/benchmark.sh raymarch` sweeps to measure the real per-GPU march cost.
    /// `nil` in normal use. (The shadow budget tracks it at the same 3/8 ratio.)
    var raymarchStepsOverride: Int?
    /// The pass count a field's march is divided into, in place of the one the
    /// tile budget gives (`fieldPasses`): a test draws one light field in several
    /// passes with it and compares the picture with the single pass.
    var fieldPassesOverride: Int?
    /// The one pass of a divided march to draw, the others left out: a test reads
    /// what each pass shades. `nil` in normal use.
    var fieldPassShown: Int?
    /// How many passes the last frame's field march took, and its last cast into a
    /// shadow map: 1 for the single pass. Read by tests and by the cost report.
    var lastFieldPasses = 1
    var lastFieldShadowPasses = 1
}

// MARK: - What the renderer holds

extension MetalRenderer {
    /// Everything the renderer keeps from one frame to the next, counted by
    /// kind: each cache, texture pool, and slot table a long run could grow,
    /// and the frames still with the GPU. A run that only repeats itself keeps
    /// every count inside the range its first minutes reached, which is what
    /// `SoakTests` reads over twenty thousand frames. Counts rather than bytes,
    /// because a count belongs to this renderer alone, where the memory of a
    /// process is shared with everything else running in it.
    var census: [String: Int] {
        func pooled<T>(_ pool: [[T]]) -> Int { pool.reduce(0) { $0 + $1.count } }
        return [
            "pipelines": pipelines.count,
            "computePipelines": computePipelines.count,
            "computeLibraries": computeLibraries.count,
            "quickComputePipelines": quickComputePipelines.count,
            "libraryComputePipelines": libComputePipelines.count,
            "simSamplers": simSamplers.count,
            "userShaderLibraries": userShaderLibraries.count,
            "userShaderPipelines": userShaderPipelines.count,
            "paintPipelines": paintPipelines.count,
            "userShaderErrors": userShaderErrors.count,
            "userShaderSources": userShaderSources.count,
            "printedShaderErrors": printedShaderErrorHashes.count,
            "passLog": passLog.count,
            "lightBuffers": lightBuffers.count,
            "lightTileBuffers": lightTileBuffers.count,
            "lightGrids": currentLightGrids.count,
            "clipDepthStencilStates": clipDepthStencilStates.count,
            "clipStencilTextures": clipStencilTextures.count,
            "pointShadowFars": pointShadowFars.count,
            "copiedAccelerationStructures": rtCopyAccels.count,
            "referencedAccelerationStructures": rtReferencedAccels.count,
            "pathTracedCopyBatches": pathTracedCopyBatches.count,
            "environmentSamplingTables": ptEnvTableCache.count,
            "targetTextures": pooled(targetTexPool),
            "filterTextures": pooled(filterTexPool),
            "fieldTextures": pooled(fieldTexPool),
            "summedAreaTextures": pooled(satTexPool),
            "targetDepthTextures": pooled(targetDepthPool),
            "accumulatorSlots": accumulatorSlots.count,
            "feedbackSlots": feedbackSlots.count,
            "fluidSlots": fluidSlots.count,
            "watercolorSlots": watercolorSlots.count,
            "selfWarpSlots": selfWarpSlots.count,
            "reflectionHistorySlots": ssrHistorySlots.count,
            "proofLUTTextures": proofLUTTextures.count,
            "colorLUTTextures": colorLUTTextures.count,
            "flareGrids": flareGridCache.count,
            "scatterKernels": scatterKernels.count,
            "environmentLightCaches": iblCache.count,
            "feedBakes": feedBakeStates.count,
            "environmentRequests": equirectLastRequest.count,
            "grabTextures": grabTextures.count,
            "grabBuffers": grabBuffers.count,
            "gradientStripRows": gradientStripRows.count,
            "framesInFlight": framesInFlight.withLock { $0 },
        ]
    }
}

extension Color {
    /// Background/clear-color representation for a render pass. The render targets
    /// are sRGB-encoded and Metal treats a clear value as *linear* (encoding it on
    /// store), so the RGB is linearized here to land the author's sRGB tone in the
    /// framebuffer — matching the shaders, which linearize their colors too. Alpha
    /// isn't gamma-encoded, so it passes through, and the linear color is weighted
    /// by it: a surface holds its color premultiplied by its coverage, so a
    /// see-through background is stored as the same color drawn over the whole
    /// surface would be. An opaque one is unchanged.
    var mtlClearColor: MTLClearColor {
        MTLClearColorMake(Color.srgbToLinear(red) * alpha, Color.srgbToLinear(green) * alpha,
                          Color.srgbToLinear(blue) * alpha, alpha)
    }
}

extension OllinApp {
    /// How many frames this process has drawn with a shadow cast through a map
    /// that the device would have traced, because traced shadows are switched
    /// off (`OLLIN_NO_TRACED_SHADOWS=1`). The figure runner reads it around a
    /// render: a figure drawn that way is not the committed picture, so the
    /// runner skips it rather than recording it.
    package static var tracedShadowFallbacks: Int { MetalRenderer.tracedShadowFallbacks }

    /// Whether this machine would trace a point or area caster's shadow and has
    /// traced shadows switched off: the case the figure runner skips a figure
    /// for, before it renders, when the figure's source asks for such a shadow.
    package static var tracedShadowsSwitchedOff: Bool {
        guard !MetalRenderer.tracedShadowsWanted(),
              let device = MTLCreateSystemDefaultDevice() else { return false }
        return MetalRenderer.rayTracingAvailable(on: device)
    }
}
