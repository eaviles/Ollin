import Foundation
import os
import simd
import COllinShaders

// `OllinVertex`, `Uniforms`, and `SDFInstance` are imported from the
// `COllinShaders` C module: one definition shared with the shaders, so their
// CPU/GPU memory layout can't drift. See Sources/Ollin/Renderer/OllinShaderTypes.h.

extension OllinVertex {
    /// A triangle-path vertex. `aa` (the fringe coverage interpolant) is read only
    /// by the fringe pipeline, so it defaults to zero for ordinary triangles.
    init(position: SIMD2<Float>, color: SIMD4<Float>) {
        self.init(position: position, aa: SIMD2<Float>(0, 0), color: color)
    }
}

/// Which analytic shape an `SDFInstance` carries. The fragment shader switches
/// on this tag and evaluates the matching signed-distance field, so one pipeline
/// and one instance buffer serve every SDF primitive. Raw values must match the
/// `shape` codes the fragment in `ShaderShapes.metal` tests.
enum SDFShape: UInt32 {
    case ellipse  = 0   // size = (rx, ry); circle is rx == ry
    case box      = 1   // size = (w/2, h/2); extra = corner radius, or param0/param1 =
                        // (top-left, top-right), (bottom-right, bottom-left) radii
    case capsule  = 2   // a line: param0 = (b-a)/2; extra = half-width; fill = line color
    case arcOpen  = 3   // circular arc, open: size = (ra, ra)
    case arcChord = 4   // circular arc, chord-closed
    case arcPie   = 5   // circular arc, pie-closed
    case triangle = 6   // isosceles: apex at center, size = (base/2, height), opens +y
    case star     = 7   // regular n-gon / star: size = (R, R); param0/param1/extra = fold angles
    case marker   = 8   // point marker: size = (h, h); extra = kind (0 square,1 diamond,2 cross,3 x); param0.x = arm half-width
    case rhombus  = 9   // diamond: size = (w/2, h/2); extra = corner radius
    case vesica   = 10  // pointed lens: param0 = (circle radius, offset); param1.x = horizontal flag; extra = corner radius
    case moon     = 11  // crescent: param0 = (outer radius, inner radius); param1.x = offset; extra = corner radius
    case cross    = 12  // plus: size.x = arm half-length; param0.x = arm half-width; extra = corner radius
    case ring     = 13  // filled annulus: param0 = (mid radius, half thickness); fill only
    case trapezoid     = 14  // isosceles: param0 = (top half-width, bottom half-width); size.y = half-height
    case parallelogram = 15  // param0.x = base half-width; size.y = half-height; extra = skew
    case egg           = 16  // param0 = (bottom radius, top radius); points up
    case heart         = 17  // param0.x = unit->local scale; lobes up
    case cutDisk       = 18  // param0 = (radius, cut height); flat edge down
    case unevenCapsule = 19  // tapered capsule: param0 = (r1, r2); param1 = (cos, sin) axis; extra = length
    case horseshoe     = 20  // thick open arc: param0 = (cos, sin) half-gap; param1 = (cap half-len, half-thick); extra = mid radius
    case parabola      = 21  // filled parabolic arch: param0 = (top half-width, height); opens up
    case roundedX      = 22  // an X with round arms: param0.x = arm reach; extra = arm half-width
    case blobbyCross   = 23  // 4-fold concave cross: param0 = (scale, blobbiness)
    case tunnel        = 24  // archway (rounded top, flat base): param0 = (half-width, wall height)
    case stairs        = 25  // staircase: param0 = (step width, step height); extra = step count
    case coolS         = 26  // the iconic "S": param0.x = scale
    case triangle3     = 27  // general triangle: param0/param1/param2 = the three corners (rel. center)
    case bezier        = 28  // quadratic Bézier stroke: param0/param1/param2 = (start, control, end); extra = half-width
    case orientedBox   = 29  // box between two points: param0/param1 = centerline endpoints (rel. center); extra = thickness
    case orientedVesica = 30 // lens between two points: param0/param1 = tip endpoints (rel. center); extra = waist half-width
}

extension SDFShape {
    /// Whether this shape honors `hollow` mode — a closed region whose interior
    /// can be turned into a constant-width band (opOnion). Point markers, lines,
    /// and arcs aren't closed regions; the ring is already a band; so they ignore
    /// it. (The disk/`ellipse` honors it, becoming an elliptical ring; the
    /// round-dot point path opts out separately, since it shares the tag.)
    var honorsHollow: Bool {
        switch self {
        case .capsule, .marker, .arcOpen, .arcChord, .arcPie, .ring, .bezier:
            return false
        default:
            return true
        }
    }

    /// Whether this shape is a closed region the SDF-combinator VM can evaluate
    /// (`ollin_sdf_distance` handles it). The open marks (lines, the open/chord/pie
    /// arcs, and the Bézier stroke) have no interior to merge, so a combine block
    /// skips them.
    var isCombinable: Bool {
        switch self {
        case .capsule, .arcOpen, .arcChord, .arcPie, .bezier:
            return false
        default:
            return true
        }
    }
}

/// Which pipeline a run of recorded geometry needs. Primitives are recorded in
/// call order; a `Batch` starts wherever the kind changes, so SDF shapes and
/// tessellated triangles still composite front-to-back in the order the sketch
/// drew them (a later shape paints over an earlier one).
enum GeometryKind {
    case triangles    // tessellated fills/strokes in `vertices`
    case sdf          // instanced SDF shapes in `sdfInstances`
    case image        // textured quads in `imageVertices`, sampling `image`
    case glyphAtlas   // SDF-atlas text quads in `glyphVertices`, sampling `atlas`
    case particles    // instanced GPU-particle discs reading a compute buffer
    case points3D     // instanced 3D point-cloud splats in `points`, through the camera
    case lines3D      // lines through the camera, expanded on screen: `lineCoreVertices`
                      // then `lineFringeVertices`, addressed by the batch's explicit ranges
    case mesh3D       // solid triangle-mesh geometry in `meshVertices`, through the camera
    case meshInstanced // one mesh drawn many times: local-space vertices in
                       // `instancedMeshVertices`, per-copy placements in `meshInstances`
                       // (or a GPU-resident instance buffer), placed on the GPU
    case meshField     // a retained `MeshField`: many distinct meshes + copies drawn
                       // by ONE executeCommandsInBuffer, GPU-culled per copy
    case strands       // a `StrandField`: blades a mesh pipeline grows in-draw
                       // (no geometry buffers anywhere), tile-culled + LOD'd on the GPU
    case ocean         // an `OceanField`: a grid the vertex stage works out from the
                       // vertex index alone, displaced by the wave field's texture
    case fringe       // edge-expanded stroke + ~1px AA fringe in `vertices` (the high-quality stroke path)
    case depthScene   // a backdrop quad in `imageVertices` that also primes the depth buffer from a depth map
    case sdfGroup     // composed SDF field (combinator) in `sdfGroups`, evaluating `sdfNodes`
    case sdfGroup3D   // raymarched composed 3D SDF field in `sdf3DGroups`, evaluating `sdf3DNodes`
    case clipPush     // stencil-only: the clip region's fill triangles in `vertices` raise the clip level (withClip)
    case clipPop      // stencil-only: one fullscreen cover lowers the popped clip level (no geometry)
    case retained     // a recorded `Batch` replayed from its own persistent buffers (drawBatch)
}

/// What a run of analytic shapes asks of the fragment it draws through. The
/// shape fragment is built once for each set a frame uses (function constant
/// 19, `kOllinShapeNeeds`), with the rest folded away: every part it carries
/// costs each of its pixels, used or not.
enum ShapeNeeds {
    /// A shape other than a solid disk: the distance functions' switch.
    static let shapes: UInt8 = 1
    /// A solid disk (a circle, an ellipse, a round point).
    static let disks: UInt8 = 2
    /// An outline on a shape of the switch.
    static let shapeOutlines: UInt8 = 4
    /// An outline on a solid disk.
    static let diskOutlines: UInt8 = 8
    /// Everything: what a fragment built with the constant unset carries.
    static let all: UInt8 = 15
    /// How many instances in a row asking for one set make a stretch worth a
    /// run of its own (`Drawer.noteShapeNeeds`): a draw call against the fifth
    /// of their pixels' cost that the mixed fragment adds.
    static let stretch = 64
}

/// How the quads of an image batch are held to their part of the picture.
enum ImageHold: Equatable {
    /// Not held: every quad reads the whole texture.
    case none
    /// Every quad reads the one part (`minU, minV, maxU, maxV`): a single draw,
    /// its mirror copies, or the same cell drawn again and again. The part
    /// reaches the fragment once for the call.
    case one(SIMD4<Float>)
    /// Each quad reads a part of its own (cells of one sheet), which the vertex
    /// stage finds per quad (`Drawer.heldPart(of:)`). Reading it per pixel
    /// costs a fragment that covers much of the canvas about a fifth more than
    /// `.one` does, which is why a run of one part stays `.one`.
    case each
}

struct GeometryBatch {
    var kind: GeometryKind
    var vertexStart: Int     // first vertex (triangle batches)
    var instanceStart: Int   // first SDF instance (sdf batches)
    var imageStart: Int = 0  // first image vertex (image batches)
    var glyphStart: Int = 0  // first glyph vertex (glyphAtlas batches)
    var pointStart: Int = 0  // first point (points3D batches)
    var meshStart: Int = 0   // first mesh vertex (mesh3D batches)
    var sdfGroupStart: Int = 0 // first SDF-combinator group (sdfGroup batches)
    var sdf3DGroupStart: Int = 0 // first 3D SDF-combinator field (sdfGroup3D batches)
    /// The blend mode active when this run was recorded; selects the pipeline.
    /// A run breaks (a new batch opens) whenever the blend mode changes, so each
    /// batch composites with a single mode.
    var blendMode: BlendMode = .normal
    /// What the shapes of an `.sdf` run ask of their fragment, as `ShapeNeeds`
    /// bits: the run draws through the fragment built for exactly these, so a
    /// field of plain dots carries no outline and no other shape's distance.
    /// Zero outside an `.sdf` run.
    var shapeNeeds: UInt8 = 0
    /// The stretch of instances at this run's tail that all ask for one set
    /// (`Drawer.noteShapeNeeds`): the set, the instance it began at, and what
    /// the run's instances before it ask for. Kept on the run, so it can never
    /// outlive the instance list it counts in.
    var shapeStretchNeeds: UInt8 = 0
    var shapeStretchStart = 0
    var shapeNeedsBeforeStretch: UInt8 = 0
    /// Texture source for an `.image` batch, `nil` otherwise. Draws of one
    /// picture in a row share the batch (`Drawer.beginImageBatch`): a draw call
    /// binds one texture, so another picture starts another.
    var image: Image?
    /// How an `.image` batch's quads are held to their part of the picture
    /// (`ImageHold`), which is what a draw that names a source rectangle in
    /// pixels asks for: the fragment holds its sample half a texel inside the
    /// part, so a magnified sprite never filters in a texel of its neighbor on
    /// the sheet. `.none` reads the whole texture, which is every other image
    /// draw (a `.cover` crop included: a photograph continues past its crop, so
    /// blending across that edge is the right reading). A held draw and a whole
    /// one never share a batch.
    var imageHold: ImageHold = .none
    /// Whether an `.image` batch holds its reads to their source at all.
    var imageKeepsToSource: Bool { imageHold != .none }
    /// Whether an `.image` batch, or a `.mesh3D` one painted with a picture,
    /// reads its enlarged pixels as hard squares (`imageSampling(.nearest)`):
    /// the run draws through the fragment that finds each square by name, which
    /// still blends a picture drawn smaller than its pixels. A change ends the
    /// batch.
    var imageSamplesNearest = false
    /// The most texels of its picture any quad of an `.image` batch lands on one
    /// canvas unit, along the direction it is most squeezed in
    /// (`Drawer.texelRate(of:width:height:)`). Divided by the pixels a canvas
    /// unit takes in the pass that draws the batch, it says whether the picture
    /// is read on fewer pixels than it has texels, which is when a picture
    /// whose pixels were written needs its smaller levels made.
    var imageTexelRate: Float = 0
    /// The SDF atlas page a `.glyphAtlas` batch samples, `nil` otherwise. A run of
    /// `drawText` calls with nothing drawn between them and the same page and pass
    /// state is one batch (every glyph samples the same page, and each quad
    /// carries its own color and size). Holding the page keeps it alive after
    /// its atlas has moved on to a fresh one.
    var atlas: GlyphAtlas.Page?
    /// The GPU particle buffer for a `.particles` batch — `nil` otherwise. Each
    /// `drawParticles` call is its own batch carrying its buffer.
    var particleBuffer: ComputeBindable?
    /// Number of particles to draw (instances) for a `.particles` batch.
    var particleCount: Int = 0
    /// How many of the frame's compute dispatches were recorded before this
    /// draw of a GPU buffer, for a draw of particles or of a point cloud; `nil`
    /// for every other run. A layer that draws the buffer is filled after the
    /// steps recorded ahead of the draw that it depends on, where an order
    /// allows it (`LayerSchedule.computeAhead`).
    var stepsBefore: Int?
    /// How a `.particles` batch turns its particles into pixels (`ParticleStyle`):
    /// the perceptual ink discs or the radiometric light deposit. Selects the
    /// pipeline, so a change of style opens a new batch.
    var particleStyle: ParticleStyle = .marks
    /// The largest `size`, in canvas points, any particle of a `.particles`
    /// batch carries, when the sketch named it; `nil` when it did not. With it
    /// known the renderer draws each particle as one point primitive instead of
    /// a four-vertex quad, as long as the largest fits a point (the GPU caps a
    /// point at `MetalRenderer.maxPointSize` texels, so the decision is made per
    /// pass, against that pass's texels per point).
    var particleMaxSize: Float?
    /// Clip-space z (Metal NDC, [0,1]) this 2D batch tests and writes against the
    /// 3D depth buffer — `nil` (the default) means "draw over" (always-pass, no
    /// write), the byte-identical legacy behavior. Set by `depth(at:)` and carried
    /// only on 2D batches in a depth pass; 3D (`points3D`) batches derive their own
    /// depth from the camera and ignore it. A change in depth breaks the batch.
    var depth: Float?
    /// The depth map for a `.depthScene` batch — sampled per pixel and written to
    /// the depth buffer (with `image` as the color backdrop). `nil` otherwise.
    var depthImage: Image?
    /// The base-mesh vertex run for a `.meshInstanced` batch: start and count in
    /// `instancedMeshVertices` (local space, indices expanded), plus the placement
    /// run in `meshInstances`. Carried as explicit counts rather than next-batch
    /// arithmetic: an instanced draw is always its own batch, and no other batch
    /// creator records these starts. A GPU-resident instance buffer uses
    /// `particleBuffer`/`particleCount` instead (`meshInstanceCount` then 0).
    var instancedVertexStart: Int = 0
    var instancedVertexCount: Int = 0
    var meshInstanceStart: Int = 0
    var meshInstanceCount: Int = 0
    /// The vertex runs of a `.lines3D` batch: the solid core in `lineCoreVertices`,
    /// drawn first and writing depth, then the anti-aliasing fringe in
    /// `lineFringeVertices`, which tests depth but writes none (so something drawn
    /// later behind a line still fills the line's soft edge). Explicit counts, grown
    /// as consecutive line calls join the open batch, since no other batch records
    /// a start in these arrays.
    var lineCoreStart: Int = 0
    var lineCoreCount: Int = 0
    var lineFringeStart: Int = 0
    var lineFringeCount: Int = 0
    /// A mesh's feature edges (`featureEdges`), carried by a `.lines3D` batch in
    /// place of expanded vertices: the mesh's edge set (its GPU buffer made once),
    /// the stroke the edges take, and the copies they ride, which are the solid
    /// draw's own (its run in `meshInstances`, or its buffer in `particleBuffer`).
    var edgeSet: FeatureEdgeSet?
    var edgeStyle = OllinEdgeStyle()
    /// The retained field for a `.meshField` batch (`nil` otherwise), plus the
    /// 3D CTM at draw time (composed onto every copy by the cull kernel and the
    /// field vertex shader; identity when the field is drawn untransformed).
    var field: MeshField?
    var fieldTransform: simd_float4x4 = matrix_identity_float4x4
    /// Which of the frame's draws of `field` this one is, counted from 0 in draw
    /// order. Each draw is culled through the view of its own pass into cull
    /// products of its own (`MeshField.cullProducts(view:for:)`), so one field
    /// drawn on the canvas and in a layer shows each view its own visible set.
    var fieldView = 0
    /// Whether an earlier draw of the frame placed the same field by the same
    /// matrix: the same copies in the world, seen again. Whatever counts the
    /// world and not a view (the shadow casters, the traced structure) takes the
    /// first placement and passes over its repeats.
    var fieldPlacementRepeats = false
    /// The strand parameters for a `.strands` batch (`nil` otherwise); the
    /// draw-time CTM is carried in `fieldTransform` like a mesh field's.
    var strandField: StrandField?
    /// The wave field, look, and grid for an `.ocean` batch (`nil` otherwise);
    /// the draw-time CTM is carried in `fieldTransform`, like the two fields above.
    var oceanDraw: OceanDraw?
    /// The *metric* depth map (meters) for a metric `.depthScene` batch, written to
    /// the depth buffer as true clip-space depth against the active camera's near/far
    /// (the conversion coefficients are carried in the quad's vertex tint). `nil` for the
    /// normalized gray path — exactly one of `depthImage`/`metricDepth` is set.
    var metricDepth: MetricDepthMap?
    /// The surface material for a *textured* `.mesh3D` batch — its `texture` is bound
    /// to the mesh fragment and `baseColor` is already baked into the vertices. `nil`
    /// for an untextured mesh (the byte-identical solid path). A textured mesh opens
    /// its own batch (one texture per batch).
    var material: MeshMaterial?
    /// The surface *finish* for a solid/textured `.mesh3D` batch — the shading model and
    /// the Blinn-Phong/rim/subsurface/iridescence parameters, bound to the lit mesh
    /// fragment as an `OllinMaterial` uniform. Constant across the batch (a solid mesh
    /// batch breaks when the finish changes); unused by the wireframe path.
    var finish = OllinMaterial()
    /// Whether a `.mesh3D` batch draws as a wireframe (triangle edges only), selecting
    /// the wireframe pipeline. The edge color is baked into the vertices and the line
    /// width is stored in `position.w`; lighting/material are unused.
    var meshWireframe = false
    /// Whether a `.mesh3D` batch is the live ground-grid overlay (a y=0 plane drawn
    /// through `ollin_grid_fragment`), selecting the grid pipeline + its no-depth-write
    /// state. `gridParams` carries its cell size / axis colors / fade. Live host chrome.
    var meshGrid = false
    var gridParams = OllinGridParams()
    /// Whether the meshes of a `.mesh3D` or `.meshInstanced` batch are closed
    /// surfaces (`Mesh.isClosed`, read as closed when unknown): the hidden layer
    /// turns a closed shape's back faces away as its inside, and keeps an open
    /// surface's. A change opens a fresh batch, like a finish change.
    var meshClosed = true
    /// The matcap sphere texture for a `.mesh3D` batch — sampled by the view-space
    /// normal, selecting the matcap pipeline. When set, the whole look comes from this
    /// texture and lighting/material/shadow are bypassed. `nil` for a lit mesh. A matcap
    /// mesh opens its own batch (one texture per batch), like a textured one.
    var matcap: Image?
    /// The picture a `.mesh3D` batch is painted with (`painted(with:from:)`, and
    /// an image laid on four points of space), selecting the picture pipeline.
    /// Each vertex carries its own place in the picture where a lit mesh carries
    /// its color, so the look is the picture alone: no lighting, no finish.
    /// Consecutive meshes painted with the same picture share a batch.
    var picture: Image?
    /// Whether a `.mesh3D` batch draws as depth alone (`occluding { }`): it hides
    /// what is drawn behind it afterwards and writes no color of its own.
    var meshOccluder = false
    /// Whether a `.mesh3D` batch stands outside the lit scene: the ground grid,
    /// a picture-painted mesh, and a depth-only one. The passes that work the
    /// lighting out (the shadow casters, the traced scene, the reflection and
    /// caustics buffers, the scatter mask) leave these runs out, since the
    /// vertices of the last two carry no surface color for a hit to read and
    /// neither is a thing the sketch's lights fall on.
    var meshOutsideLighting: Bool { meshGrid || picture != nil || meshOccluder }
    /// The off-screen effects layer this run draws into. `nil` (the default) is the
    /// main canvas. Set while inside a `withTarget` block, so the renderer routes the
    /// run into that target's texture in a pass before the main one (see `RenderTarget`).
    var target: RenderTarget?
    /// Whether this run belongs to the overlay (`withOverlay`): drawn over the
    /// finished frame after its passes, in a pass of its own, so the canvas pass
    /// skips it and the overlay pass draws nothing else. Set over the whole range
    /// a block recorded when the outermost block closes.
    var overlay = false
    /// The clip-nesting level this run draws at (see `withClip`). 0 = unclipped (the
    /// default, byte-identical). For a content batch it's the stencil reference the
    /// run tests `equal` against; for a `.clipPush` batch it's the level the push
    /// establishes, and for a `.clipPop` the level being dismantled. A change opens
    /// a fresh batch, like a blend-mode change.
    var clipLevel: Int = 0
    /// Which light set this run shades against (see `Drawer.LightState`): 0 is the
    /// frame's own, and `n` is `Drawer.lightSets[n - 1]`. Carried only on the lit
    /// kinds (`GeometryKind.readsLighting`), and a change opens a fresh batch, like
    /// a blend mode or a surface finish, so the renderer can bind one `OllinLighting`
    /// per run. 0 everywhere in a frame that set no scoped lights, which is what
    /// keeps such a frame byte-identical.
    var lightSet: Int = 0
    /// The recorded `Batch` a `.retained` reference batch replays; `nil` otherwise.
    /// The reference consumes no frame geometry (its starts equal the next batch's),
    /// so it never disturbs the run-length counts around it.
    var retained: Batch?
    /// The CTM at `drawBatch` time, moving the whole replay as a unit; `nil` when
    /// it was the identity, so the encode keeps the flag-gated shader branch
    /// untaken and the replay is byte-identical to the recording.
    var retainedTransform: matrix_float3x3?
    /// The world-space box around everything a `.mesh3D` batch or a list-placed
    /// `.meshInstanced` batch drew (each mesh's own box through the matrix that
    /// placed it, unioned as the batch grows), so a pass that cares where the
    /// frame's geometry stands can ask without reading the vertices: the canvas
    /// depth of field draws its hidden layer only when a mesh reaches into the
    /// near field, and only over the pixels those meshes cover. `nil` where no
    /// box is known (a kind placed on the GPU, a replayed batch), which such a
    /// pass reads as "anywhere".
    var worldBounds: Box3?
    /// The shader a `.sdf`, `.triangles`, or `.fringe` run is painted with
    /// (`fill(shader)` / `stroke(shader)`): the run draws through that shader's
    /// paint pipeline, its vertices or instances carrying the shape-local uv and
    /// the edge distance where a color would go (see `OllinVertex`). `nil` for a
    /// run painted by colors and gradients. A change of shader opens a fresh
    /// batch, like a blend-mode change, so one run never carries two.
    var paintShader: Shader?
    /// The medium a `.fringe` run is shaded in (`strokeMedium(_:)`): the run
    /// draws through the medium fragment, and it is one stroke, whose vertices
    /// are ordered with every core triangle ahead of every fringe triangle so
    /// that the stroke lays one coat (see `isRibbon` and the coat draws).
    var medium: StrokeMedium? = nil
    /// The medium a `.triangles` run is shaded in (`fillMedium(_:)`): the run
    /// draws through the fill medium fragment, its vertices in pairs whose
    /// second slot carries each one's distance to the fill's edge (see
    /// `OllinVertex`).
    var fillMedium: FillMedium? = nil

    /// Whether the run's vertices come in pairs, the second slot carrying the
    /// ribbon's own coordinates (see `OllinVertex`): a stroke under a shader
    /// paint or a medium, or a fill under a medium.
    var isRibbon: Bool {
        (kind == .fringe && (paintShader != nil || medium != nil)) || (kind == .triangles && fillMedium != nil)
    }

    /// Whether the run reads the ground under it (a wet stroke, a wash, chrome,
    /// glass), which the ground pass draws the frame without.
    var readsGround: Bool { medium?.readsGround == true || fillMedium?.readsGround == true }
}

extension GeometryBatch {
    /// Whether the run reads `image` as a picture: the one it draws, a depth
    /// scene's map, the one a mesh is painted with, a matcap, or a map of its
    /// material.
    func draws(_ image: Image) -> Bool {
        self.image === image || picture === image || depthImage === image || matcap === image
            || material?.holds(image) == true
    }

    /// Read `kept` wherever the run reads `image`.
    mutating func replace(_ image: Image, with kept: Image) {
        if self.image === image { self.image = kept }
        if picture === image { picture = kept }
        if depthImage === image { depthImage = kept }
        if matcap === image { matcap = kept }
        material?.replace(image, with: kept)
    }
}

/// `box` through `m` (the box around its eight moved corners), unioned onto
/// `bounds` where there is one.
func unionWorldBounds(_ bounds: Box3?, _ box: Box3) -> Box3 {
    let lo = box.min, hi = box.max
    guard let bounds else { return Box3(min: lo, max: hi) }
    return Box3(min: Vector3(Swift.min(bounds.min.x, lo.x), Swift.min(bounds.min.y, lo.y),
                             Swift.min(bounds.min.z, lo.z)),
                max: Vector3(Swift.max(bounds.max.x, hi.x), Swift.max(bounds.max.y, hi.y),
                             Swift.max(bounds.max.z, hi.z)))
}

extension GeometryKind {
    /// Whether a run of this kind shades against a light set, and so carries a
    /// `lightSet` index that breaks the batch when it changes. The 2D kinds, the
    /// point splats, the clip markers, and a retained replay never read lighting.
    var readsLighting: Bool {
        switch self {
        case .mesh3D, .meshInstanced, .meshField, .strands, .ocean, .sdfGroup3D:
            return true
        default:
            return false
        }
    }
}

extension GeometryBatch {
    /// Whether this run draws glass: a lit physically-based surface that lets light
    /// through. The scene-behind pre-pass (`sceneThroughGlass`) leaves these runs out,
    /// so what it draws is the scene with the glass removed, which is exactly what a
    /// refracted ray should find. The wireframe, grid, and matcap variants of a mesh
    /// batch carry no finish, so they never count.
    var isTransmissive: Bool {
        switch kind {
        case .mesh3D, .meshInstanced, .meshField: break
        default: return false
        }
        guard !meshWireframe, !meshGrid, matcap == nil else { return false }
        return finish.shadingModel == 3 && finish.transmission > 0
    }
}

/// The drawing state machine and per-frame geometry recorder.
///
/// `Drawer` is a state machine: you set *state* (fill, stroke, weight,
/// background) and then call *primitives* (circle, …). Each primitive is
/// tessellated on the CPU into triangles and appended to `vertices`, which the
/// renderer uploads and draws in a single pass.
///
/// State (fill/stroke/weight/background) persists across frames.
/// Geometry does not: the runner calls `beginFrame()` each frame to clear it.
final class Drawer {
    /// A number no other drawer in the process has had, which the renderer's
    /// same-frame stamp keys on. An object's address is handed out again once
    /// it is freed, so a contact sheet's next tile, made after the last one's
    /// sketch is gone and at the same frame, would otherwise pass for it.
    let serial: UInt64 = Drawer.nextSerial()
    private static let serials = OSAllocatedUnfairLock(initialState: UInt64(0))
    private static func nextSerial() -> UInt64 { serials.withLock { $0 += 1; return $0 } }

    // MARK: Drawing state (persists across frames)

    /// The clear color for the frame. `nil`-fill / `nil`-stroke mean "don't draw".
    private(set) var backgroundColor: Color = .black

    /// Whether the canvas shows through where nothing was drawn: the background
    /// has an alpha under 1 (`background(.clear)`). The window paints such a
    /// frame over black; an export and a frame grab keep the coverage as the
    /// image's alpha instead, so the file composites over whatever it lands on.
    var hasTransparentBackground: Bool { backgroundColor.alpha < 1 }
    var fillPaint: Paint? = .color(.white)     // default: white fill
    var strokePaint: Paint? = .color(.black)   // default: black stroke
    /// Whether the sketch has set a stroke itself (any `stroke(...)` call; kept on
    /// the state stack like the paint). Outline text decorates with the stroke
    /// only once this is true: the initial black shape stroke never outlines
    /// glyphs, where a 1px opaque band straddling every contour eats thin light
    /// text on a dark ground. Shapes keep the classic default look untouched.
    var strokeSet = false
    var strokeWidth: Double = 1         // default: 1px
    var pointDiameter: Double = 1       // default: 1px dot (see pointSize / drawPoint)
    var marker: PointMarker = .circle   // default: round dot (see pointMarker / drawPoint)
    var hollowWidth: Double = 0         // 0 = solid fill; > 0 = hollow band (see hollow / solid)
    var strokeAlignment: StrokeAlign = .center   // where the stroke sits on the outline (see strokeAlign)
    var strokeJoinStyle: StrokeJoin = .miter     // how stroked-path corners turn (see strokeJoin)
    var strokeCapStyle: StrokeCap = .butt        // how open stroked-path ends finish (see strokeCap)
    var strokeProfileShape: StrokeProfile = .uniform  // how stroke width varies along a path (see strokeProfile)
    // How stroke alpha varies along a path, the width profile's sibling. Set only
    // by drawMark, which is the one thing that measures opacity per point; a
    // `.uniform` value leaves the per-vertex color untouched, so every other
    // stroke in the framework is byte-identical to before it existed.
    var strokeOpacityShape: StrokeProfile = .uniform
    // The pen's pace along a path (a recorded point's speed over the ink's
    // writing speed), the third sibling, set only by drawMark for a mark with
    // timing under `StrokeMedium.ink`. `nil` is a line written at the writing
    // speed everywhere.
    var strokePaceShape: StrokeProfile? = nil
    // A shape repeated along a path in place of the continuous ribbon (see
    // strokeBrush). `nil` is the ribbon, so every stroke that does not ask for a
    // brush takes exactly the path it always did.
    var strokeBrushShape: Brush?
    // The material a ribbon stroke is shaded in (see strokeMedium). `nil` is the
    // plain ribbon, so every stroke that does not ask for a medium takes exactly
    // the path it always did.
    var strokeMediumShape: StrokeMedium?
    // What a fill is made of (see fillMedium). `nil` is a flat fill, so every
    // fill that does not ask for a medium takes exactly the path it always did.
    var fillMediumShape: FillMedium?
    // A dash pattern cut along a path before it is expanded (see strokeDash).
    // `nil` is the whole path, so every stroke that does not ask for a dash
    // takes exactly the path it always did.
    var strokeDashPattern: StrokeDash?
    // How a line through the 3D camera measures the dash's lengths, set with the
    // pattern by `strokeDash(_:in:)`: canvas points along the projected line by
    // default, or world units along the line in space.
    var strokeDashUnitsMode: StrokeUnits = .screen
    // How a line through the 3D camera measures `strokeWidth`, set with it by
    // `strokeWeight(_:in:)`: canvas points by default, or world units that shrink
    // with distance.
    var strokeUnitsMode: StrokeUnits = .screen
    var currentMaterial = Material()    // 3D mesh surface finish (shading model + specular/rim/subsurface/iridescence); see material(_:)
    private var wireframeEnabled = false        // 3D mesh: draw triangle edges only (see wireframe)
    /// 3D mesh: the crease angle under `featureEdges(creaseAngle:)`, or nil when
    /// meshes draw without their edges (the default).
    var featureEdgeAngle: Double?
    /// The edge sets of the meshes drawn under `featureEdges`, found once a mesh.
    var featureEdgeCache = FeatureEdgeCache()
    private var currentMatcap: Image?           // 3D mesh: a matcap sphere texture replacing the lit look (see matcap(_:))
    /// 3D mesh: the picture meshes are painted with inside a `painted` block,
    /// and what it takes to find a vertex's place in it. `nil` outside one.
    private var currentPicturePaint: PicturePaint?
    /// 3D mesh: whether meshes draw as depth alone (inside an `occluding` block).
    private var currentOccluding = false
    var currentFont: ActiveFont = .outline(.systemMedium)   // active text font (see textFont / drawText)
    var textPixelSize: Double = 24               // rendered glyph height in points (see textSize)
    var textAlignH: HorizontalTextAlign = .left           // horizontal text anchor (see textAlign)
    var textAlignV: VerticalTextAlign = .baseline       // vertical text anchor (see textAlign)
    var textRenderMode: TextMode = .outline      // outline vs SDF-atlas text (see textMode)
    var textWritingDirection: TextDirection = .automatic   // base line direction (see textDirection)
    var textJustifies: Bool = false              // stretch wrapped lines to the box (see textJustify)
    var textHangsPunctuation: Bool = false       // let a stop or comma sit past a line end (see textHangingPunctuation)
    /// What the block being drawn right now is stretched to, set by the box form of
    /// `drawText` for the length of that one call. Nothing else may set it: only a
    /// box knows how far a line should run.
    var textJustification: TextJustification? = nil
    /// Whether the block being drawn right now may hang a stop past a line end. Set
    /// by the box form of `drawText` for the length of that one call, and for the
    /// same reason justification is: only a box has an edge to hang past.
    var textHangsInBox = false
    var tintColor: Color? = nil                  // multiplies drawImage texels; nil = untinted (see tint / noTint)
    var imageSamplingMode: ImageSampling = .linear   // how drawImage reads a picture drawn larger than it is
    var currentBlend: BlendMode = .normal        // how shapes combine with the canvas (see blendMode)
    var currentDepth: Float? = nil               // depth-buffer value for 2D draws in a 3D scene; nil = draw over (see depth(at:))

    /// The active symmetry folds (see `symmetry(_:mirrored:)`): canvas-space
    /// transforms, the identity first, that every 2D draw call is replicated
    /// through. `nil` = off (the default). Drawing state like the fill, saved by
    /// `withState`; the folds are canvas-space constants, so they stay valid as
    /// the transform stack keeps moving under them.
    private(set) var symmetryFolds: [matrix_float3x3]?

    /// True while `replicated(_:)` runs its primary body, so a nested emission
    /// path (a stroke funnel called inside a wrapped fill body) emits once and
    /// lets the outer wrapper do the replication. Internal so the emission
    /// funnels in the other `Drawer+*` files can consult it.
    private(set) var isReplicating = false

    /// When true the canvas is *not* cleared each frame — drawing piles up across
    /// frames on a persistent accumulation surface instead (see `noClear` /
    /// `clearEachFrame`). A mode, not per-frame state: it persists until changed.
    /// The renderer reads it to route through the accumulation target; calling
    /// `background(_:)` while it's on wipes the pile (the long-exposure reset),
    /// reported through `backgroundSetThisFrame`.
    private(set) var accumulates: Bool = false

    /// How many bits the accumulation surface keeps per channel while
    /// `accumulates` is on (`noClear(precision:)`): half float by default, or
    /// single precision for a pile built from samples too faint for half float
    /// to keep adding. A mode like `accumulates`; the renderer starts a fresh
    /// surface when it changes.
    private(set) var accumulationPrecision: LayerPrecision = .float16

    /// How the linear-float frame is mapped to the 8-bit display in the present
    /// pass (see `toneMap` / `ToneMap`). A frame-wide mode, not per-shape state:
    /// one mapping over the finished frame, so it persists until changed and is
    /// not saved by `withState`. `.clamp` (the default) reproduces the prior
    /// clip-to-[0,1] look. The renderer reads both when it runs the present pass.
    private(set) var toneMapMode: ToneMap = .clamp
    /// Linear exposure multiplier applied before the tone-map (1 = unchanged).
    private(set) var toneMapExposure: Double = 1

    /// Whether `background(_:)` was called during the frame being recorded. Reset
    /// at the start of each frame and set by `background(_:)`. Only consulted by
    /// the renderer in accumulation mode, where it means "wipe the persistent
    /// canvas to the background color this frame" (otherwise the frame loads the
    /// accumulated pile). In the ordinary clear-each-frame path it's ignored — the
    /// frame always clears.
    private(set) var backgroundSetThisFrame: Bool = false

    // MARK: Per-frame geometry (reset every frame)

    var vertices: [OllinVertex] = []

    /// Instanced SDF shapes recorded this frame (see `SDFInstance`).
    var sdfInstances: [SDFInstance] = []

    /// Composed SDF fields (combinator groups) recorded this frame, plus the flat
    /// instruction nodes they index into (see `SDFGroupInstance` / `SDFNode` and
    /// ShaderCombinator.metal). One `drawSDF` call appends one group + its nodes.
    var sdfGroups: [SDFGroupInstance] = []
    var sdfNodes: [SDFNode] = []
    var sdf3DGroups: [SDF3DGroupInstance] = []
    var sdf3DNodes: [SDFNode3D] = []
    /// When `drawSDF3D` writes a field's program with skips. A setting of the
    /// drawer rather than of a frame, so a test can draw one field both ways.
    var sdf3DSkipPolicy = SDF3D.SkipPolicy.automatic
    /// The volumes drawn this frame (`drawVolume`), in call order. They sit
    /// outside `batches`: each composites over its pass's finished geometry.
    var volumeDraws: [VolumeDraw] = []

    /// The open scoped-combine blocks (`smoothUnion { … }` etc.). While the stack is
    /// non-empty, SDF region draw calls are captured as `SDF` leaves into the innermost
    /// frame instead of drawn; closing the outermost frame builds the field and draws
    /// it. `combineGroupTransform` is the CTM when the outermost block opened, so a leaf
    /// drawn under a changed CTM lands in the group's field space.
    var combineStack: [CombineFrame] = []
    var combineGroupTransform: matrix_float3x3?
    var combineGroupModel: simd_double4x4?
    var warnedNonCombinable = false
    var warnedMeshInCombine = false
    var warnedSculptVerbOutside = false

    /// Textured-quad vertices recorded this frame (see `drawImage`). Each image
    /// draw appends 6 vertices (two triangles), the first and the third opposite
    /// corners of its quad, to the `.image` batch that carries its texture: an
    /// image batch is always whole quads in that order, which is what lets the
    /// vertex stage find a quad's own part of the picture.
    var imageVertices: [OllinImageVertex] = []

    /// SDF-atlas text quads recorded this frame (see `drawAtlasText`). Each glyph
    /// is 6 vertices (two triangles) sampling the font's atlas; reuses the image
    /// vertex layout (position + uv + `tint` as the fill color).
    var glyphVertices: [OllinImageVertex] = []

    /// 3D point-cloud splats recorded this frame (see `drawPointCloud`). World-space
    /// points drawn through `camera3D`; each is one instanced camera-facing quad.
    private(set) var points: [OllinPoint] = []

    /// Lines through the camera recorded this frame (see `drawLine3D`), split by
    /// coverage: triangles whose three corners are fully covered (the core, which
    /// writes depth) and the rest (the fringe, which only tests it). Each run is
    /// addressed by its `.lines3D` batch's explicit start and count.
    var lineCoreVertices: [OllinLineVertex] = []
    var lineFringeVertices: [OllinLineVertex] = []

    /// Solid 3D mesh vertices recorded this frame (see `drawMesh`). The model
    /// matrix and its normal matrix are baked in CPU-side, so these are world-space
    /// positions + normals drawn through `camera3D`; triangle indices are expanded
    /// into this flat list (no index buffer), matching the 2D triangle path.
    private(set) var meshVertices: [OllinMeshVertex] = []
    /// The center of the frame's drawn mesh geometry, walked once per frame on
    /// first use (the cache clears with the vertices), or nil while the frame holds
    /// no plain mesh. What a traced point light's shadow softness is measured
    /// against, so the penumbra belongs to the light and the scene and not to
    /// where the camera aims.
    var meshBoundsCenter: SIMD3<Float>? {
        if let cached = meshBoundsCache, cached.count == meshVertices.count { return cached.center }
        var lo = SIMD3<Float>(repeating: .greatestFiniteMagnitude)
        var hi = SIMD3<Float>(repeating: -.greatestFiniteMagnitude)
        meshVertices.withUnsafeBufferPointer { verts in
            for v in verts {
                let p = SIMD3<Float>(v.position.x, v.position.y, v.position.z)
                lo = simd_min(lo, p); hi = simd_max(hi, p)
            }
        }
        let center: SIMD3<Float>? = meshVertices.isEmpty ? nil : (lo + hi) * 0.5
        meshBoundsCache = (meshVertices.count, center)
        return center
    }
    private var meshBoundsCache: (count: Int, center: SIMD3<Float>?)?

    /// Base-mesh vertices for this frame's instanced draws (see
    /// `drawMeshInstanced`): LOCAL space, indices expanded, the model matrix NOT
    /// baked in (each instance applies its own on the GPU). One run per instanced
    /// batch, addressed by the batch's explicit start/count.
    private(set) var instancedMeshVertices: [OllinMeshVertex] = []

    /// Per-copy placements for this frame's instanced draws: the composed
    /// local -> world matrix (the CTM at draw time times the instance's own) plus
    /// the per-copy tint. One run per instanced batch.
    private(set) var meshInstances: [OllinMeshInstance] = []

    /// The active 3D camera, or `nil` for a 2D frame (the default). Per-frame state
    /// like the geometry — set with `camera`/`perspective`/`ortho`, reset each
    /// frame. When set, the renderer allocates a depth buffer and draws 3D geometry
    /// through it; a 2D-only frame leaves it `nil` and is untouched.
    ///
    /// Measured from `worldOrigin`, like every place the renderer reads. The camera
    /// in the sketch's own world is `sketchCamera`, and this one follows it.
    private(set) var camera3D: Camera3D?

    /// The camera in effect as the sketch set it (repaired, `Camera3D.drawable`),
    /// in the sketch's own world: what answers the sketch's questions.
    private(set) var sketchCamera: Camera3D? {
        didSet {
            projector = nil
            camera3D = sketchCamera?.measured(from: worldOrigin)
        }
    }

    /// The point this frame's 3D is measured from on its way to the GPU, worked
    /// out from the first camera the frame sets (`worldOrigin(for:)`) and kept to
    /// the frame's end. The world's center until then, and for a scene near it.
    private(set) var worldOrigin = Vector3.zero
    private var hasWorldOrigin = false

    /// Settle the frame's origin when its first camera arrives. Nothing 3D is
    /// drawn before that, so there is only the transform to work out again. A
    /// spatial export writes the sketch's own world and never moves it.
    private func settleWorldOrigin(for camera: Camera3D) {
        guard !hasWorldOrigin else { return }
        hasWorldOrigin = true
        guard spatialRecorder == nil else { return }
        worldOrigin = Drawer.worldOrigin(for: camera)
        if worldOrigin != .zero { setWorldModel(worldModel, isIdentity: worldIsIdentity) }
    }

    /// `sketchCamera` worked out for the viewport it was last asked about, so a sketch
    /// that places ten thousand labels pays for the camera's arithmetic once.
    private var projector: CameraProjector?

    /// The camera in effect, ready to project and cast rays on a surface of `size`.
    /// `nil` without a camera or a size.
    func cameraProjector(for size: Vector2) -> CameraProjector? {
        if let projector, projector.size == size { return projector }
        guard let camera = sketchCamera else { return nil }
        projector = CameraProjector(camera, size: size)
        return projector
    }

    /// The camera each layer set for itself this frame, by the layer's identity.
    /// A camera set inside a `withTarget` block belongs to that layer: its pass
    /// draws through it, and the canvas keeps its own. A layer that set none is
    /// drawn through the canvas's. Per-frame, and in the sketch's own world, like
    /// `sketchCamera`.
    private(set) var layerCameras: [ObjectIdentifier: Camera3D] = [:]

    /// The first layer to set a camera this frame. A frame whose canvas set none
    /// borrows the one that layer is drawn through once the drawing is done
    /// (`endFrame`), for the passes that belong to the frame rather than to a surface.
    private var firstLayerWithCamera: ObjectIdentifier?

    /// The open layer blocks as the camera sees them: each layer and the camera
    /// that was current when its block opened, restored when it closes. Kept
    /// apart from `targetStack`, which a batch recording sets aside, so a camera
    /// set while recording inside a layer's block is still the layer's.
    private var layerCameraScopes: [(target: RenderTarget, outer: Camera3D?)] = []

    /// The canvas's camera as the sketch set it, whatever layer block is open.
    var canvasSketchCamera: Camera3D? {
        if let outermost = layerCameraScopes.first { return outermost.outer }
        return sketchCamera
    }

    /// The size, in points, of the surface drawing lands on right now: the
    /// innermost open layer's, else `canvas`. What a projection through the
    /// current camera is measured against.
    func surfaceSize(canvas: Vector2) -> Vector2 {
        currentTarget.map { Vector2(Double($0.width), Double($0.height)) } ?? canvas
    }

    /// The camera `target`'s pass draws through: its own when it set one this
    /// frame, else the canvas's. Read between frames (by the renderer), when no
    /// layer block is open and `camera3D` is the canvas's.
    func camera(for target: RenderTarget?) -> Camera3D? {
        if let target, let own = layerCameras[ObjectIdentifier(target)] {
            return own.measured(from: worldOrigin)
        }
        return camera3D
    }

    /// Run `body` with `camera3D` reading as the camera `target`'s pass draws
    /// through, for the renderer while it encodes that pass: everything a pass
    /// asks of the camera (the view and projection, the lighting's eye, the fog's
    /// framing, a light given in camera space, the depth it hands on) then
    /// answers for the layer's own view. A layer with no camera of its own, and
    /// the canvas, run `body` with nothing changed.
    func withPassCamera<T>(for target: RenderTarget?, _ body: () throws -> T) rethrows -> T {
        guard let target, !layerCameras.isEmpty,
              let own = layerCameras[ObjectIdentifier(target)] else { return try body() }
        let canvas = sketchCamera
        // The one answer that stays the frame's: the shadow maps were rendered
        // once, around the frame's camera, before any pass was drawn.
        shadowFitCamera = own == canvas ? nil : camera3D
        sketchCamera = own
        defer {
            sketchCamera = canvas
            shadowFitCamera = nil
        }
        return try body()
    }

    /// The camera the frame's shadow maps were fitted around, while a layer's
    /// pass draws through another one (`withPassCamera`); nil everywhere else,
    /// where `camera3D` is that camera. A directional, spot, or panel caster's
    /// map is a box or a frustum placed by the camera's target and its distance,
    /// so a pass that samples the map must pack its casters from the camera the
    /// map was rendered for, whatever eye the pass itself looks from.
    private(set) var shadowFitCamera: Camera3D?

    /// One pixel's cone under the frame's camera at the size the frame renders at,
    /// which a traced hit reads its maps' level from: above zero, the angle a pixel
    /// subtends in radians (a perspective camera); below zero, minus a pixel's width
    /// in world units (an orthographic one); zero until a render has set it, and a
    /// hit then reads full size. The renderer writes it once a frame, ahead of
    /// everything that shades (`encodeLightCull`), since the drawer holds no
    /// render size of its own.
    var tracedPixelCone: Float = 0

    /// Last frame's camera, kept across `beginFrame`: the cross-frame half of the
    /// motion-blur velocity computation (the mover registry's camera sibling). It
    /// lives here rather than on a renderer history slot so the live, repeat, and
    /// headless-export paths all read the same value: `beginFrame` runs once per
    /// `draw()` on every path, so exported frame k sees frame k-1's camera exactly
    /// like the live window does. `nil` before the first frame that draws a camera;
    /// with no previous camera nothing has moved yet, so there is nothing to blur.
    /// Kept in the sketch's own world, since each frame has an origin of its own.
    private(set) var previousSketchCamera: Camera3D?

    /// Last frame's camera measured from this frame's origin, which is how the
    /// renderer compares the two.
    var previousCamera3D: Camera3D? { previousSketchCamera?.measured(from: worldOrigin) }

    /// One declared mover's mesh range this frame (`withMotion`): the vertices
    /// `[start, start + count)` of `meshVertices`, plus the transform that takes
    /// their baked *current* world-space positions back to where last frame's
    /// model matrix put them (prevModel · inverse(curModel)). The renderer's
    /// velocity pass re-renders these ranges to give temporal AA exact history
    /// for world-space movers; everything else keeps the depth-reprojection
    /// fallback. Recorded in draw order (the determinism rule). A mesh that
    /// changed shape (`drawMesh(_:previous:)`) carries `previousStart` instead:
    /// the index of its first entry in `moverPreviousPositions`, one baked
    /// previous world position per expanded vertex of the range, and the
    /// velocity pass reads those rather than applying `previousOfCurrent`
    /// (left the identity); -1 means the transform-only form.
    struct MoverRange {
        var start: Int
        var count: Int
        var previousOfCurrent: simd_float4x4
        var previousStart: Int = -1
    }

    /// A mover's cross-frame identity: the `withMotion` call site, its occurrence
    /// index among same-site calls this frame, and the draw's index within that
    /// block. The `SSRSlotKey` rule applies: a call-site key, never a frame-wide
    /// ordinal, or a sketch that only conditionally opens an *earlier*
    /// `withMotion` block would shift every later block onto another mover's
    /// history.
    private struct MoverKey: Hashable {
        let source: String
        let occurrence: Int
        let draw: Int
    }

    /// The open `withMotion` blocks (innermost last): call-site identity plus a
    /// running draw count, so each mesh draw inside a block gets its own key.
    private struct MoverContext {
        let source: String
        let occurrence: Int
        var draws = 0
    }

    /// Mover ranges recorded this frame, in draw order. The renderer's velocity
    /// pass iterates this array directly (never a Dictionary, the determinism
    /// rule); reset each frame.
    private(set) var moverRanges: [MoverRange] = []

    /// The deforming movers' previous world positions this frame
    /// (`drawMesh(_:previous:)`): last frame's vertex positions, expanded in the
    /// mesh's index order like `meshVertices` and baked through last frame's
    /// model matrix, so the velocity pass reads each vertex's own previous
    /// position from a buffer of these. Indexed by `MoverRange.previousStart`;
    /// reset each frame with the ranges.
    private(set) var moverPreviousPositions: [SIMD4<Float>] = []

    /// The previous positions the `drawMesh(_:previous:)` entry hands the mover
    /// recorder through the ordinary `drawMesh(_:)` body; nil on every other draw.
    private var pendingPreviousPositions: [Vector3]?

    /// One declared mover's instanced draw this frame (`drawMesh(_:instances:)`
    /// inside `withMotion`): its base-mesh run in `instancedMeshVertices`, its
    /// copies in `meshInstances`, and where last frame's placement of each copy
    /// starts in `moverPreviousInstances`, copy *i* matched to copy *i*. The
    /// velocity pass draws each copy twice over, through this frame's matrix and
    /// last frame's. Recorded in draw order, like `moverRanges`.
    struct InstancedMoverRange {
        var vertexStart: Int
        var vertexCount: Int
        var instanceStart: Int
        var instanceCount: Int
        var previousStart: Int
    }

    /// Instanced mover ranges recorded this frame, in draw order; reset each frame.
    private(set) var instancedMoverRanges: [InstancedMoverRange] = []

    /// Last frame's placement of every copy of this frame's instanced movers, one
    /// world matrix a copy, indexed by `InstancedMoverRange.previousStart`.
    private(set) var moverPreviousInstances: [simd_float4x4] = []

    /// Each instanced mover's copy placements from the frame it was last drawn,
    /// under the same keys as `moverHistory` and pruned the same way. A frame
    /// whose copy count differs from the one before keeps no motion: the copies
    /// cannot be matched, so the list starts over.
    /// The placements are measured from the origin of the frame that drew them, and
    /// place the mesh's points as kept from that frame's anchor (`anchor(of:)`).
    private var instancedMoverHistory: [MoverKey: (models: [simd_float4x4], origin: Vector3, anchor: Vector3,
                                                   frame: UInt64)] = [:]

    /// Whether this frame declared any mover the velocity pass draws.
    var hasMovers: Bool { !moverRanges.isEmpty || !instancedMoverRanges.isEmpty }

    /// Each mover key's model matrix from the frame it was last drawn. Persists
    /// across frames (it *is* the cross-frame memory); entries not refreshed for
    /// a frame are pruned in `beginFrame`, so a mover that skips a frame starts
    /// over rather than computing a two-frame delta as if it were one.
    /// The matrices are the sketch's own, in doubles.
    private var moverHistory: [MoverKey: (matrix: simd_double4x4, frame: UInt64)] = [:]

    /// The recording frame index the mover history keys against, advanced once
    /// per `beginFrame` (so a frame-grab re-render, which re-encodes without
    /// re-recording, can't double-advance it).
    private var moverFrame: UInt64 = 0

    private var moverStack: [MoverContext] = []
    private var moverOccurrence: [String: Int] = [:]

    // MARK: Where a draw call was written

    /// Whether each shape records the call site that drew it, so a host can say
    /// which line of the file the pointer is over. Off unless a host asks: a
    /// sketch nobody is editing pays one branch per draw call and nothing else.
    var recordsSourceSites = false {
        // The shapes remembered so far were recorded under the other
        // setting: switched on, they are an older frame's (a frame with
        // tracking off clears nothing), and switched off, nobody is to read
        // them. A host that asks before the next frame gets nothing rather
        // than something stale.
        didSet { if recordsSourceSites != oldValue { sourcePickTargets.removeAll(keepingCapacity: true) } }
    }

    /// Forget the shapes remembered so far. A drawer that changes hands on a
    /// carried run holds the picks of the sketch it came from, each naming a
    /// line of that sketch's text.
    func forgetSourcePicks() { sourcePickTargets.removeAll(keepingCapacity: true) }

    /// The site of the draw call being served, set by the `Sketch` method the
    /// sketch called and cleared when it returns. One shape can append several
    /// instances (a symmetry fold, an arrow's line and head), and they all
    /// belong to the same line of the file.
    var currentSourceSite: SourceSite?

    /// The shapes drawn this frame that know where they came from, in draw
    /// order, so the last one under the pointer is the topmost. Reset each
    /// frame like the geometry it mirrors.
    private(set) var sourcePickTargets: [SourcePickTarget] = []

    /// Remember one shape as pickable, in the coordinates the call drew it in.
    /// No-op when no host is tracking, or for a shape drawn by the framework
    /// itself rather than by a line of the sketch.
    func recordSourcePick(_ region: SourcePickTarget.Region) {
        guard recordsSourceSites, let site = currentSourceSite else { return }
        sourcePickTargets.append(
            SourcePickTarget(site: site, transform: transform, region: region))
    }

    /// One light set: the lamps, the flat ambient, and the on/off mode in force at
    /// the moment a mesh was drawn. Drawing state (saved and restored by
    /// `withState`), so a block that sets its own lamps lights only what it draws.
    /// Equatable so two batches under identical lighting share one set.
    struct LightState: Equatable {
        var lights: [Light] = []
        var ambient: Color?
        var mode: LightingMode = .auto
    }

    /// The light state in force right now: drawing state, on the state stack. The
    /// *frame's* set (the one at stack depth 0) still accumulates over the whole
    /// `draw()`, exactly as the per-frame lights always did; a set made inside a
    /// `withState` block is captured as its own when a mesh batch opens under it.
    var lightState = LightState()

    /// The distinct *scoped* light sets this frame's mesh batches recorded, in
    /// first-use order. A batch's `lightSet` is 0 for the frame's own set and
    /// `i + 1` for `lightSets[i]`; the renderer packs one `OllinLighting` per set
    /// and binds the batch's. Reset each frame with the geometry.
    private(set) var lightSets: [LightState] = []

    /// How many light sets one frame may hold past its own. Each is another packed
    /// uniform and another linear comparison when a batch looks for its set, and
    /// past the inline lamp count another tile cull with its own pair of ring
    /// buffers, so the count is bounded rather than open. Sixteen in all is well
    /// past the cases the feature is for (a room or two with its own lamps, a flat
    /// overlay) and cheap enough not to think about. Beyond it the extras draw under
    /// the frame's own set with a note, rather than failing.
    static let maxScopedLightSets = 15

    /// The lamps of the frame's own set, which is what `addLight` accumulates and what every
    /// frame-level system (the shadow pass, fog shafts, the flare, caustics, the
    /// traced export) reads. A scoped set's lamps reach the meshes it draws and
    /// nothing else.
    var lights: [Light] { baseLightState.lights }

    /// Ambient light for the 3D mesh material — a flat term added to every lit
    /// surface (see `ambientLight`). The frame's own set's value; `nil` means none.
    var ambientLightColor: Color? { baseLightState.ambient }

    /// The light state at stack depth 0: the frame's own set. While the stack is
    /// empty that is simply the live state; inside a `withState` block it is the
    /// bottom entry's, which is what keeps the frame's rig accumulating whatever a
    /// block does to its own lamps.
    var baseLightState: LightState { stateStack.first?.lightState ?? lightState }

    /// The set a mesh batch opening right now belongs to: 0 for the frame's own
    /// set, else the scoped set's index in `lightSets` plus one (appending it if
    /// this is its first use). Only the lit kinds ask, so a 2D frame never builds
    /// a set at all.
    func resolveLightSet() -> Int {
        let live = lightState
        guard !stateStack.isEmpty, live != baseLightState else { return 0 }
        if let i = lightSets.firstIndex(of: live) { return i + 1 }
        guard lightSets.count < Drawer.maxScopedLightSets else {
            noteOnce("a frame holds its own light set plus \(Drawer.maxScopedLightSets) more; the extras drew under the frame's.")
            return 0
        }
        lightSets.append(live)
        return lightSets.count
    }

    /// The light state a set index names (0 = the frame's own), or the frame's own
    /// when an index outruns the list (nothing should, but a reader is never wrong).
    func lightState(forSet set: Int) -> LightState {
        guard set > 0, set - 1 < lightSets.count else { return baseLightState }
        return lightSets[set - 1]
    }

    /// The distinct IES profiles this frame's packed lights reference, in layer
    /// order (a packed light's `shaping.x` indexes this list). A frame-wide union
    /// across every light set, appended to as each set packs and cleared with the
    /// geometry, so repeated `makeLighting` calls agree and two sets' profiles
    /// share one array; the renderer bakes its profile texture array from it.
    private(set) var usedIESProfiles: [IESProfile] = []

    /// The distinct light cookies this frame's packed spots reference, in layer
    /// order (`shaping.y`); the cookie-array sibling of `usedIESProfiles`.
    private(set) var usedLightCookies: [LightCookie] = []

    /// Whether the frame's lights are culled per screen tile once there are more of
    /// them than the inline set holds. Always true in a sketch: it is the internal
    /// switch the cost measurement and the correctness test flip, since the culled and
    /// unculled frames must be the same picture, and the only honest way to show that
    /// is to render both. Off, every tile lists every light, which is brute-force
    /// forward lighting with the same shading code.
    var cullsLightTiles = true

    /// The frame's placed decals as packed GPU structs, in call order (a later
    /// decal composites over an earlier one), capped at `OLLIN_MAX_DECALS`.
    /// Per-frame state like `lights`; the encode routes every solid/textured
    /// mesh batch through the surface-mapped pipeline while any are placed.
    private(set) var placedDecals: [PlacedDecal] = []

    /// One placement: the decal's box, and where it stands in the sketch's own
    /// world. A placement can come before the frame's camera, so it is measured
    /// from the frame's origin when the list is packed.
    struct PlacedDecal {
        var position: Vector3
        /// The box's three axes, each divided by the box's size along it.
        var axes: (Vector3, Vector3, Vector3)
        var box: OllinDecal

        func gpu(from origin: Vector3) -> OllinDecal {
            let place = position - origin
            func row(_ a: Vector3) -> SIMD4<Float> { SIMD4<Float>(a.simd3, Float(-a.dot(place))) }
            var decal = box
            decal.row0 = row(axes.0)
            decal.row1 = row(axes.1)
            decal.row2 = row(axes.2)
            return decal
        }
    }

    /// The distinct decal images the frame's placements reference, in layer
    /// order (a placement's `params.x` indexes this list); the renderer bakes
    /// its decal texture array from it, the `usedLightCookies` arrangement.
    private(set) var usedDecals: [Decal] = []

    /// How the 3D mesh material is lit, per light set, so a scoped set can be
    /// `.off` (a flat, unlit body) while the frame around it stays lit.
    enum LightingMode {
        case auto    // nothing set → the default rig (solids look shaded out of the box)
        case custom  // the sketch set its own lights/ambient
        case off     // `noLights()` → flat, unlit surfaces
    }
    var lightingMode: LightingMode { baseLightState.mode }

    /// The image-based-lighting environment set this frame (see `Environment`), or `nil`
    /// for none. Per-frame state like the lights; when set, the renderer bakes its IBL
    /// maps once (cached by source) and the physically-based materials gather their
    /// ambient and reflections from it.
    private(set) var environment: Environment?
    /// The layer the environment is a feed of (`environment(.feed(layer))`),
    /// handed in with it: the frame's fill order reads it like a picture, so a
    /// layer the frame drew nothing into is filled empty before the
    /// environment is baked from it. Weak: the sketch owns its layers.
    private(set) weak var environmentLayer: RenderTarget?

    /// The last procedural sky's sun worked out, kept while the sky's three dials hold,
    /// so the packer, the backdrop, and the air ask the model once a frame (and a still
    /// sky once in all). Not drawing state.
    private var skySunMemo: SkySun?

    /// Whether this frame casts shadows (see `castShadows`). Per-frame state like the
    /// lights — reset each frame, set in `draw()`. When on, the scene's primary
    /// directional light casts; the renderer renders a depth pass from it and the mesh
    /// fragment dims that light where a receiver is occluded.
    private(set) var castsShadows = false

    /// Whether this frame adds contact shadows (see `contactShadows`). Per-frame state
    /// like the lights. When on (and a caster is active via `castShadows()`), the
    /// renderer marches a short screen-space ray from each mesh pixel toward the
    /// casting light through a scene-depth pre-pass, darkening the fine contact the
    /// shadow map's resolution and bias miss.
    private(set) var contactShadowsEnabled = false

    /// The contact-shadow ray's length in world units. nil = derive from the scene
    /// scale (2.5% of the camera's eye-to-target distance), so the default seats
    /// objects at any scene size. Per-frame state, set alongside `contactShadowsEnabled`.
    private(set) var contactShadowLength: Double?

    /// Whether this frame ray-traces scene reflections off its physically-based surfaces
    /// (see `rayTracedReflections`). Per-frame state like the lights. When on (and the
    /// device can trace from the render stages), a PBR metal's environment reflection is
    /// replaced by a traced reflection of the actual scene; the renderer builds the caster
    /// acceleration structure for it and sets `OllinLighting.rtReflections`. A no-op on a
    /// non-ray-tracing GPU (the IBL-prefilter reflection remains).
    private(set) var rayTracedReflectionsEnabled = false

    /// Whether this frame shows the scene *through* its transmissive surfaces without
    /// tracing it (see `sceneThroughGlass`). Per-frame state like the lights. When on,
    /// the renderer draws the frame once more with every transmissive surface taken out
    /// and the glass reads that layer along its own refracted direction, so a bottle
    /// standing in front of the scene carries the scene inside it on any Metal GPU.
    /// Inert when nothing in the frame transmits, and stood aside for by
    /// `rayTracedReflections`, which traces the same view against the real geometry.
    private(set) var sceneThroughGlassEnabled = false

    /// The lens flare this frame adds, or nil for none (see `lensFlare`). Per-frame
    /// state like the lights. When set, the renderer works out the ghosts the lens
    /// makes of each bright source and adds them to the resolved frame in linear
    /// light, before the tone map. A no-op without a perspective 3D camera and at
    /// least one light.
    private(set) var lensFlareSetting: LensFlare?

    /// Whether this frame gathers real-time global illumination (see `globalIllumination`).
    /// Per-frame state like the lights. When on (and the device can trace), the renderer
    /// keeps a grid of irradiance probes over the scene, re-traced each frame, and the lit
    /// surfaces sample bounce light from them. A no-op on a non-ray-tracing GPU.
    private(set) var globalIlluminationEnabled = false

    /// Whether this frame renders caustics (see `caustics`): light focused through
    /// transmissive glass and off polished metal, photon-traced from the caster light
    /// and splatted onto the rough surfaces it lands on. Per-frame state like the
    /// lights. A no-op on a non-ray-tracing GPU, and inert when no material casts.
    private(set) var causticsEnabled = false

    /// The caustics brightness multiplier (1 = physical) and the dispersion amount
    /// (0 = none, 1 = full rainbow split at every refraction). Per-frame state,
    /// set alongside `causticsEnabled`.
    private(set) var causticsIntensity: Double = 1
    private(set) var causticsDispersion: Double = 0

    /// The caustics quality tier (`causticsQuality(_:)`): the renderer maps it to a
    /// photon budget and an emission-map size. Persistent like `shadowQualitySetting`,
    /// not per-frame.
    private(set) var causticsQualitySetting: RenderQuality = .default

    /// The GI intensity: a multiplier on the sampled bounce light (1 = physical).
    /// Per-frame state, set alongside `globalIlluminationEnabled`.
    private(set) var giIntensity: Double = 1

    /// Whether this frame temporally anti-aliases the 3D scene (see
    /// `temporalAntialiasing`). Per-frame state like the lights. When on (and a 3D
    /// camera is active), the renderer jitters the projection sub-pixel each frame
    /// and accumulates the resolved frames, so edges refine past MSAA; the
    /// headless/export path instead averages N deterministically jittered renders
    /// within each frame. Works on any Metal GPU (no ray tracing involved).
    private(set) var temporalAAEnabled = false

    /// How much this frame widens the shading roughness of the lit meshes by the
    /// spread of shading normals each pixel covers (see `specularAntialiasing`).
    /// Per-frame state like the lights, and 0 (the default) is off: the fragments
    /// then skip their normal derivatives and shade byte-identically. The value is
    /// the caller's strength; the renderer turns it into the image-space filter
    /// variance the shader reads.
    private(set) var specularAAStrength: Double = 0

    /// Whether this frame temporally upscales the 3D scene (see
    /// `temporalUpscaling`). Per-frame state like `temporalAAEnabled`. When on
    /// (and a 3D camera is active, on a supporting GPU), the live renderer draws
    /// the whole frame at a reduced resolution and reconstructs the full-size
    /// canvas from the jittered history: quality headroom for a heavy scene.
    /// The headless/export path never upscales: it renders at full resolution
    /// with the deterministic temporal-AA supersample instead, so an export is
    /// always full quality and byte-stable.
    private(set) var temporalUpscalingEnabled = false

    /// The upscaling tier (`temporalUpscaling(_:)`): the renderer maps it to a
    /// render-resolution fraction, clamped to what the GPU supports. Meaningful
    /// while `temporalUpscalingEnabled` is set.
    private(set) var temporalUpscalingQuality: RenderQuality = .default

    /// Whether this frame asks for a made frame between the drawn ones (see
    /// `frameInterpolation`). Per-frame state like `temporalAAEnabled`. When on
    /// (and a 3D camera with a field of view is active, on a supporting GPU),
    /// the live window draws on every other refresh and shows a frame built
    /// from the two drawn either side of it on the refresh between. The
    /// headless/export path never interpolates: it writes every frame the
    /// sketch drew, so an export holds only real frames.
    private(set) var frameInterpolationEnabled = false

    /// Whether this frame motion-blurs the 3D scene (see `motionBlur`). Per-frame
    /// state like `temporalAAEnabled`. When on (and a 3D camera is active), the
    /// renderer streaks the resolved frame along per-pixel screen motion: camera
    /// motion from the depth buffer, per-object motion from `withMotion` blocks.
    private(set) var motionBlurEnabled = false

    /// The canvas depth of field this frame (see `depthOfField`), nil when off.
    /// Per-frame state like `motionBlurEnabled`; the lens itself is the camera's.
    struct DepthOfFieldSetting: Equatable {
        var focusRange: Double
        var maxBlur: Double
        var quality: RenderQuality
    }
    private(set) var depthOfFieldSetting: DepthOfFieldSetting?

    /// The blur's shutter: the fraction of a frame interval the virtual shutter
    /// stays open, so 0.5 is the film-standard 180-degree shutter (a streak half
    /// the frame-to-frame travel), 1 a full-interval smear, and values past 1 an
    /// artistic overdrive. Meaningful while `motionBlurEnabled` is set.
    private(set) var motionBlurShutter: Double = 0.5

    /// The global-illumination quality parameter (`globalIlluminationQuality`): a persistent
    /// `RenderQuality` tier (not reset each frame, like `shadowQualitySetting`) the renderer
    /// resolves to rays per probe per update (per GPU, like the shadow rays) and, on the
    /// headless path, whole in-frame convergence iterations. The probe *grid* stays at its
    /// fixed budget on every tier: more rays refine the same estimate, but a tier-driven
    /// grid would move the probes themselves, and `.default`'s automatic lift on export
    /// would then light an export differently from the live window.
    private(set) var giQualitySetting: RenderQuality = .default

    /// The ray-traced-reflection resolution parameter (`reflectionQuality`): a persistent
    /// `RenderQuality` tier (like `giQualitySetting`) the renderer resolves to the fraction
    /// of the drawable the deferred reflection layer traces at. `.performance` halves it in
    /// each direction, so the trace does a quarter of the work; the other tiers keep it
    /// full size. An export resolves `.default` up to `.detail`, so exported art is never
    /// downscaled unless a sketch asks for `.performance` outright.
    private(set) var reflectionQualitySetting: RenderQuality = .default

    /// How many surfaces one reflected ray may shade along its chain (`reflectionBounces`):
    /// a persistent setting like `reflectionQualitySetting`, clamped to 2…8. 2 is the
    /// shipped pair (the hit, then its own mirror image, which ends at the environment);
    /// more keeps the tunnel going where a mirror faces a mirror, at one more traced ray
    /// per reflected pixel per step.
    private(set) var reflectionBouncesSetting: Int = 2

    /// Whether a rough surface's reflection is traced as a *lobe* (`glossyReflections`):
    /// a persistent setting like `reflectionBouncesSetting`. Off, one reflected ray is a
    /// mirror ray, and roughness is served by fading that mirror into the prefiltered
    /// environment, so a satin floor shows the sky where it should show a blurred room.
    /// On, each ray is spread by the surface's own microfacet distribution and the
    /// neighborhood estimator gathers its neighbors' rays back into one integral.
    private(set) var glossyReflectionsEnabled = false

    /// The roughness a traced glossy lobe reaches. Past it the lobe is wide enough that
    /// the prefiltered environment is the honest answer, and the ray budget buys nothing;
    /// the lit fragment fades into that environment over the last fifth of the range.
    static let glossyReflectionCeiling: Float = 0.75

    /// The soft-shadow quality parameter (`shadowQuality`/`shadowSamples`), a persistent setting
    /// (not reset each frame, like `toneMap`): more rays give a smoother ray-traced penumbra
    /// at proportional GPU cost. A `Quality` tier scales with the GPU (the renderer resolves
    /// it, so a hardware-RT GPU gets a richer level than a software-RT one); an absolute count
    /// pins an exact value. Only the ray-traced point path reads it; directional/spot and the
    /// non-RT cube fallback ignore it.
    private(set) var shadowQualitySetting: ShadowQualitySetting = .tier(.default)

    /// How soft a cast shadow's penumbra is, 0…1. 0 = a hard edge (the legacy 3×3 PCF, so
    /// `shadowSoftness(0)` is byte-identical to the old look); the 0.5 default is contact-
    /// hardening soft (PCSS for the directional/spot 2D maps); 1 = very soft. It drives the
    /// ray-traced point caster's area-light radius too, so one parameter softens every caster kind.
    private(set) var shadowSoftnessAmount: Double = 0.5

    /// The raymarched-3D-SDF (`drawSDF3D`) quality intent: a `RenderQuality` tier the renderer
    /// resolves to a march-step budget + internal render scale, or an exact step count. Read
    /// only by the raymarch path; `.tier(.default)` reproduces the pre-dial constants.
    private(set) var raymarchQualitySetting: RaymarchQualitySetting = .tier(.default)

    /// Atmosphere (`fog`): the fog's ambient in-scatter color, or nil while this frame set
    /// none. Per-frame state like the lights (set in `draw()`, reset each frame).
    private(set) var fogColor: Color? = nil
    /// The fog's extinction density at height 0, in inverse world units (0.1 fades a surface
    /// about halfway to the fog color over 7 units). Meaningful while `fogColor` is set.
    private(set) var fogDensity: Double = 0
    /// How the fog thins with world height y (density is `fogDensity · e^(−falloff·y)`);
    /// 0 = the same thickness everywhere.
    private(set) var fogHeightFalloff: Double = 0
    /// A fog given as a `Fog` value, measured against the camera rather than in
    /// world units: its density and falloff are worked out at pack time from the
    /// framing in force. nil while the frame's fog was given in world units.
    private(set) var fogValue: Fog? = nil
    /// Aerial perspective (`aerialPerspective`): true while this frame chose the
    /// wavelength-split atmosphere over classic fog. Per-frame state like the lights;
    /// the two models are exclusive, so setting either clears the other.
    private(set) var aerialActive = false
    /// The aerial extinction density (the green channel's, in inverse world units), or
    /// nil to derive it from the camera framing at pack time so a bare call reads
    /// alike at any scene scale (the contact-shadow default's rule).
    private(set) var aerialDensity: Double? = nil
    /// The aerosol (haze) fraction of the aerial extinction, 0…1: 0 is the pure
    /// molecular blue-shift, 1 a gray haze with a strong forward halo.
    private(set) var aerialHaziness: Double = 0.3
    /// An explicit world direction toward the sun, or nil to resolve one from the
    /// `.sky` environment, the first directional light, or a default elevation.
    private(set) var aerialSun: Vector3? = nil
    /// Volumetric light (`volumetricLight`): the in-scatter gain on the shaft march; 0 = no
    /// march. Per-frame like the lights.
    private(set) var volumetricAmount: Double = 0
    /// The shaft march's Henyey-Greenstein anisotropy, −1…1: positive scatters forward
    /// (beams glow looking toward the light), 0 is even in every direction.
    private(set) var volumetricAnisotropy: Double = 0.5
    /// The volumetric march's step budget: a `RenderQuality` tier the renderer resolves per
    /// path (live vs export), or an exact step count. Persistent like `shadowQualitySetting`.
    private(set) var volumetricQualitySetting: VolumetricQualitySetting = .tier(.default)

    /// The shadow map resolution the renderer renders the depth pass into. Kept here
    /// only to size the normal-offset bias in world units (`shadowTexelWorld`); the
    /// renderer owns the actual texture and must use the same value (`MetalRenderer`).
    static let shadowMapResolution = 2048
    /// The per-face resolution of the omnidirectional (point) shadow cube. Same role as
    /// `shadowMapResolution` for the cube bias, and the fragment sizes its own bias from
    /// the same number, so it lives in the shared header rather than in two places.
    static let pointShadowMapResolution = Int(OLLIN_POINT_SHADOW_RESOLUTION)

    /// The default lighting rig — used when a sketch draws meshes without setting any
    /// light, so a solid is shaded out of the box. It *is* `LightingPreset.standard`
    /// (one source of truth): the `lights()` convenience installs the same preset.
    static var defaultAmbient: Color { LightingPreset.standard.ambient }
    static var defaultLights: [Light] { LightingPreset.standard.lights }

    /// The lights actually shading this frame: none when lighting is off or an
    /// environment is standing in for the rig, the default rig when nothing was
    /// set, and the sketch's own once it sets any. What the renderer packs, and
    /// what a spatial export writes out, so the two can't disagree about which
    /// lights the frame had.
    var activeLights: [Light] { activeLights(in: baseLightState) }

    /// The same for one light set by index (0 = the frame's own).
    func activeLights(inSet set: Int) -> [Light] { activeLights(in: lightState(forSet: set)) }

    /// The same for one light set: what that set's meshes actually shade against. A
    /// procedural sky's sun joins after the set's own lamps whenever it lights that set
    /// (`skySunJoins`), so every reader of the packed list (the shadow pass, the shafts,
    /// the traced export, the light grid) sees it as one more directional light.
    func activeLights(in state: LightState) -> [Light] {
        switch state.mode {
        case .off: []
        case .auto: environment != nil ? skySunLights(for: state) : Drawer.defaultLights
        case .custom: resolvedLights(state.lights) + skySunLights(for: state)
        }
    }

    // MARK: The sky's sun

    /// The sun of the frame's procedural `.sky`, or nil for any other environment.
    func skySun() -> SkySun? {
        guard let env = environment, case .sky(let turbidity, let elevation, let albedo) = env.source
        else { return nil }
        let turb = min(max(turbidity, 1), 10)
        let a = min(max(albedo, 0), 1)
        let e = min(max(elevation, 0.001), Double.pi / 2 - 0.001)
        if let memo = skySunMemo, memo.turbidity == turb, memo.groundAlbedo == a, memo.elevation == e {
            return memo
        }
        let sun = SkySun(turbidity: turb, elevation: e, groundAlbedo: a)
        skySunMemo = sun
        return sun
    }

    /// Whether the sky's sun lights a light set: the environment is a `.sky` whose
    /// `sunlight` allows it, the set is lit at all, and (under `.automatic`) the set
    /// places no directional light of its own, which would stand in as the sun.
    func skySunJoins(_ state: LightState) -> Bool {
        guard state.mode != .off, let env = environment, case .sky = env.source else { return false }
        switch env.sunlight {
        case .off: return false
        case .always: return true
        case .automatic: return !state.lights.contains { $0.kind == .directional }
        }
    }

    /// Whether the sky's sun lights the frame's own set. The frame-level systems follow
    /// it: the bake (whether the beam joins the exposure and the disc leaves the clear
    /// sky), the backdrop's disc, and the frame's resolved lights.
    var skySunLit: Bool { skySunJoins(baseLightState) }

    /// The sky's sun as a light, for a set it joins; empty otherwise.
    private func skySunLights(for state: LightState) -> [Light] {
        guard skySunJoins(state), let light = skySunLight() else { return [] }
        return [light]
    }

    /// The share of its beam the frame's cloudscape passes toward the sun, read off the
    /// sky's bake by the renderer before the frame's lights pack (`syncSkySunTransmittance`:
    /// a frame late in a window, exact in a headless frame). Nil while no bake has
    /// answered, when the sun keeps the clouds' expected share, 1 minus the coverage.
    var skySunTransmittance: Double?

    /// The sky's sun as a directional light: the beam less the clouds' share, in the units
    /// the sky's own image is drawn in (the bake's exposure, counted with the sun, times
    /// the environment's intensity), from where the backdrop draws the disc. The share is
    /// the cloud shell's transmittance toward the sun once the bake has reported it, so
    /// the light follows the clouds the backdrop shows (1 in a gap, next to nothing
    /// behind a thick cloud), and the clouds' expected share until then; the exposure
    /// keeps the expected share either way. Nil with no `.sky`, or with no beam left to
    /// cast (a sun behind a thick cloud, an intensity of zero).
    func skySunLight() -> Light? {
        guard let env = environment, let sun = skySun() else { return nil }
        let coverage = env.clouds?.coverage
        let exposure = Double(sun.exposure(sunLit: true, coverage: coverage))
        let share = skySunTransmittance ?? (1 - min(max(coverage ?? 0, 0), 1))
        let rgb = sun.beam * share * (exposure * env.intensity)
        let peak = max(rgb.x, rgb.y, rgb.z)
        guard peak > 0, peak.isFinite else { return nil }
        let color = Color(red: Color.linearToSrgb(rgb.x / peak),
                          green: Color.linearToSrgb(rgb.y / peak),
                          blue: Color.linearToSrgb(rgb.z / peak))
        let toward = SkySun.worldDirection(elevation: sun.elevation, rotation: env.rotation)
        return .directional(color, direction: toward * -1, intensity: peak)
    }

    /// The backdrop's sun disc for the skybox pass, two float4s: the direction toward the
    /// sun in the sky's own frame with the disc's angular radius, then its mean radiance
    /// in the sky's unit with the gate set. Nil unless the sun lights the frame under a
    /// clear sky (a cloudy sky keeps the disc in its bake, where the clouds dim it).
    var skySunDisc: [SIMD4<Float>]? {
        guard skySunLit, let env = environment, env.clouds == nil, let sun = skySun() else { return nil }
        let radiance = sun.beam / SkySun.solarSolidAngle
        let d = SkySun.bakedDirection(elevation: sun.elevation)
        return [SIMD4<Float>(d.x, d.y, d.z, Float(SkySun.solarRadius)),
                SIMD4<Float>(Float(radiance.x), Float(radiance.y), Float(radiance.z), 1)]
    }

    /// The sketch's own lights with every camera-relative one (`Light.Frame.camera`)
    /// turned into world space against this frame's `camera3D`, and the sky's sun after
    /// them while it lights the frame. A world light passes through as the same value,
    /// no arithmetic, so a frame with none of the other kind packs byte-identically.
    /// Every reader that wants a light's *place* reads this (the packer through
    /// `activeLights`, the lens flare, the ocean's sun, the caustics' gate); a reader
    /// that only asks a light's kind may read `lights` as set.
    var resolvedLights: [Light] {
        let own = resolvedLights(lights)
        guard skySunLit, let sun = skySunLight() else { return own }
        return own + [sun]
    }

    /// The same for one set's own lamps.
    func resolvedLights(_ set: [Light]) -> [Light] {
        let isFar = worldOrigin != .zero
        guard isFar || set.contains(where: { $0.frame == .camera }) else { return set }
        return set.map { light in
            // A light given in camera space is placed by the camera, which is
            // measured from the origin already.
            if light.frame == .camera { return light.resolved(in: camera3D) }
            return isFar ? light.measured(from: worldOrigin) : light
        }
    }

    /// Whether a depth scene (`drawDepthScene`) was recorded this frame. Like an
    /// active camera, it makes the renderer allocate the depth buffer — so a 2D
    /// sketch can prime depth from a depth map and composite 2D against it with no
    /// 3D camera. Reset each frame; the depth buffer is gated on this *or* a camera.
    var hasDepthScene = false

    /// True when this frame needs a depth buffer — an active 3D camera or a depth
    /// scene. The renderer reads it to allocate (and clear) the depth attachment.
    var usesDepthBuffer: Bool { camera3D != nil || hasDepthScene }

    /// Total GPU particles drawn this frame, summed across `.particles` batches —
    /// for the stats readout, since the particle buffer is GPU-resident and so isn't
    /// in any CPU vertex array (3D point splats live in `points`, counted directly).
    var particleCount: Int {
        batches.reduce(0) { $0 + ($1.kind == .particles ? $1.particleCount : 0) }
    }

    /// Compute dispatches recorded this frame (see `compute` / `Particles`), drained
    /// by the renderer into a compute encoder *ahead* of the geometry pass so a sim
    /// step and the draw that reads its output stay ordered within one frame. Reset
    /// each frame — but NOT by `background(_:)` (a dispatch is a sim step, not
    /// geometry to wipe).
    private(set) var dispatches: [RecordedDispatch] = []

    /// Where the frame's dispatches split around its layer passes: every dispatch
    /// before the first one that reads a layer drawn this frame runs ahead of the
    /// layers, and that one and every dispatch recorded after it run once the
    /// layers are drawn, so the recorded order holds on both sides. With no such
    /// dispatch, all of them run ahead, as before.
    var firstLayerReadingDispatch: Int {
        dispatches.firstIndex(where: \.readsLayer) ?? dispatches.endIndex
    }

    /// Whether this frame's clock is one a later run can come back to: an
    /// export's fixed step, or a take playing back its recorded one. Work whose
    /// only purpose is to make a run repeat (the neighbor search putting each
    /// cell in index order) is done only then. A live window follows the wall
    /// clock, where no two runs repeat anyway. Set by the sketch every frame.
    var runsOnFixedClock = false

    /// Standard per-frame constants bound into every dispatch at buffer index 10
    /// (`u.time`/`u.dt`/`u.resolution`/`u.mouse`/`u.frameCount`). `particleCount` is
    /// filled per dispatch by the renderer; `custom` per dispatch by the caller.
    /// Set once per frame by the runner via `setComputeFrame`.
    private(set) var computeUniforms = OllinComputeUniforms(
        resolution: .zero, mouse: .zero, time: 0, dt: 0,
        frameCount: 0, particleCount: 0, custom: .zero)

    /// Recorded geometry split into call-ordered runs, so triangles and SDF
    /// shapes composite in draw order rather than in two unordered passes.
    var batches: [GeometryBatch] = []
    var currentKind: GeometryKind?
    /// The blend mode of the currently-open batch, so a blend-mode change opens a
    /// fresh batch even when the geometry kind is unchanged.
    var currentBatchBlend: BlendMode = .normal
    /// The 2D depth of the currently-open batch, so a `depth(at:)`/`noDepth()`
    /// change opens a fresh batch even when kind and blend are unchanged.
    var currentBatchDepth: Float? = nil
    /// The shader paint of the currently-open batch, so a change of shader (or a
    /// step between a shader paint and a plain one) opens a fresh batch even when
    /// kind, blend, and depth are unchanged: one run draws through one pipeline.
    var currentBatchPaintShader: Shader? = nil
    /// The shader the primitive being recorded is painted with, set around its
    /// emission by the paint sites (`appendSDF`, `emitTriangle`, the fringe
    /// expander) and read by `ensureBatch`; `nil` under a color or a gradient.
    var currentPaintShader: Shader? = nil
    /// The stroke medium of the currently-open batch and the one the stroke being
    /// recorded is shaded in, set around its emission like `currentPaintShader`.
    var currentBatchMedium: StrokeMedium? = nil
    var currentPaintMedium: StrokeMedium? = nil
    /// The fill medium of the currently-open batch and the one the fill being
    /// recorded is shaded in, set around its emission the same way.
    var currentBatchFillMedium: FillMedium? = nil
    var currentPaintFillMedium: FillMedium? = nil
    /// The bands the fills under a medium were cut into lately (see `FillRings`).
    let fillRingCache = FillRingCache()
    /// Which medium stroke the currently-open batch holds, and which one is being
    /// recorded: each medium stroke is a batch of its own, since its one coat is
    /// drawn and then cleared from the stencil before the next stroke lays its own
    /// (see `GeometryBatch.medium`). `nil` outside a medium stroke.
    var currentBatchCoat: Int? = nil
    var currentPaintCoat: Int? = nil
    /// Medium strokes recorded this frame, the source of `currentPaintCoat`.
    var mediumStrokeCount = 0
    /// The shaders baked this frame as mesh surfaces (`paintBake(_:)`), one layer
    /// each however many meshes read it; per frame, like the layers themselves.
    private var paintBakes: [Shader: RenderTarget] = [:]
    /// The side, in pixels, of the square layer a shader fill is baked into for a
    /// mesh to read as its texture.
    static let paintBakeSize = 1024

    // MARK: Effects layers (render targets, per-frame)

    /// The off-screen-target redirection stack: while non-empty, drawing is tagged
    /// for the innermost target instead of the main canvas (see `withTarget`). Each
    /// frame records the buffer/batch counts at push, so `background(_:)` inside a
    /// block can clear *just that target*.
    private var targetStack: [TargetFrame] = []

    /// The virtual canvas sizes of the open `withViewBox` blocks, innermost last.
    /// While one is open, `background(_:)` fills that canvas rather than setting
    /// the frame's clear color, so the same drawing code that starts by wiping a
    /// canvas wipes only the box it was given.
    var viewBoxCanvases: [Vector2] = []
    /// The target drawing currently lands in, if any (the innermost active block).
    var currentTarget: RenderTarget? { targetStack.last?.target }
    /// How many `withOverlay` blocks are open. While any is, drawing records as
    /// the canvas's and is tagged for the overlay pass (`GeometryBatch.overlay`)
    /// when the outermost closes.
    private var overlayDepth = 0
    /// Where the open overlay block's runs begin in `batches`: the count when
    /// the outermost block opened, and, after a `background` inside the block
    /// wiped the canvas, the count that wipe left. Every canvas run from here on
    /// is tagged when the block closes.
    private var overlayStart = 0
    /// Whether drawing is inside a `withOverlay` block.
    var isDrawingOverlay: Bool { overlayDepth > 0 }
    /// Whether an overlay block opened now would be held back to the frame's end:
    /// not inside a layer (which has no passes to draw after) and not inside a
    /// batch recording (which keeps its content as drawn). A helper that wants the
    /// overlay where there is one, and the canvas where there is not, asks this
    /// rather than opening a block and taking the note.
    var canDrawOverlay: Bool { currentTarget == nil && !isRecordingBatch }
    /// Whether any run this frame belongs to the overlay, so the renderer can
    /// skip the overlay pass when nothing was drawn there.
    private(set) var hasOverlay = false
    /// Geometry targets drawn into this frame, in first-use order; the renderer
    /// fills each before the main pass that samples it, after the layers it
    /// reads (`layerSchedule()`).
    private(set) var renderTargets: [RenderTarget] = []
    /// Where a layer's runs go when a `background` inside one of its blocks
    /// wipes it and they cannot simply be cut off the end of the lists (an
    /// earlier block's runs, or runs with another layer's between them): a
    /// surface no pass draws. The runs keep their place, so every other run's
    /// extent in the shared lists holds.
    let wipedRuns = RenderTarget(width: 1, height: 1, scale: 1, drawer: nil)
    /// The fill order worked out for the frame that was last drawn, and the
    /// sizes of the frame's lists when it was (`layerSchedule()`).
    var keptSchedule: (size: [Int], schedule: LayerSchedule)?
    /// How many times a fill order has been worked out, which is what says
    /// the kept one is being used.
    var scheduleBuilds = 0
    /// Whether a run recorded this frame reads a layer as a picture (its image,
    /// or a mesh's map or matcap). Together with the frame's own layers and
    /// ops it says whether there is a fill order to work out at all, so a frame
    /// with no layer in it never walks its runs to find that out.
    private(set) var readsLayerPictures = false
    /// A run recorded outside this file reads a layer as a picture.
    func noteLayerPictureRead() { readsLayerPictures = true }
    /// How many frames this drawer has begun, and whether one is being drawn
    /// (between `beginFrame()` and `endFrame()`): what tells an accumulator
    /// whether its block and a `reset()` fell in the same `draw()`.
    private(set) var frameSerial = 0
    private(set) var isFrameOpen = false
    /// How many runs this drawer has drawn: one more each time `setup()` is run
    /// for a run (`beginRun`). What the renderer carries from frame to frame
    /// for this drawer (the kept canvas, every layer that keeps its picture,
    /// the answer to a read) belongs to one run, and the renderer starts each
    /// over when it meets a number it has not drawn (`MetalRenderer.noteRun`).
    private(set) var runSerial = 0
    /// How many times the canvas has started being kept: one more each time
    /// `noClear()` is called on a canvas that was being cleared. The renderer
    /// starts a new pile when it meets a number it has not drawn, so a canvas
    /// kept again after a stretch of clearing never shows the old pile.
    private(set) var pileSerial = 0
    /// What this drawer made that keeps a picture from frame to frame (a
    /// feedback layer, an accumulator, a simulation field), and the layers
    /// each shows it through, all held weakly: who `beginRun` tells to start
    /// over. The layers are listed for themselves, since a picture the sketch
    /// saved (`feedback.image`) holds its layer after the owner is gone.
    private var keepsAPicture: [KeptPicture] = []
    private struct KeptPicture {
        weak var owner: (any StartsOverWithARun)?
        var layers: [KeptLayer]
        var isGone: Bool { owner == nil && layers.allSatisfy { $0.layer == nil } }
    }
    private struct KeptLayer { weak var layer: RenderTarget? }
    /// How long `keepsAPicture` may grow before the entries whose layers are
    /// all gone are dropped from it.
    private var keepsAPictureLimit = 64
    /// This frame's number among every drawer's, so a picture can say which frame
    /// drew it without saying whose (`Image.noteDrawn(in:)`). Zero before the
    /// first frame.
    private(set) var frameTag = 0
    private static let frameTags = OSAllocatedUnfairLock(initialState: 0)
    /// How many times the recorded runs were cut back or rebuilt, after which a
    /// place in the list noted before says nothing.
    private(set) var batchRebuilds = 0
    /// The frame's own runs while a `makeBatch { }` records into the list.
    private var batchesSetAside: [GeometryBatch] = []
    /// The feedback, simulation, and accumulator layers this frame's targets
    /// write for, held until the frame is rendered: a target only names its
    /// layer weakly (see `RenderTarget.Owner`), and a layer made and dropped
    /// inside `draw()` still has a frame to draw.
    private var layerOwners: [AnyObject] = []
    /// Filter outputs recorded this frame (`target.filtered(...)`), in record order;
    /// the renderer runs each after the geometry targets it reads are filled.
    private(set) var filterOps: [RenderTarget] = []
    /// Whole-frame filters from `postProcess(_:)`, applied to the finished frame
    /// before the present pass, in record order.
    private(set) var frameFilters: [Filter] = []
    /// The layers the sketch asked to read back this frame (`snapshot()`, the
    /// glyph mosaic of a layer), in call order; the renderer copies each out
    /// inside the frame's command buffer and delivers the bytes once the GPU
    /// has finished the frame (`LayerReadback.swift`).
    var layerReadbacks: [LayerReadbackRequest] = []
    /// What is kept for each asker that has asked on every frame since some
    /// frame: when that run of asks began, and the latest answer the GPU has
    /// handed back. Written on the main thread (`LayerReadback.swift`).
    var layerReadbackRecords: [LayerReadbackAsker: LayerReadbackRecord] = [:]
    /// The amplitude each sea state needs to stand the height it was asked for,
    /// kept because working it out sums the spectrum over the whole grid (65k
    /// terms at the default resolution) and a sea state rarely changes. Bounded
    /// all the same: a sea state that does change every frame (a wind driven by
    /// the clock) would otherwise add an entry a frame for as long as the piece
    /// runs. `SoakTests` holds it to the bound.
    private var oceanAmplitudes: [OceanAmplitudeKey: Double] = [:]

    /// A `withTarget` block's start state, so `background(_:)` inside it truncates
    /// back to here (clearing only this target's own geometry).
    private struct TargetFrame {
        let target: RenderTarget
        let snapshot: GeometrySnapshot
    }
    /// Buffer/batch lengths at one moment, for rolling target geometry back.
    private struct GeometrySnapshot {
        let batches, vertices, sdf, image, glyph, points, mesh, sdfGroup, sdfNode: Int
        let sdf3DGroup, sdf3DNode, instancedMesh, meshInstance: Int
    }
    private func snapshot() -> GeometrySnapshot {
        GeometrySnapshot(batches: batches.count, vertices: vertices.count,
                         sdf: sdfInstances.count, image: imageVertices.count,
                         glyph: glyphVertices.count, points: points.count,
                         mesh: meshVertices.count,
                         sdfGroup: sdfGroups.count, sdfNode: sdfNodes.count,
                         sdf3DGroup: sdf3DGroups.count, sdf3DNode: sdf3DNodes.count,
                         instancedMesh: instancedMeshVertices.count,
                         meshInstance: meshInstances.count)
    }
    /// The surface finish of the currently-open *solid* mesh batch, so a `material(_:)`
    /// change opens a fresh batch (the finish is bound once per batch as a uniform).
    private var currentBatchMaterial = Material()
    private var currentBatchMeshClosed = true
    /// The picture the open `.mesh3D` run is painted with, and whether it is a
    /// depth-only run (see `ensureFlatMeshBatch`). Both clear for a lit run.
    private var currentBatchPicture: Image?
    private var currentBatchSamplesNearest = false
    private var currentBatchOccluder = false

    // MARK: Clipping (withClip)

    /// One active clip region: its fill triangles (canvas space, CTM baked at the
    /// push) kept so `background(_:)` can re-emit the push after wiping the recorded
    /// batches, and the surface it applies to. Clipping is per surface: a region
    /// pushed on the canvas doesn't reach into a `withTarget` layer (each pass has
    /// its own stencil), so a layer opened inside a clip block starts unclipped.
    private struct ClipFrame {
        let vertices: [OllinVertex]
        let target: RenderTarget?
        /// Whether the clip was pushed inside the overlay: the overlay is a surface
        /// of its own for clipping, with its own stencil levels.
        let overlay: Bool
    }
    /// The open clip regions, innermost last. Scoped by `withClip`, so frames for
    /// the current surface are always a suffix of the stack.
    private var clipStack: [ClipFrame] = []
    /// The clip-nesting level drawing currently records at: the number of trailing
    /// stack frames on the current surface. Cached (recomputed on push/pop and at
    /// `withTarget` boundaries) because every batch open reads it.
    private(set) var activeClipLevel = 0
    /// The clip level of the currently-open batch, so a push/pop opens a fresh batch
    /// even when kind, blend, and depth are unchanged.
    private var currentBatchClip = 0
    /// The light set of the currently-open batch, so a change of lamps opens a fresh
    /// one even when kind, blend, depth, and clip are unchanged (see `lightSet`).
    private var currentBatchLightSet = 0
    /// Whether the main canvas needs a stencil attachment this frame (a clip was
    /// pushed outside any target). Per-frame, like the geometry; targets carry their
    /// own `needsStencil` flag instead.
    private(set) var usesClipStencil = false
    /// Whether the main canvas needs a stencil attachment for a medium stroke's one
    /// coat (see `GeometryBatch.medium`). Per-frame, like `usesClipStencil`; a
    /// target sets its own `needsStencil` instead.
    var usesCoatStencil = false
    /// Whether the canvas pass carries a stencil, for a clip or for a coat.
    var usesCanvasStencil: Bool { usesClipStencil || usesCoatStencil }

    private func recomputeClipLevel() {
        var n = 0
        for frame in clipStack.reversed() {
            if frame.target === currentTarget, frame.overlay == isDrawingOverlay { n += 1 } else { break }
        }
        activeClipLevel = n
    }

    /// Confine subsequent drawing to `shape`'s filled region (its `winding` rule
    /// honored; open contours don't fill, so a shape with no fillable region clips
    /// everything out). Nested pushes intersect. The region is fixed where the CTM
    /// places it now, like a drawn fill; the edge anti-aliases at MSAA resolution.
    /// Prefer the scoped `withClip(_:_:)`; push and pop must balance within the
    /// current surface (an unmatched pop is ignored).
    func pushClip(_ shape: Shape) {
        // Clipping is per surface and per frame (stencil levels); a recording is
        // surface-neutral, so a clip inside it can't replay. The body still draws,
        // just unclipped; clip where the batch is drawn instead.
        if isRecordingBatch {
            noteBatchRecording("withClip inside makeBatch { } is not recorded (the content draws unclipped); clip where the batch is drawn instead.")
            return
        }
        if svgRecorder != nil {
            svgRecorder?.pushClip(shape, transform: transform)
            clipStack.append(ClipFrame(vertices: [], target: currentTarget, overlay: isDrawingOverlay))
            recomputeClipLevel()
            return
        }
        // Tessellate the region like a fill (libtess2, the shape's winding) and bake
        // the CTM, the same funnel `emit` uses. Color is unused (the clip pipelines
        // mask color writes off).
        let triangles = shape.triangulatedFill()
        var clipVertices: [OllinVertex] = []
        clipVertices.reserveCapacity(triangles.count)
        for p in triangles {
            var position = SIMD2<Float>(Float(p.x), Float(p.y))
            if !transformIsIdentity {
                let t = transform * SIMD3<Float>(position.x, position.y, 1)
                position = SIMD2<Float>(t.x, t.y)
            }
            clipVertices.append(OllinVertex(position: position, color: SIMD4<Float>()))
        }
        clipStack.append(ClipFrame(vertices: clipVertices, target: currentTarget, overlay: isDrawingOverlay))
        recomputeClipLevel()
        if let target = currentTarget {
            target.needsStencil = true
        } else {
            usesClipStencil = true
        }
        appendClipPush(clipVertices, level: activeClipLevel)
    }

    /// Lift the innermost clip region again (the end of a `withClip` block).
    func popClip() {
        guard let last = clipStack.last, last.target === currentTarget,
              last.overlay == isDrawingOverlay else { return }
        let level = activeClipLevel
        clipStack.removeLast()
        recomputeClipLevel()
        if svgRecorder != nil {
            svgRecorder?.popClip()
            return
        }
        batches.append(GeometryBatch(kind: .clipPop, vertexStart: vertices.count,
                                     instanceStart: sdfInstances.count,
                                     imageStart: imageVertices.count,
                                     glyphStart: glyphVertices.count,
                                     pointStart: points.count,
                                     meshStart: meshVertices.count,
                                     sdfGroupStart: sdfGroups.count,
                                     sdf3DGroupStart: sdf3DGroups.count,
                                     target: currentTarget, clipLevel: level))
        currentKind = nil
    }

    /// Run `body` with drawing confined to `shape`'s filled region, restoring the
    /// previous clip (and, like `withTarget`, any drawing state the block changed)
    /// on exit. Nesting intersects regions.
    func withClip(_ shape: Shape, _ body: () -> Void) {
        pushClip(shape)
        pushState()
        body()
        popState()
        popClip()
    }

    /// Record one clip push as a batch: the region's fill triangles join `vertices`
    /// (they go into the triangle buffer) under a `.clipPush` batch at `level`.
    private func appendClipPush(_ clipVertices: [OllinVertex], level: Int) {
        batches.append(GeometryBatch(kind: .clipPush, vertexStart: vertices.count,
                                     instanceStart: sdfInstances.count,
                                     imageStart: imageVertices.count,
                                     glyphStart: glyphVertices.count,
                                     pointStart: points.count,
                                     meshStart: meshVertices.count,
                                     sdfGroupStart: sdfGroups.count,
                                     sdf3DGroupStart: sdf3DGroups.count,
                                     target: currentTarget, clipLevel: level))
        vertices.append(contentsOf: clipVertices)
        currentKind = nil
    }

    /// Re-record the pushes for the clip frames still open on `target` after
    /// `background(_:)` wiped the recorded batches, so drawing after the wipe stays
    /// clipped (the stencil pass replays from an empty buffer each frame).
    ///
    /// The canvas is two surfaces while an overlay block is open, each with clip
    /// levels of its own: `overlay` picks the canvas's own frames (`false`) or
    /// the open block's (`true`), and `nil` takes every frame on `target`, which
    /// is what a layer wants.
    private func reemitClipPushes(target: RenderTarget?, overlay: Bool? = nil) {
        var level = 0
        for frame in clipStack where frame.target === target && (overlay == nil || frame.overlay == overlay) {
            level += 1
            appendClipPush(frame.vertices, level: level)
        }
    }

    // MARK: Retained batches (makeBatch / drawBatch)

    /// True while a `makeBatch { }` body records. The unsupported funnels (meshes,
    /// 3D fields, particles, layers, clipping, `background`) consult it and skip
    /// with a one-time note instead of corrupting the recording's run structure.
    private(set) var isRecordingBatch = false
    /// The point the recording under way measures its places from, set by the
    /// first place it keeps (`anchor(near:)`).
    private(set) var recordingAnchor: Vector3?

    /// One-time notes for content skipped inside `makeBatch { }`, keyed by message
    /// so each prints once per drawer.
    private var batchRecordingNotes = Set<String>()
    func noteBatchRecording(_ message: String) {
        guard !batchRecordingNotes.contains(message) else { return }
        batchRecordingNotes.insert(message)
        print("Ollin: \(message)")
    }

    /// One-time notes for state a path can't honor (a width profile on an analytic
    /// shape, say), keyed by message so each prints once per drawer rather than
    /// every frame.
    private(set) var drawerNotes = Set<String>()
    private var notedKeys = Set<String>()
    /// `key` names what the note is about when its words carry a number that can move
    /// from one frame to the next, so an eased value says it once and not every frame.
    func noteOnce(_ message: String, key: String? = nil) {
        guard notedKeys.insert(key ?? message).inserted else { return }
        drawerNotes.insert(message)
        print("Ollin: \(message)")
    }

    /// Record everything drawn in `body` into a reusable `Batch` (see `Batch`).
    /// The body records into fresh geometry surfaces (swapped in for the frame's),
    /// from an identity transform, on the main canvas, unclipped; drawing-state
    /// changes it makes are restored on exit, like `withState { }`. Under a
    /// whole-run vector export the body's calls are captured as vector commands
    /// instead, so `drawBatch` can splice them into the exported document.
    func makeBatch(_ body: () -> Void) -> Batch {
        if isRecordingBatch {
            noteBatchRecording("a makeBatch { } inside another makeBatch { } is not recorded; returning an empty batch.")
            return Batch()
        }
        // A vector export never builds GPU geometry (the recorder replaces
        // emission per funnel), so capture the body as vector commands instead.
        // The flag spans the whole export run, warmup frames included, so a batch
        // recorded anywhere in it carries the right representation.
        if OllinApp.isVectorExporting {
            let saved = svgRecorder
            let recorder = SVGRecorder()
            svgRecorder = recorder
            isRecordingBatch = true
            pushState()
            transform = matrix_identity_float3x3
            transformIsIdentity = true
            body()
            popState()
            isRecordingBatch = false
            svgRecorder = saved
            return Batch(svgCommands: recorder.commands)
        }

        // Swap fresh recording surfaces in for the frame's, so the body's geometry
        // and batch runs land in arrays the Batch can take whole. The gradient row
        // table swaps too: recorded instances bake row indices, and swapping makes
        // them handle-relative, resolved against the batch's own strip texture.
        var savedVertices: [OllinVertex] = []
        var savedSDF: [SDFInstance] = []
        var savedImage: [OllinImageVertex] = []
        var savedGlyph: [OllinImageVertex] = []
        var savedPoints: [OllinPoint] = []
        var savedGroups: [SDFGroupInstance] = []
        var savedNodes: [SDFNode] = []
        var savedSources: [WebSource] = []
        var savedRows: [[UInt8]] = []
        var savedRowIndex: [Ramp: Int] = [:]
        swap(&savedVertices, &vertices)
        swap(&savedSDF, &sdfInstances)
        swap(&savedImage, &imageVertices)
        swap(&savedGlyph, &glyphVertices)
        swap(&savedPoints, &points)
        swap(&savedGroups, &sdfGroups)
        swap(&savedNodes, &sdfNodes)
        swap(&batchesSetAside, &batches)
        swap(&savedSources, &webSources)
        swap(&savedRows, &gradientRows)
        swap(&savedRowIndex, &gradientRowIndex)
        // Neutralize the recording context: batch bookkeeping, the target/clip
        // stacks (the recording is target-neutral; drawBatch supplies both), and
        // the CTM. `pushState` restores the drawing state the body may change.
        let savedKind = currentKind
        let savedBatchBlend = currentBatchBlend
        let savedBatchDepth = currentBatchDepth
        let savedBatchClip = currentBatchClip
        let savedBatchLightSet = currentBatchLightSet
        let savedBatchPaintShader = currentBatchPaintShader
        let savedBatchMedium = currentBatchMedium
        let savedBatchFillMedium = currentBatchFillMedium
        let savedBatchCoat = currentBatchCoat
        var savedTargets: [TargetFrame] = []
        var savedClips: [ClipFrame] = []
        swap(&savedTargets, &targetStack)
        swap(&savedClips, &clipStack)
        let savedClipLevel = activeClipLevel
        activeClipLevel = 0
        currentKind = nil
        currentBatchClip = 0
        currentBatchLightSet = 0
        currentBatchPaintShader = nil
        currentBatchMedium = nil
        currentBatchFillMedium = nil
        currentBatchCoat = nil
        isRecordingBatch = true
        recordingAnchor = nil
        pushState()
        transform = matrix_identity_float3x3
        transformIsIdentity = true
        currentDepth = nil
        body()
        popState()
        isRecordingBatch = false
        let anchor = recordingAnchor ?? .zero
        recordingAnchor = nil

        let recorded = Batch(vertices: vertices, sdfInstances: sdfInstances,
                             imageVertices: imageVertices, glyphVertices: glyphVertices,
                             points: points, sdfGroups: sdfGroups, sdfNodes: sdfNodes,
                             gradientRows: gradientRows, innerBatches: batches,
                             webSources: webSources, anchor: anchor)
        vertices = savedVertices
        sdfInstances = savedSDF
        imageVertices = savedImage
        glyphVertices = savedGlyph
        points = savedPoints
        sdfGroups = savedGroups
        sdfNodes = savedNodes
        batches = batchesSetAside
        batchesSetAside = []
        webSources = savedSources
        gradientRows = savedRows
        gradientRowIndex = savedRowIndex
        targetStack = savedTargets
        clipStack = savedClips
        activeClipLevel = savedClipLevel
        currentKind = savedKind
        currentBatchBlend = savedBatchBlend
        currentBatchDepth = savedBatchDepth
        currentBatchClip = savedBatchClip
        currentBatchLightSet = savedBatchLightSet
        currentBatchPaintShader = savedBatchPaintShader
        currentBatchMedium = savedBatchMedium
        currentBatchFillMedium = savedBatchFillMedium
        currentBatchCoat = savedBatchCoat
        return recorded
    }

    /// Replay a recorded `Batch`. The reference batch it appends carries the
    /// draw-time context: the CTM (moving the whole replay as a unit), the active
    /// target, clip level, and 2D depth; the recorded content's own state (colors,
    /// blends) replays as recorded. Active symmetry does not fold the replay;
    /// record the folds inside the batch instead.
    func drawBatch(_ batch: Batch) {
        if isRecordingBatch {
            noteBatchRecording("drawBatch inside makeBatch { } is not recorded; draw the batch outside the recording.")
            return
        }
        // A vector export splices the batch's captured vector commands under the
        // draw-time CTM. A batch recorded outside this export run has none; it
        // can only be empty here, since the whole run never builds GPU geometry.
        if let recorder = svgRecorder {
            for command in batch.svgCommands {
                switch command {
                case .draw(var record):
                    if !transformIsIdentity { record.transform = transform * record.transform }
                    recorder.commands.append(.draw(record))
                case .layer(var draw):
                    if !transformIsIdentity {
                        draw.placement = transform * draw.placement
                        draw.window = draw.window.map { ($0.shape, transform * $0.transform) }
                    }
                    recorder.commands.append(.layer(draw))
                case let .clipPush(shape, placed):
                    recorder.commands.append(.clipPush(shape: shape, transform: transformIsIdentity ? placed : transform * placed))
                case .clipPop, .groupPush, .groupPop:
                    recorder.commands.append(command)
                }
            }
            return
        }
        guard !batch.isEmpty else { return }
        if batch.hasPointContent {
            currentTarget?.needsDepth = true   // 3D in a target → that pass carries depth
        }
        // A recorded medium stroke lays its one coat in the stencil of the pass
        // it is replayed into, which a recording made on an earlier frame (in
        // `setup()`, typically) has not asked for this frame.
        if batch.innerBatches.contains(where: { $0.medium != nil }) {
            if let target = currentTarget { target.needsStencil = true } else { usesCoatStencil = true }
        }
        if !batch.layerPictures.isEmpty { readsLayerPictures = true }
        batches.append(GeometryBatch(kind: .retained, vertexStart: vertices.count,
                                     instanceStart: sdfInstances.count,
                                     imageStart: imageVertices.count,
                                     glyphStart: glyphVertices.count,
                                     pointStart: points.count,
                                     meshStart: meshVertices.count,
                                     sdfGroupStart: sdfGroups.count,
                                     sdf3DGroupStart: sdf3DGroups.count,
                                     blendMode: currentBlend, depth: currentDepth,
                                     target: currentTarget, clipLevel: activeClipLevel,
                                     retained: batch,
                                     retainedTransform: transformIsIdentity ? nil : transform))
        currentKind = nil   // the next primitive opens its own fresh batch
    }

    /// When set, draw calls are recorded as vector geometry for SVG export instead
    /// of being tessellated/SDF-encoded for the GPU (see SVGExport.swift). It lives
    /// outside the per-frame reset so the exporter owns its lifecycle.
    var svgRecorder: SVGRecorder?

    /// What this frame has drawn into each layer, while a vector export is in
    /// flight: a layer's drawing is held here rather than on the canvas, and is
    /// written where the layer is drawn back (see `recordVectorLayer`). The
    /// exporter empties it before each frame.
    var vectorLayers: [ObjectIdentifier: VectorLayer] = [:]

    /// The canvas a vector export records, in canvas points; the exporter sets it.
    var vectorPageSize: Vector2?

    /// The outlines the shapes of the open combine blocks arrived as, during a
    /// vector export (see `captureVectorLeaf`); emptied when the outermost
    /// block closes.
    var vectorLeafOutlines: [VectorOutline] = []

    /// When set, 3D draw calls are collected as scene nodes for spatial export
    /// instead of being encoded for the GPU (see SpatialExport.swift). The
    /// three-dimensional sibling of `svgRecorder`, with the same lifecycle.
    var spatialRecorder: SpatialRecorder?

    /// While a web recording is on, every stroke and fill the triangle paths
    /// expand is also kept as the points and the style it came from
    /// (`WebSource`, beside the vertices it became), so the page can carry
    /// those and expand them itself. Off on the live path, where it costs one
    /// Boolean per stroke. The web recorder owns the lifecycle.
    var recordsWebSources = false
    var webSources: [WebSource] = []

    // MARK: Gradient rows

    /// One baked LUT row per distinct gradient ramp used this frame, in row
    /// order — the renderer uploads these as the gradient strip texture an SDF
    /// instance's `fillGradient`/`strokeGradient` row indices point into.
    private(set) var gradientRows: [[UInt8]] = []
    private var gradientRowIndex: [Ramp: Int] = [:]

    /// Baked ramps, kept across frames so a steady gradient bakes once, not per
    /// frame. Wiped wholesale past a generous cap (an animated ramp churns keys;
    /// re-baking is microseconds, unbounded growth is not).
    private var bakedGradients: [Ramp: BakedGradient] = [:]

    /// The strip row (and its baked samples) for `ramp`, registering it for this
    /// frame on first use.
    func gradientRow(for ramp: Ramp) -> (index: Int, baked: BakedGradient) {
        let baked: BakedGradient
        if let cached = bakedGradients[ramp] {
            baked = cached
        } else {
            if bakedGradients.count >= 256 { bakedGradients.removeAll(keepingCapacity: true) }
            baked = BakedGradient(ramp)
            bakedGradients[ramp] = baked
        }
        if let index = gradientRowIndex[ramp] { return (index, baked) }
        let index = gradientRows.count
        gradientRows.append(baked.bytes)
        gradientRowIndex[ramp] = index
        return (index, baked)
    }

    /// Open a new batch when the geometry kind, the blend mode, the 2D depth, the
    /// clip level, *or* the shader paint changes; a no-op while all five are
    /// unchanged, so it's cheap to call per primitive.
    func ensureBatch(_ kind: GeometryKind) {
        let set = kind.readsLighting ? resolveLightSet() : 0
        guard currentKind != kind || currentBatchBlend != currentBlend
            || currentBatchDepth != currentDepth
            || currentBatchClip != activeClipLevel
            || currentBatchLightSet != set
            || currentBatchPaintShader != currentPaintShader
            || currentBatchMedium != currentPaintMedium
            || currentBatchFillMedium != currentPaintFillMedium
            || currentBatchCoat != currentPaintCoat else { return }
        currentKind = kind
        currentBatchMedium = currentPaintMedium
        currentBatchFillMedium = currentPaintFillMedium
        currentBatchCoat = currentPaintCoat
        currentBatchLightSet = set
        currentBatchBlend = currentBlend
        currentBatchDepth = currentDepth
        currentBatchClip = activeClipLevel
        currentBatchPaintShader = currentPaintShader
        batches.append(GeometryBatch(kind: kind, vertexStart: vertices.count,
                                     instanceStart: sdfInstances.count,
                                     imageStart: imageVertices.count,
                                     glyphStart: glyphVertices.count,
                                     pointStart: points.count,
                                     meshStart: meshVertices.count,
                                     sdfGroupStart: sdfGroups.count,
                                     sdf3DGroupStart: sdf3DGroups.count,
                                     blendMode: currentBlend, depth: currentDepth,
                                     target: currentTarget, clipLevel: activeClipLevel,
                                     lightSet: currentBatchLightSet,
                                     paintShader: currentPaintShader,
                                     medium: currentPaintMedium,
                                     fillMedium: currentPaintFillMedium))
    }

    /// Open an `.image` batch carrying `image` as its texture, or stay in the
    /// open one when it already draws this picture the same way. Sets
    /// `currentKind` so a following triangle/SDF primitive reopens its own batch.
    /// `part` is the part of the texture the draw holds its reads inside
    /// (`GeometryBatch.imageHold`), nil for a draw that reads all of it,
    /// `nearest` whether it reads its enlarged pixels as hard squares
    /// (`GeometryBatch.imageSamplesNearest`), and `texelRate` how many texels
    /// the quad about to be recorded lands on a canvas unit
    /// (`GeometryBatch.imageTexelRate`): a run keeps the most of its quads.
    func beginImageBatch(_ image: Image, part: SIMD4<Float>? = nil, nearest: Bool = false,
                         texelRate: Float = .infinity) {
        if image.isLayer { readsLayerPictures = true }
        noteDrawn(image)
        // Draws of one picture in a row share one draw call: each quad carries
        // its own place, tint, and part of the picture, so only what the call
        // binds once (the texture, the sampler, the pipeline, the pass) ends the
        // run, and a run ends where the next batch starts.
        if currentKind == .image, let last = batches.last, last.kind == .image,
           last.image?.isSamePicture(as: image) == true, last.imageKeepsToSource == (part != nil),
           last.imageSamplesNearest == nearest, last.blendMode == currentBlend,
           last.depth == currentDepth, last.clipLevel == activeClipLevel,
           last.target === currentTarget {
            // A second part in a held run: from here each quad reads its own.
            if let part, last.imageHold != .one(part) { batches[batches.count - 1].imageHold = .each }
            if texelRate > last.imageTexelRate { batches[batches.count - 1].imageTexelRate = texelRate }
            return
        }
        currentKind = .image
        currentBatchBlend = currentBlend
        currentBatchDepth = currentDepth
        currentBatchClip = activeClipLevel
        batches.append(GeometryBatch(kind: .image, vertexStart: vertices.count,
                                     instanceStart: sdfInstances.count,
                                     imageStart: imageVertices.count,
                                     glyphStart: glyphVertices.count,
                                     pointStart: points.count,
                                     meshStart: meshVertices.count,
                                     sdfGroupStart: sdfGroups.count,
                                     sdf3DGroupStart: sdf3DGroups.count,
                                     blendMode: currentBlend, image: image,
                                     imageHold: part.map { .one($0) } ?? .none,
                                     imageSamplesNearest: nearest,
                                     imageTexelRate: texelRate,
                                     depth: currentDepth,
                                     target: currentTarget, clipLevel: activeClipLevel))
    }

    /// Open a fresh `.mesh3D` batch for a *textured*, *wireframe*, or *matcap* mesh
    /// (carrying its `material` texture, surface `finish`, wireframe flag, or `matcap`
    /// texture). Always appends — each binds its own state, so it can't share a batch —
    /// and clears `currentKind` so a following mesh (any mode) opens its own batch
    /// rather than merging into this one.
    private func beginMeshBatch(material: MeshMaterial?, finish: OllinMaterial,
                                wireframe: Bool = false, matcap: Image? = nil,
                                grid: Bool = false, gridParams: OllinGridParams = OllinGridParams(),
                                closed: Bool = true) {
        if matcap?.isLayer == true || material?.readsLayerPictures == true { readsLayerPictures = true }
        noteDrawn(matcap)
        material?.forEachPicture(noteDrawn)
        currentBatchLightSet = resolveLightSet()
        batches.append(GeometryBatch(kind: .mesh3D, vertexStart: vertices.count,
                                     instanceStart: sdfInstances.count,
                                     imageStart: imageVertices.count,
                                     glyphStart: glyphVertices.count,
                                     pointStart: points.count,
                                     meshStart: meshVertices.count,
                                     sdfGroupStart: sdfGroups.count,
                                     sdf3DGroupStart: sdf3DGroups.count,
                                     blendMode: currentBlend, depth: currentDepth,
                                     material: material, finish: finish,
                                     meshWireframe: wireframe, meshGrid: grid,
                                     gridParams: gridParams, matcap: matcap,
                                     target: currentTarget, clipLevel: activeClipLevel,
                                     lightSet: currentBatchLightSet))
        batches[batches.count - 1].meshClosed = closed
        currentKind = nil
    }

    /// Open or continue the solid (untextured, non-wireframe) `.mesh3D` batch. Solid
    /// meshes merge into one batch as long as the blend, depth, and surface finish are
    /// unchanged — the finish is bound per batch as one uniform, so a change in
    /// `material(_:)` breaks the batch (like a blend-mode change does).
    private func ensureSolidMeshBatch(_ m: Material, closed: Bool = true) {
        let set = resolveLightSet()
        if currentKind == .mesh3D, currentBatchBlend == currentBlend,
           currentBatchDepth == currentDepth, currentBatchMaterial == m,
           currentBatchClip == activeClipLevel, currentBatchLightSet == set,
           currentBatchMeshClosed == closed,
           currentBatchPicture == nil, !currentBatchOccluder {
            return
        }
        currentKind = .mesh3D
        currentBatchLightSet = set
        currentBatchBlend = currentBlend
        currentBatchDepth = currentDepth
        currentBatchMaterial = m
        currentBatchClip = activeClipLevel
        currentBatchMeshClosed = closed
        currentBatchPicture = nil
        currentBatchOccluder = false
        batches.append(GeometryBatch(kind: .mesh3D, vertexStart: vertices.count,
                                     instanceStart: sdfInstances.count,
                                     imageStart: imageVertices.count,
                                     glyphStart: glyphVertices.count,
                                     pointStart: points.count,
                                     meshStart: meshVertices.count,
                                     sdfGroupStart: sdfGroups.count,
                                     sdf3DGroupStart: sdf3DGroups.count,
                                     blendMode: currentBlend, depth: currentDepth,
                                     finish: m.gpuMaterial(), target: currentTarget,
                                     clipLevel: activeClipLevel,
                                     lightSet: currentBatchLightSet))
        batches[batches.count - 1].meshClosed = closed
    }

    /// Open or continue a `.mesh3D` run that stands outside the lit scene: meshes
    /// painted with `picture`, or (with none) meshes drawn as depth alone. Nothing
    /// is bound per mesh (a painted vertex carries its own place in the picture),
    /// so consecutive ones merge the way solid meshes do, and a wall of lifted
    /// tiles is one draw. A change of picture, of how it is read, blend, depth,
    /// or clip opens a fresh run.
    private func ensureFlatMeshBatch(picture: Image?, closed: Bool) {
        if picture?.isLayer == true { readsLayerPictures = true }
        noteDrawn(picture)
        let occluder = picture == nil
        let nearest = !occluder && imageSamplingMode == .nearest
        if currentKind == .mesh3D, currentBatchBlend == currentBlend,
           currentBatchDepth == currentDepth, currentBatchClip == activeClipLevel,
           currentBatchMeshClosed == closed,
           currentBatchPicture === picture, currentBatchSamplesNearest == nearest,
           currentBatchOccluder == occluder {
            return
        }
        currentKind = .mesh3D
        currentBatchLightSet = resolveLightSet()
        currentBatchBlend = currentBlend
        currentBatchDepth = currentDepth
        currentBatchClip = activeClipLevel
        currentBatchMeshClosed = closed
        currentBatchPicture = picture
        currentBatchSamplesNearest = nearest
        currentBatchOccluder = occluder
        batches.append(GeometryBatch(kind: .mesh3D, vertexStart: vertices.count,
                                     instanceStart: sdfInstances.count,
                                     imageStart: imageVertices.count,
                                     glyphStart: glyphVertices.count,
                                     pointStart: points.count,
                                     meshStart: meshVertices.count,
                                     sdfGroupStart: sdfGroups.count,
                                     sdf3DGroupStart: sdf3DGroups.count,
                                     blendMode: currentBlend, depth: currentDepth,
                                     finish: OllinMaterial(), target: currentTarget,
                                     clipLevel: activeClipLevel,
                                     lightSet: currentBatchLightSet))
        batches[batches.count - 1].meshClosed = closed
        batches[batches.count - 1].picture = picture
        batches[batches.count - 1].imageSamplesNearest = nearest
        batches[batches.count - 1].meshOccluder = occluder
    }

    /// Say that this frame draws `image` as it is now, so a pixel written to it
    /// later in the frame leaves these draws what they were given
    /// (`keepPixels(of:)`). A recording is the exception: a `Batch` is drawn on
    /// frames to come, and shows its pictures as they are then. What `setup()`
    /// draws is in no frame, and is not noted.
    func noteDrawn(_ image: Image?) {
        guard let image, isFrameOpen, !isRecordingBatch else { return }
        image.noteDrawn(in: self)
    }

    /// Hand the draws this frame recorded of `image` a picture of its pixels as
    /// they stand, since one is about to be written: the frame is rendered after
    /// `draw()` returns, and a draw shows the picture as it was when it was made.
    /// `places` are the runs the frame's draws of these pixels could be in, and
    /// `rebuilds` what `batchRebuilds` was at the first of them. Nothing is copied
    /// when no run that will be drawn shows the picture any more. The picture asks
    /// this only of a frame still being drawn.
    func keepPixels(of image: Image, in places: ClosedRange<Int>, rebuilds: Int) {
        var kept: Image?
        func copy() -> Image {
            let picture = kept ?? image.keptAsDrawn()
            kept = picture
            return picture
        }
        func keep(in runs: inout [GeometryBatch]) {
            let isWhere = rebuilds == batchRebuilds
            var i = isWhere ? places.lowerBound : 0
            let end = isWhere ? min(places.upperBound + 1, runs.count) : runs.count
            while i < end {
                if runs[i].target !== wipedRuns, runs[i].draws(image) { runs[i].replace(image, with: copy()) }
                i += 1
            }
        }
        spatialRecorder?.keepPixels(of: image, copy: copy)
        if isRecordingBatch { keep(in: &batchesSetAside) } else { keep(in: &batches) }
        if let kept, currentBatchPicture === image { currentBatchPicture = kept }
    }

    /// Open a new `.sdfGroup3D` batch when the blend, depth, or surface finish changes;
    /// consecutive fields under one material merge (drawn as one instanced pass). Like
    /// the solid meshes, the finish is bound per batch as one `OllinMaterial` uniform,
    /// so a `material(_:)` change must break the batch for the fragment to see it.
    func ensureSDF3DBatch(_ m: Material) {
        let set = resolveLightSet()
        if currentKind == .sdfGroup3D, currentBatchBlend == currentBlend,
           currentBatchDepth == currentDepth, currentBatchMaterial == m,
           currentBatchClip == activeClipLevel, currentBatchLightSet == set {
            return
        }
        currentKind = .sdfGroup3D
        currentBatchLightSet = set
        currentBatchBlend = currentBlend
        currentBatchDepth = currentDepth
        currentBatchMaterial = m
        currentBatchClip = activeClipLevel
        batches.append(GeometryBatch(kind: .sdfGroup3D, vertexStart: vertices.count,
                                     instanceStart: sdfInstances.count,
                                     imageStart: imageVertices.count,
                                     glyphStart: glyphVertices.count,
                                     pointStart: points.count,
                                     meshStart: meshVertices.count,
                                     sdfGroupStart: sdfGroups.count,
                                     sdf3DGroupStart: sdf3DGroups.count,
                                     blendMode: currentBlend, depth: currentDepth,
                                     finish: m.gpuMaterial(), target: currentTarget,
                                     clipLevel: activeClipLevel,
                                     lightSet: currentBatchLightSet))
    }

    /// Remove the live ground-grid chrome again, once the on-screen render has
    /// consumed it. The runner appends the grid after the sketch's own draw, so a
    /// same-frame re-consumer of this drawer (the frame-grab and Syphon re-renders)
    /// must not see it. The trailing batch and its vertices go together: a batch's
    /// vertex count is derived from the next start / `meshVertices.count`, so
    /// popping the batch without shrinking the array would hand the grid's
    /// vertices to the preceding mesh batch.
    func removeGridChrome() {
        while let last = batches.last, last.meshGrid {
            meshVertices.removeLast(meshVertices.count - last.meshStart)
            batches.removeLast()
            currentKind = nil
        }
    }

    /// A place along one axis in whole cells of `base`, the way the grid's shader
    /// reads it: the count below 10^18 as two digits of 10^9 in 32-bit integers
    /// (never a float), how many 10^18 there are above them, and the part of a
    /// cell left over; zero for a place that is not a number. The count is exact
    /// while the cells number under 2^53 (at any place a double holds when the base
    /// is a power of two), and the coarsest levels, which read the count of 10^18
    /// as a float, keep their phase to a hundredth of a cell out to 10^24 cells.
    static func gridCells(of v: Double, base: Double) -> (low: UInt32, high: UInt32, top: Float, part: Float) {
        let c = v / base
        guard c.isFinite else { return (0, 0, 0, 0) }
        let whole = c.rounded(.down)
        // The remainder below 10^18 and its lower digit, each exact and signed as
        // the place is; joined as a 64-bit integer, a place below the center is
        // taken from 0 there, where 10^18 less a few is no double.
        let r = fmod(whole, 1e18), low = fmod(r, 1e9)
        var below = Int64((r - low) / 1e9) * 1_000_000_000 + Int64(low)
        var top = ((whole - r) / 1e18).rounded()
        if below < 0 { below += 1_000_000_000_000_000_000; top -= 1 }
        return (UInt32(below % 1_000_000_000), UInt32(below / 1_000_000_000), Float(top), Float(c - whole))
    }

    /// Draw the live ground-grid overlay: one large y=0 quad (centered at `center`'s XZ,
    /// half-width `halfExtent`) routed to the grid pipeline, which computes the
    /// anti-aliased reference grid per pixel from the world XZ. Host chrome the runner
    /// injects after the sketch's `draw()` (live preview only, never an export), so it
    /// opens its own grid batch and reads nothing from the current fill/material.
    func drawGroundGrid(_ params: OllinGridParams, eye: Vector3, center: Vector3, halfExtent: Double) {
        // The camera's place and the lines' are measured like every other, the eye
        // taken in doubles (`params.cameraPos` is not read).
        var params = params
        params.worldOrigin = originOnGPU
        params.cameraPos = SIMD4<Float>((eye - worldOrigin).simd3, 0)
        let base = Double(max(params.cellSize, 1e-4))
        let x = Drawer.gridCells(of: worldOrigin.x, base: base), z = Drawer.gridCells(of: worldOrigin.z, base: base)
        params.originCells = SIMD4<UInt32>(x.low, z.low, x.high, z.high)
        params.originPart = SIMD4<Float>(x.part, z.part, x.top, z.top)
        beginMeshBatch(material: nil, finish: OllinMaterial(), grid: true, gridParams: params)
        let cx = Float(center.x - worldOrigin.x), cz = Float(center.z - worldOrigin.z)
        let h = Float(halfExtent), y = Float(-worldOrigin.y)
        let corners = [SIMD3<Float>(cx - h, y, cz - h), SIMD3<Float>(cx + h, y, cz - h),
                       SIMD3<Float>(cx + h, y, cz + h), SIMD3<Float>(cx - h, y, cz + h)]
        meshVertices.reserveCapacity(meshVertices.count + 6)
        for k in [0, 1, 2, 0, 2, 3] {
            var v = OllinMeshVertex()
            v.position = SIMD4<Float>(corners[k], 1)
            v.normal = SIMD4<Float>(0, 1, 0, 0)
            v.color = SIMD4<Float>(1, 1, 1, 1)
            meshVertices.append(v)
        }
    }

    /// Open a fresh `.glyphAtlas` batch carrying the atlas page `atlas` as its
    /// texture. One `drawText` call opens one batch per page its glyphs landed
    /// on (a call that fills a page opens a second); resets `currentKind` so a
    /// following primitive reopens its own batch.
    func beginGlyphBatch(_ atlas: GlyphAtlas.Page) {
        // Text set a character at a time shares one draw call: the quads carry
        // their own color and size, so only the page and the pass state split the
        // run, and a run ends where the next batch starts.
        if currentKind == .glyphAtlas, let last = batches.last, last.kind == .glyphAtlas,
           last.atlas === atlas, last.blendMode == currentBlend, last.depth == currentDepth,
           last.clipLevel == activeClipLevel, last.target === currentTarget {
            return
        }
        currentKind = .glyphAtlas
        currentBatchBlend = currentBlend
        currentBatchDepth = currentDepth
        currentBatchClip = activeClipLevel
        batches.append(GeometryBatch(kind: .glyphAtlas, vertexStart: vertices.count,
                                     instanceStart: sdfInstances.count,
                                     imageStart: imageVertices.count,
                                     glyphStart: glyphVertices.count,
                                     pointStart: points.count,
                                     meshStart: meshVertices.count,
                                     sdfGroupStart: sdfGroups.count,
                                     sdf3DGroupStart: sdf3DGroups.count,
                                     blendMode: currentBlend, atlas: atlas, depth: currentDepth,
                                     target: currentTarget, clipLevel: activeClipLevel))
    }

    /// Record a compute dispatch for this frame (see `Sketch.compute` / `Particles`).
    func recordDispatch(_ dispatch: RecordedDispatch) { dispatches.append(dispatch) }

    // MARK: Effects layers

    /// Redirect drawing in `body` into `target` instead of the main canvas: every
    /// primitive drawn inside the closure is tagged for the target, which the
    /// renderer fills in its own pass before the main one. Nestable; a fresh batch
    /// is forced at each boundary so target and main geometry never merge. Scoped
    /// like `withState`: the drawing state carries in, and any change the block
    /// makes (a blend mode, a fill, a transform) is restored on exit, so a layer's
    /// styling never leaks onto the canvas.
    func withTarget(_ target: RenderTarget, _ body: () -> Void) {
        // Layers are per-frame render passes; a recording holds only replayable
        // geometry, so a layer block inside it is skipped whole (running the body
        // would silently flatten the layer's content into the batch).
        if isRecordingBatch {
            noteBatchRecording("withTarget/withFeedback/withField inside makeBatch { } is not recorded (the block is skipped); draw into layers where the batch is drawn instead.")
            return
        }
        // A filter's result, a generated pattern, a layer's depth: each is made
        // by the renderer from something else, and no pass draws a block's runs
        // into it.
        guard target.takesDrawing else {
            noteOnce("withTarget on a layer the renderer makes from something else (a filter's or a combine's result, a generated pattern, a layer's depth) draws nothing, and its block is skipped. To draw over such a layer, draw its image into a layer of your own first: withTarget(mine) { drawImage(result.image, 0, 0) }.")
            return
        }
        if !renderTargets.contains(where: { $0 === target }) {
            // The frame's first block on this layer. It starts clear, whatever a
            // frame before cleared a kept handle to; a `background` in this block
            // or a later one sets the color for the frame.
            target.clearColor = .clear
            renderTargets.append(target)
            if let owner = target.owningLayer { layerOwners.append(owner) }
        }
        targetStack.append(TargetFrame(target: target, snapshot: snapshot()))
        // The camera is per surface too: inside the block it is the layer's own
        // when the layer has set one this frame, else the canvas's, and whatever
        // the block sets is the layer's. The camera in force outside comes back
        // when the block closes.
        let canvasCamera = canvasSketchCamera
        layerCameraScopes.append((target, sketchCamera))
        sketchCamera = layerCameras[ObjectIdentifier(target)] ?? canvasCamera
        currentKind = nil    // force the first draw inside the target into a fresh batch
        recomputeClipLevel() // clipping is per surface: the layer starts unclipped
        // A vector export holds the block's drawing aside as the layer's own:
        // it reaches the file where the layer is drawn back, and nowhere if it
        // never is.
        let surface = svgRecorder
        if surface != nil { svgRecorder = SVGRecorder() }
        pushState()
        body()
        popState()
        if let surface, let held = svgRecorder {
            vectorLayers[ObjectIdentifier(target), default: VectorLayer(target: target)]
                .commands.append(contentsOf: held.closedCommands)
            surface.skippedImages += held.skippedImages
            svgRecorder = surface
        }
        targetStack.removeLast()
        // A layer drawn into from inside its own block (or from a block inside
        // that) has one camera, and the enclosing block reads the one it has now.
        let outer = layerCameraScopes.removeLast().outer
        sketchCamera = layerCameraScopes.last.flatMap { layerCameras[ObjectIdentifier($0.target)] } ?? outer
        currentKind = nil    // and force the next main draw into a fresh, untagged batch
        recomputeClipLevel() // back on the enclosing surface's clip level
    }

    /// Draw `body` over the finished frame (see `Sketch.withOverlay`): its runs are
    /// tagged for the overlay pass, which the renderer draws after the frame's own
    /// passes, in call order among themselves and after everything else however
    /// the calls were interleaved. Nestable (an inner block is part of the outer);
    /// a fresh batch is forced at each boundary so overlay and canvas geometry
    /// never merge, and clipping is per surface, so the block starts unclipped and
    /// a clip inside it clips the overlay alone. Scoped like `withState`. Inside a
    /// layer block the overlay has nothing to draw after (a layer has no passes),
    /// and inside a recording a block is surface-neutral, so in both the body
    /// draws as the surrounding content, noted once.
    func withOverlay(_ body: () -> Void) {
        if isRecordingBatch {
            noteBatchRecording("withOverlay inside makeBatch { } is not recorded as an overlay (the block draws as the batch's own content); draw the overlay where the batch is drawn instead.")
            body()
            return
        }
        if currentTarget != nil {
            noteOnce("withOverlay inside a layer block draws into the layer, which has no passes to draw after; draw the overlay on the canvas instead.")
            body()
            return
        }
        // A vector export is one surface written in call order, so the block's
        // commands are held aside and written after the rest, where the pass
        // puts them.
        if let recorder = svgRecorder {
            let held = SVGRecorder()
            held.outer = recorder
            svgRecorder = held
            overlayDepth += 1
            recomputeClipLevel()
            pushState()
            body()
            popState()
            overlayDepth -= 1
            recomputeClipLevel()
            svgRecorder = recorder
            recorder.overlayCommands.append(contentsOf: held.commands + held.overlayCommands)
            recorder.skippedImages += held.skippedImages
            return
        }
        if overlayDepth == 0 { overlayStart = batches.count }
        overlayDepth += 1
        currentKind = nil      // the first draw in the overlay opens a fresh batch
        recomputeClipLevel()   // clipping is per surface: the overlay starts unclipped
        pushState()
        body()
        popState()
        overlayDepth -= 1
        currentKind = nil      // and the next canvas draw opens its own
        recomputeClipLevel()
        // A `background` inside the block drops every run before it and moves
        // the start to what it left, so every run the block drew after its wipe
        // is the overlay's. A layer drawn inside the block keeps its runs: they
        // are that layer's, filled before the canvas like any layer's, and a
        // run tagged for the overlay pass on a layer is drawn by no pass.
        let from = min(overlayStart, batches.count)
        if overlayDepth == 0 {
            for i in from ..< batches.count where batches[i].target == nil {
                batches[i].overlay = true
                hasOverlay = true
            }
        }
    }

    /// Redirect `body` into a persistent `Feedback` layer's write surface, handing
    /// it last frame's content as `prev`. The block lands in the layer's back buffer
    /// (cleared transparent each frame unless `background(_:)` sets it); the renderer
    /// keeps the ping-pong pair across frames, so what's drawn becomes next frame's
    /// `prev`. Records exactly like `withTarget(_:)`, just with the previous-frame
    /// image passed in.
    func withFeedback(_ feedback: Feedback, _ body: (Image) -> Void) {
        withTarget(feedback.writeLayer) { body(feedback.previous) }
    }

    /// The no-argument form: redirect `body` into a `Feedback` layer's write surface,
    /// reading last frame by name via `feedback.previous` inside. Same recording as
    /// `withFeedback`; the closure parameter is the only difference.
    func withTarget(_ feedback: Feedback, _ body: () -> Void) {
        withTarget(feedback.writeLayer, body)
    }

    /// Redirect `body` into an `Accumulator`'s write surface: one more pass of
    /// samples (or `passes` of them) for its running mean. The block lands in a
    /// transient layer cleared every frame, which the renderer then adds into the
    /// persistent sum; the accumulator counts the passes at record time so its
    /// `passes` reads right inside the block. Records exactly like `withTarget(_:)`.
    /// A block counts as one pass at least: what it draws joins the sum, so
    /// the mean has to divide by it. And as `Accumulator.mostPassesInABlock`
    /// at most, which keeps the count a number the mean can be kept by.
    func withAccumulator(_ accumulator: Accumulator, passes: Int, _ body: () -> Void) {
        guard !isRecordingBatch else {
            noteBatchRecording("withAccumulator inside makeBatch { } is not recorded (the block is skipped); accumulate where the batch is drawn instead.")
            return
        }
        accumulator.notePasses(min(max(1, passes), Accumulator.mostPassesInABlock), frame: frameSerial)
        withTarget(accumulator.writeLayer, body)
    }

    /// Redirect `body` into a persistent `SimField`'s seed surface: the marks drawn
    /// inside are composited onto the field's current state, which the renderer then
    /// evolves one frame by the field's `Sim`. Records exactly like `withTarget(_:)`;
    /// the field carries its own state across frames (no `previous` to read).
    func withField(_ field: SimField, force: Vector2 = .zero, _ body: () -> Void) {
        field.seedForce = force
        withTarget(field.writeLayer, body)
    }

    /// Register `field` so the renderer steps it this frame even though nothing was
    /// drawn into it. A sim only evolves while its layer is among this frame's render
    /// targets, and `withField` is what normally puts it there. That is right for a sim
    /// you seed by drawing, but a self-organizing one (multi-scale Turing starts from
    /// noise and needs nothing) would otherwise sit frozen and read black, with no hint
    /// why. So reading the field registers it too, and the layer's clear color is what
    /// makes that safe: an unseeded frame renders a transparent seed, which composites
    /// nothing. Called from `SimField.image` and `SimField.filtered(_:)`.
    func ensureFieldSteps(_ field: SimField) {
        guard !isRecordingBatch, !renderTargets.contains(where: { $0 === field.writeLayer }) else { return }
        field.writeLayer.clearColor = .clear
        renderTargets.append(field.writeLayer)
        layerOwners.append(field)
    }

    /// A picture the GPU carries from one frame of a sketch to the next.
    enum CarriedPicture: Equatable {
        case feedbackLayer, simulationField, accumulator
        /// The history a screen-space reflection resolves over.
        case reflectionHistory
        /// The ring of frames a slit scan reads, over a layer or over the
        /// whole frame.
        case slitScan
        /// A compute step that reads a layer: what it writes carries into the
        /// next frame, and it reads the layer as drawn.
        case layerReadingStep
        /// Layers that draw each other's picture: one of them shows the
        /// other as the frame before left it.
        case layersInACircle
        /// A plain layer that draws its own picture, as the frame before
        /// left it.
        case layerDrawnIntoItself
        /// A layer that lights the scene, on a frame where something reads
        /// that light before the layers are filled (a solid drawn in a
        /// layer, the bounced light): it is lit by the layer as the frame
        /// before left it.
        case layerLightingALayer

        /// What a refusal calls it, with the call that makes one where there
        /// is one.
        var name: String {
            switch self {
            case .feedbackLayer: "a feedback layer (makeFeedback)"
            case .simulationField: "a simulation field (makeSimField)"
            case .accumulator: "an Accumulator (makeAccumulator, or the one a LineSpray holds)"
            case .reflectionHistory: "the history of its screen-space reflections"
            case .slitScan: "the ring of frames its slit scan keeps (makeLayerHistory)"
            case .layerReadingStep: "a compute step that reads a layer"
            case .layersInACircle: "layers that draw each other (one of them shows the other a frame late)"
            case .layerDrawnIntoItself: "a layer that draws its own picture (it shows itself a frame late)"
            case .layerLightingALayer: "a layer that lights the scene a frame late"
            }
        }
    }

    /// The first picture found that this frame carries on the GPU from the
    /// frame before, or nil when the frame's picture is its own drawing and
    /// nothing else. The kept canvas is asked apart (`accumulates`).
    ///
    /// A frame that carries one has to be rendered for the frames after it to
    /// be right, so a still renders every frame before the one it is asked
    /// for, a sequence renders the frames it skips, a frame the GPU threw
    /// away is not drawn again, and `--subframes` refuses the sketch (all
    /// but the last case, whose light a moment late is still that frame's
    /// light). A frame's layers are read for a circle last, and only when
    /// nothing cheaper to ask was found.
    var carriedPicture: CarriedPicture? {
        for target in renderTargets {
            switch target.origin {
            case .feedback: return .feedbackLayer
            case .simField: return .simulationField
            case .accumulate: return .accumulator
            default: break
            }
        }
        for result in filterOps {
            if case let .combine(_, _, op) = result.origin, case .screenSpaceReflections = op.kind {
                return .reflectionHistory
            }
            if case let .filter(_, filter) = result.origin, case .slitScan = filter.kind { return .slitScan }
        }
        // A slit scan over the finished frame keeps the same ring as one
        // over a layer.
        for filter in frameFilters {
            if case .slitScan = filter.kind { return .slitScan }
        }
        if firstLayerReadingDispatch < dispatches.endIndex { return .layerReadingStep }
        guard hasLayerWork else { return nil }
        // Any circle counts, one of layers made this frame included. Such
        // layers show nothing of a frame before on this frame, but a layer
        // made on first use and kept looks the same on its first frame, and
        // the frame after it reads what this one drew: left unrendered on the
        // way to a still, it would leave that frame nothing to read.
        let schedule = layerSchedule()
        if !schedule.early.isEmpty { return .layersInACircle }
        if !schedule.selfReading.isEmpty { return .layerDrawnIntoItself }
        // Asked last, since it is the one answer `--subframes` goes on to
        // draw, and nothing it refuses may hide behind it. Any fed layer
        // counts, a new one included, for the reason a new layer in a circle
        // does. What reads the light before the layers are filled is a
        // solid drawn in a layer, and the bounced light, on the canvas too.
        if environmentLayer != nil,
           renderTargets.contains(where: \.needsDepth) || globalIlluminationEnabled {
            return .layerLightingALayer
        }
        return nil
    }

    /// Whether this frame carries a picture on the GPU from the frame before
    /// (`carriedPicture`).
    var usesFeedback: Bool { carriedPicture != nil }

    /// Record a procedural generator as a source layer the renderer fills before
    /// any filters run (it reads no input). Returns the layer for compositing/filtering.
    func generate(_ generator: Generator, width: Int, height: Int, scale: Double) -> RenderTarget {
        let target = RenderTarget(width: width, height: height, scale: scale,
                                  drawer: self, origin: .generator(generator))
        renderTargets.append(target)
        return target
    }

    /// Record a filter of `input`, returning the output layer the renderer will fill.
    func recordFilter(_ filter: Filter, of input: RenderTarget) -> RenderTarget {
        // The transform needs a square power-of-two layer. Saying so here, where
        // the sketch's own call is, beats a layer that silently comes back
        // untouched later.
        switch filter.kind {
        case .fourier, .inverseFourier:
            let w = input.pixelWidth, h = input.pixelHeight
            if w != h || w < 2 || w & (w - 1) != 0 {
                noteOnce("a Fourier transform needs a square layer whose side is a power of two; \(w)x\(h) is left untouched. Try makeRenderTarget(width: 512, height: 512).")
            }
        default: break
        }
        noteSubPixelSpread(filter)
        // Precision follows the layer read: a filter over a single-precision layer
        // keeps single precision, so a chain never quantizes what its source kept.
        // A spectrum is single precision whatever it was taken from. Its lowest
        // frequency is the whole picture added up, hundreds of thousands on a
        // 512 square, and a combine over it (a mask, the usual next step) writes
        // a layer of the spectrum's precision: in half float that sum keeps
        // eleven bits and the picture does not come back.
        var precision = input.precision
        if case .fourier = filter.kind { precision = .float32 }
        let output = RenderTarget(width: input.width, height: input.height, scale: input.scale,
                                  drawer: self, origin: .filter(input: input, filter: filter),
                                  precision: precision)
        filterOps.append(output)
        return output
    }

    /// Record a combine of `base` with `aux`, returning the output layer the renderer
    /// will fill. Output follows `base`'s size, resolution and precision. Recorded into the same op
    /// list as filters: in record order, so both inputs (which must already exist to
    /// be referenced, and whose own filter/combine ops were appended earlier) are
    /// resolved before this op runs.
    func recordCombine(_ base: RenderTarget, _ aux: RenderTarget, _ op: Combine) -> RenderTarget {
        let output = RenderTarget(width: base.width, height: base.height, scale: base.scale,
                                  drawer: self, origin: .combine(base: base, aux: aux, op: op),
                                  precision: base.precision)
        filterOps.append(output)
        return output
    }

    /// Whether a combine of this frame reads `target`'s surface normals
    /// (ambient occlusion, screen-space reflections) and the layer holds a
    /// scene for them to come from: the renderer then captures a true
    /// mesh-normal layer for it, where the shader would otherwise rebuild a
    /// normal from depth, which is ambiguous at a concave seam. A hand-drawn
    /// depth map's layer holds no scene, so its frame stays as it was. Asked
    /// where the layer is filled, when the frame is whole, so it does not
    /// matter whether the combine was recorded before the layer's block or
    /// after it.
    func asksNormals(of target: RenderTarget) -> Bool {
        guard target.needsDepth else { return false }
        return filterOps.contains {
            guard case let .combine(base, _, op) = $0.origin, base === target else { return false }
            switch op.kind {
            case .ambientOcclusion, .screenSpaceReflections: return true
            default: return false
            }
        }
    }

    /// Queue a whole-frame filter, applied to the finished frame before present.
    func postProcess(_ filter: Filter) {
        noteSubPixelSpread(filter)
        frameFilters.append(filter)
    }

    /// A blur or glow radius is in pixels. One between 0 and 1 is nearly always a
    /// share of the canvas written as if it were a pixel count, and it spreads
    /// nothing past the mark it comes from, so the glow a sketch asked for never
    /// appears. Said once, where the sketch's own call is.
    func noteSubPixelSpread(_ filter: Filter) {
        guard let spread = filter.spread, spread.radius > 0, spread.radius < 1 else { return }
        noteOnce("\(spread.name)(radius: \(spread.radius)) spreads less than a pixel, since the radius is in pixels; for a share of the canvas, write radius: width * \(spread.radius).",
                 key: "sub-pixel spread of \(spread.name)")
    }

    /// Roll the recorded geometry back to `s`, used by `background(_:)` inside a
    /// `withTarget` block to clear just that target's geometry. (Gradient rows are
    /// left as-is: any orphaned row is an unused strip texel, harmless.)
    private func truncate(to s: GeometrySnapshot) {
        batchRebuilds += 1
        if batches.count > s.batches { batches.removeLast(batches.count - s.batches) }
        if vertices.count > s.vertices { vertices.removeLast(vertices.count - s.vertices) }
        if sdfInstances.count > s.sdf { sdfInstances.removeLast(sdfInstances.count - s.sdf) }
        if imageVertices.count > s.image { imageVertices.removeLast(imageVertices.count - s.image) }
        if glyphVertices.count > s.glyph { glyphVertices.removeLast(glyphVertices.count - s.glyph) }
        if points.count > s.points { points.removeLast(points.count - s.points) }
        if meshVertices.count > s.mesh { meshVertices.removeLast(meshVertices.count - s.mesh) }
        if sdfGroups.count > s.sdfGroup { sdfGroups.removeLast(sdfGroups.count - s.sdfGroup) }
        if sdfNodes.count > s.sdfNode { sdfNodes.removeLast(sdfNodes.count - s.sdfNode) }
        if sdf3DGroups.count > s.sdf3DGroup { sdf3DGroups.removeLast(sdf3DGroups.count - s.sdf3DGroup) }
        if sdf3DNodes.count > s.sdf3DNode { sdf3DNodes.removeLast(sdf3DNodes.count - s.sdf3DNode) }
        if instancedMeshVertices.count > s.instancedMesh {
            instancedMeshVertices.removeLast(instancedMeshVertices.count - s.instancedMesh)
        }
        if meshInstances.count > s.meshInstance {
            meshInstances.removeLast(meshInstances.count - s.meshInstance)
        }
    }

    /// Open a `.particles` batch drawing `count` instances from the GPU `buffer`.
    /// It always appends (each draw carries its own buffer)
    /// and resets `currentKind` so a following primitive reopens its own batch. The
    /// particle buffer's positions are in canvas space, so no CTM applies to it.
    /// `maxSize` is the largest particle in the buffer when the caller knows it
    /// (`GeometryBatch.particleMaxSize`), which is what lets the renderer draw
    /// one vertex a particle.
    func recordParticles(_ buffer: ComputeBindable, count: Int, style: ParticleStyle = .marks,
                         maxSize: Double? = nil) {
        // A particle batch reads a compute buffer the GPU rewrites every frame;
        // there's nothing static to retain.
        if isRecordingBatch {
            noteBatchRecording("drawParticles inside makeBatch { } is not recorded (particles are already GPU-resident); draw them where the batch is drawn.")
            return
        }
        guard count > 0 else { return }
        currentKind = .particles
        currentBatchBlend = currentBlend
        currentBatchDepth = currentDepth
        currentBatchClip = activeClipLevel
        batches.append(GeometryBatch(kind: .particles, vertexStart: vertices.count,
                                     instanceStart: sdfInstances.count,
                                     imageStart: imageVertices.count,
                                     glyphStart: glyphVertices.count,
                                     pointStart: points.count,
                                     meshStart: meshVertices.count,
                                     sdfGroupStart: sdfGroups.count,
                                     sdf3DGroupStart: sdf3DGroups.count,
                                     blendMode: currentBlend,
                                     particleBuffer: buffer, particleCount: count,
                                     particleStyle: style,
                                     particleMaxSize: maxSize.map { Float($0) },
                                     depth: currentDepth, target: currentTarget,
                                     clipLevel: activeClipLevel))
        batches[batches.count - 1].stepsBefore = dispatches.count
    }

    /// Open a `.points3D` batch drawing `count` camera-facing splats straight from the
    /// GPU `buffer` (a compute-written `OllinPoint` array), rather than from the
    /// frame's uploaded point list. The 3D sibling of `recordParticles`: world-space
    /// positions the GPU already holds, so nothing round-trips through the CPU. A no-op
    /// without a camera, like `drawPointCloud`.
    func recordPointCloud(_ buffer: ComputeBindable, count: Int) {
        // Same reasoning as the particle path: the buffer is rewritten every frame, so
        // there is nothing static for a retained batch to hold.
        if isRecordingBatch {
            noteBatchRecording("a GPU point cloud inside makeBatch { } is not recorded (its points are already GPU-resident); draw it where the batch is drawn.")
            return
        }
        guard camera3D != nil, count > 0 else { return }
        // Vector export is 2D only, and a splat cloud has no outline to write.
        if svgRecorder != nil { return }
        if let spatialRecorder { spatialRecorder.skip("a GPU particle system"); return }
        currentTarget?.needsDepth = true   // 3D in a target → that pass carries depth
        // Left open to nothing, so a following `drawPointCloud` opens its own batch
        // rather than merging its uploaded points into this one (where they would be
        // passed over: a batch carrying a GPU buffer draws that buffer and nothing else).
        currentKind = nil
        currentBatchBlend = currentBlend
        currentBatchDepth = currentDepth
        currentBatchClip = activeClipLevel
        batches.append(GeometryBatch(kind: .points3D, vertexStart: vertices.count,
                                     instanceStart: sdfInstances.count,
                                     imageStart: imageVertices.count,
                                     glyphStart: glyphVertices.count,
                                     pointStart: points.count,
                                     meshStart: meshVertices.count,
                                     sdfGroupStart: sdfGroups.count,
                                     sdf3DGroupStart: sdf3DGroups.count,
                                     blendMode: currentBlend,
                                     particleBuffer: buffer, particleCount: count,
                                     depth: currentDepth, target: currentTarget,
                                     clipLevel: activeClipLevel))
        batches[batches.count - 1].stepsBefore = dispatches.count
    }

    /// Set the standard compute uniforms for this frame (called by the runner before
    /// `draw()`). `particleCount`/`custom` are filled per dispatch.
    func setComputeFrame(resolution: SIMD2<Float>, mouse: SIMD2<Float>,
                         time: Float, dt: Float, frameCount: UInt32) {
        computeUniforms = OllinComputeUniforms(
            resolution: resolution, mouse: mouse, time: time, dt: dt,
            frameCount: frameCount, particleCount: 0, custom: .zero)
    }

    /// What a recorded primitive is on the canvas, which decides how hollow
    /// mode, a combine block, and the corners of its outline treat it in a
    /// vector file.
    enum VectorKind {
        /// A path the stroker expands: `strokeJoin` shapes its corners and a
        /// width profile its width.
        case path
        /// An analytic region: `hollow` turns it into a band, a combine block
        /// merges it, and its outline is a band around its edge, round at the
        /// outer corners whatever the join.
        case region
        /// An analytic mark `hollow` leaves alone (a point marker, a ring); a
        /// combine block still merges it.
        case mark
    }

    /// Record one vector primitive for SVG export, snapshotting the current style
    /// and CTM. Fill and stroke are passed explicitly (a line has no fill; a point
    /// has no stroke); an invisible stroke (no paint or zero width) is dropped.
    /// `kind` says what the primitive is on the canvas (see `VectorKind`), so
    /// the file carries what the canvas shows of it.
    func svgRecord(_ geometry: SVGGeometry, fill: Paint?, stroke: Paint?, as kind: VectorKind = .path) {
        guard svgRecorder != nil else { return }
        // Inside a combine block an analytic shape is a leaf of the merged
        // field, drawn when the block closes, as on the canvas.
        if kind != .path, !combineStack.isEmpty {
            captureVectorLeaf(geometry, fill: fill)
            return
        }
        // Hollow mode: the region goes in as the band it is on the canvas, a
        // real outline with a hole, so a hatch shades the band and a plotter
        // follows both of its rims. A dashed outline still follows the shape's
        // own edge, as it does on the canvas.
        if kind == .region, hollowWidth > 0, let band = hollowBand(of: geometry) {
            let isDashed = strokeDashPattern.map { !$0.isSolid } ?? false
            svgRecord(.path(band), fill: fill, stroke: isDashed ? nil : stroke, as: .mark)
            if isDashed { svgRecord(geometry, fill: nil, stroke: stroke, as: .mark) }
            return
        }
        let visibleStroke = (stroke != nil && strokeWidth > 0) ? stroke : nil
        // A medium is shaded per pixel, which a vector file has no way to carry:
        // the stroke goes in as the flat ribbon it is without one, a line a
        // plotter draws.
        if visibleStroke != nil, strokeMediumShape != nil {
            noteOnce("strokeMedium(_:) is raster; a vector export writes the stroke as its flat ribbon.")
        }
        if fill != nil, fillMediumShape != nil {
            noteOnce("fillMedium(_:) is raster; a vector export writes the fill flat.")
        }
        // A dash is cut along the path here, the same cut the screen draws, so
        // the file carries every dash as a subpath of its own: a plotter lifts
        // the pen at each gap. The fill, if any, stays the shape it was, and a
        // width profile over the dashes reads its place on the whole path.
        if let visibleStroke, let dash = strokeDashPattern, !dash.isSolid,
           let paths = geometry.strokePaths ?? analyticOutlines(of: geometry) {
            if fill != nil { svgAppend(geometry, fill: fill, stroke: nil) }
            var dashes: [Contour] = []
            var outlines: [Contour] = []
            for (points, isClosed) in paths {
                guard let pieces = dashCut(points, closed: isClosed) else {
                    if let outline = variableStrokeOutline(points, closed: isClosed) {
                        outlines.append(contentsOf: outline.contours)
                    } else {
                        dashes.append(Contour(points, closed: isClosed))
                    }
                    continue
                }
                for piece in pieces {
                    if let outline = variableStrokeOutline(piece.points, closed: false,
                                                           fractions: piece.fractions) {
                        outlines.append(contentsOf: outline.contours)
                    } else {
                        dashes.append(Contour(piece.points, closed: false))
                    }
                }
            }
            if !dashes.isEmpty {
                svgAppend(.path(Shape(contours: dashes, winding: .evenOdd)), fill: nil, stroke: visibleStroke)
            }
            if !outlines.isEmpty {
                svgAppend(.path(Shape(contours: outlines, winding: .nonZero)), fill: visibleStroke, stroke: nil)
            }
            return
        }
        // A width profile has no single `stroke-width` to express it, so the stroke
        // exports as the region it covers: a filled outline, still vector and still
        // true to size. The fill, if any, stays the shape it was.
        // An analytic shape's outline carries one width on the canvas, so a
        // profile leaves it alone here too.
        if let visibleStroke, kind == .path, !strokeProfileShape.isUniform,
           let paths = geometry.strokePaths {
            if fill != nil { svgAppend(geometry, fill: fill, stroke: nil) }
            for (points, isClosed) in paths {
                if let outline = variableStrokeOutline(points, closed: isClosed) {
                    svgAppend(.path(outline), fill: visibleStroke, stroke: nil)
                }
            }
            return
        }
        // An analytic shape's outline is every point within half the weight of
        // its edge: round at the outer corners, sharp at the inner ones, which
        // is what a round join draws. Under a medium the canvas hands the
        // outline to the stroked path, and the join in force shapes it.
        let isBand = kind != .path && strokeMediumShape == nil
        svgAppend(geometry, fill: fill, stroke: visibleStroke, join: isBand ? .round : nil)
    }

    /// The band `hollow` leaves of an analytic region: every point within half
    /// the band's width of the outline, which is the outline stroked at that
    /// width with round joins. A circle's band is the ring between two circles
    /// and is built as one; `nil` when the geometry has no outline to follow.
    private func hollowBand(of geometry: SVGGeometry) -> Shape? {
        let half = hollowWidth / 2
        if case let .ellipse(center, rx, ry) = geometry, abs(rx - ry) <= 1e-9 * max(rx, 1) {
            let outer = rx + half, inner = rx - half
            func circle(_ r: Double) -> Contour {
                Contour(svgOffset(SDFOutline.ellipse(radiusX: r, radiusY: r, segments: circleSegments(for: r)), center),
                        closed: true)
            }
            return Shape(contours: inner > 0 ? [circle(outer), circle(inner)] : [circle(outer)], winding: .evenOdd)
        }
        let paths: [(points: [Vector2], closed: Bool)]
        if case let .ellipse(center, rx, ry) = geometry {
            paths = [(circleOutline(radiusX: rx, radiusY: ry, at: center), true)]
        } else if let own = geometry.strokePaths ?? analyticOutlines(of: geometry) {
            paths = own
        } else {
            return nil
        }
        let outline = Shape(contours: paths.map { Contour($0.points, closed: $0.closed) }, winding: .nonZero)
        let band = outline.stroked(width: hollowWidth, join: .round, cap: .round)
        return band.contours.isEmpty ? nil : band
    }

    /// Record a stroke its caller has already cut and measured: a line through
    /// the 3D camera, a piece of its projection at a time. `fractions` is where
    /// each point sits on the whole line, which a width profile reads; with a
    /// profile on the piece goes in as the outline it covers, and without one as
    /// a stroked path.
    func svgRecordStroke(_ points: [Vector2], closed: Bool, fractions: [Double]?, stroke: Paint) {
        guard svgRecorder != nil, strokeWidth > 0 else { return }
        if let outline = variableStrokeOutline(points, closed: closed, fractions: fractions) {
            svgAppend(.path(outline), fill: stroke, stroke: nil)
        } else {
            svgAppend(closed ? .polygon(points) : .polyline(points), fill: nil, stroke: stroke)
        }
    }

    /// Append one recorded command (and its symmetry copies) to the vector
    /// recorder. `stroke` is already resolved to what should actually be stroked;
    /// `join` overrides the join in force for an outline the canvas draws its
    /// own way.
    private func svgAppend(_ geometry: SVGGeometry, fill: Paint?, stroke: Paint?, join: StrokeJoin? = nil) {
        guard let recorder = svgRecorder else { return }
        // The canvas fills closed outlines only, and a reader fills an open one
        // as if it were closed. So a path with an open contour is written as
        // its fill over the closed contours alone, then its stroke over all of
        // them, which composites as the one element would.
        if let fill, case let .path(shape) = geometry, shape.contours.contains(where: { !$0.isClosed }) {
            let closed = shape.contours.filter(\.isClosed)
            if !closed.isEmpty {
                svgAppend(.path(Shape(contours: closed, winding: shape.winding)), fill: fill, stroke: nil, join: join)
            }
            if stroke != nil { svgAppend(geometry, fill: nil, stroke: stroke, join: join) }
            return
        }
        guard fill != nil || stroke != nil else { return }
        let style = SVGStyle(fill: fill, stroke: stroke, strokeWidth: strokeWidth,
                             join: join ?? strokeJoinStyle, cap: strokeCapStyle, blend: currentBlend)
        recorder.commands.append(.draw(RecordedSVG(geometry: geometry, style: style,
                                                   transform: transform)))
        // Symmetry replicates in vector form too: one more command per remaining
        // fold, the fold left-composed onto the CTM like the raster paths do.
        if let folds = symmetryFolds {
            for fold in folds.dropFirst() {
                recorder.commands.append(.draw(RecordedSVG(geometry: geometry, style: style,
                                                           transform: fold * transform)))
            }
        }
    }

    /// Shift origin-centered outline points into user space around `c`.
    func svgOffset(_ points: [Vector2], _ c: Vector2) -> [Vector2] {
        points.map { $0 + c }
    }

    /// The outline of an analytic element as a path for a dash to lay along:
    /// the same points the screen strokes for it while a dash is on, so the
    /// exported dashes fall where the rendered ones do. `nil` for anything that
    /// already carries its stroke paths.
    private func analyticOutlines(of geometry: SVGGeometry) -> [(points: [Vector2], closed: Bool)]? {
        switch geometry {
        case let .ellipse(center, rx, ry):
            let outline = SDFOutline.ellipse(radiusX: rx, radiusY: ry,
                                             segments: circleSegments(for: max(rx, ry)))
            return [(svgOffset(outline, center), true)]
        case let .rect(corner, w, h, radii):
            return [(SDFOutline.roundedRect(corner: corner, width: w, height: h, radii: radii), true)]
        default:
            return nil
        }
    }

    /// Record a marching-squares traced outline, loops already in user space. A
    /// single boundary loop stays a plain polygon; a multi-loop trace becomes an
    /// even-odd path, which reconstructs the SDF's region exactly (crossing any
    /// zero contour flips inside/outside, which *is* the even-odd rule).
    func svgRecordTraced(_ loops: [[Vector2]], fill: Paint?, stroke: Paint?, as kind: VectorKind = .path) {
        if loops.count == 1 {
            svgRecord(.polygon(loops[0]), fill: fill, stroke: stroke, as: kind)
        } else if !loops.isEmpty {
            let contours = loops.map { Contour($0, closed: true) }
            svgRecord(.path(Shape(contours: contours, winding: .evenOdd)), fill: fill, stroke: stroke, as: kind)
        }
    }

    /// The same, for loops in the shape's local space placed at `c`.
    func svgRecordTraced(_ loops: [[Vector2]], at c: Vector2, fill: Paint?, stroke: Paint?,
                         as kind: VectorKind = .path) {
        svgRecordTraced(loops.map { svgOffset($0, c) }, fill: fill, stroke: stroke, as: kind)
    }

    /// Current affine transform (2D homogeneous), applied to every emitted
    /// vertex. Reset to identity each frame.
    var transform = matrix_identity_float3x3

    /// Tracks whether `transform` is still the identity, so `emit` can skip the
    /// per-vertex matrix multiply for the common case of a sketch that never
    /// translates/rotates/scales (the matmul runs hundreds of thousands of times
    /// a frame otherwise).
    var transformIsIdentity = true

    /// The 3D model matrix — the spatial sibling of `transform`, for geometry that
    /// goes through the `camera3D` rather than the 2D canvas (point clouds today). Built by
    /// the 3D `translate`/`rotate*`/`scale` overloads and reset to identity each
    /// frame. It composes *inside* the camera: a point reaches clip space as
    /// `projection · view · model · p`. Kept separate from the 2D affine so the 2D
    /// path stays byte-identical — a 2D-only sketch never touches it.
    ///
    /// This is the one the renderer reads: `worldModel` measured from `worldOrigin`,
    /// in the single precision the GPU takes.
    private(set) var modelMatrix = matrix_identity_float4x4

    /// Tracks whether `modelMatrix` is still the identity, so `drawPointCloud` can
    /// skip the per-point matrix multiply when no 3D transform is active and the
    /// frame is measured from the world's center.
    private(set) var modelIsIdentity = true

    /// The 3D model matrix in the sketch's own world, in doubles. The 3D transform
    /// calls compose onto this one, so a place far from the center keeps its digits
    /// until it is measured from `worldOrigin`.
    private(set) var worldModel = matrix_identity_double4x4
    private(set) var worldIsIdentity = true

    /// Put `matrix` in force as the 3D transform.
    func setWorldModel(_ matrix: simd_double4x4, isIdentity: Bool = false) {
        worldModel = matrix
        worldIsIdentity = isIdentity
        modelIsIdentity = isIdentity && worldOrigin == .zero
        modelMatrix = simd_float4x4(worldOrigin == .zero ? matrix : matrix.measured(from: worldOrigin))
    }

    /// Saved (transform + style) snapshots for `pushState()`/`popState()` / `withState`.
    private var stateStack: [SavedState] = []

    private struct SavedState {
        var transform: matrix_float3x3
        var transformIsIdentity: Bool
        var worldModel: simd_double4x4
        var worldIsIdentity: Bool
        /// The single-precision model as it was measured, and from where, so a pop in
        /// the same frame restores it without measuring again.
        var modelMatrix: simd_float4x4
        var modelIsIdentity: Bool
        var measuredFrom: Vector3
        var fillPaint: Paint?
        var strokePaint: Paint?
        var strokeSet: Bool
        var strokeWidth: Double
        var pointDiameter: Double
        var marker: PointMarker
        var hollowWidth: Double
        var strokeAlignment: StrokeAlign
        var strokeJoinStyle: StrokeJoin
        var strokeCapStyle: StrokeCap
        var strokeProfileShape: StrokeProfile
        var strokeOpacityShape: StrokeProfile
        var strokePaceShape: StrokeProfile?
        var strokeBrushShape: Brush?
        var strokeMediumShape: StrokeMedium?
        var fillMediumShape: FillMedium?
        var strokeDashPattern: StrokeDash?
        var strokeDashUnitsMode: StrokeUnits
        var strokeUnitsMode: StrokeUnits
        var currentMaterial: Material
        var wireframeEnabled: Bool
        var featureEdgeAngle: Double?
        var currentMatcap: Image?
        var currentFont: ActiveFont
        var textPixelSize: Double
        var textAlignH: HorizontalTextAlign
        var textAlignV: VerticalTextAlign
        var textRenderMode: TextMode
        var textWritingDirection: TextDirection
        var textJustifies: Bool
        var textHangsPunctuation: Bool
        var tintColor: Color?
        var imageSamplingMode: ImageSampling
        var currentBlend: BlendMode
        var currentDepth: Float?
        var symmetryFolds: [matrix_float3x3]?
        /// The lamps, ambient, and lighting mode in force. Stacked like the blend
        /// and the depth, so a block that sets its own lamps lights only what it
        /// draws; the bottom entry is the frame's own set (`baseLightState`).
        var lightState: LightState
    }

    // MARK: State setters (mirrors the bare API on `Sketch`)

    /// Set the background/clear color. This also wipes what the canvas has
    /// recorded so far this frame (background paints over everything on it),
    /// while a layer drawn earlier in the frame keeps its marks. In accumulation
    /// mode (`noClear`) it additionally wipes the persistent canvas this frame, the
    /// way to reset a long exposure (see `backgroundSetThisFrame`).
    func background(_ color: Color) {
        // A background inside a batch recording would wipe the recording itself;
        // it's the frame's wipe, not batch content, so it can't be recorded.
        if isRecordingBatch {
            noteBatchRecording("background(_:) inside makeBatch { } is not recorded; set the background where the batch is drawn.")
            return
        }
        // Inside a `withTarget` block, background clears *that layer*: its clear
        // color, and everything the frame has drawn into it so far, in this
        // block or an earlier one. The canvas and every other layer keep theirs,
        // a layer drawn inside this block among them.
        if let frame = targetStack.last {
            let target = frame.target
            target.clearColor = color
            // A vector export forgets the same things: what this block has
            // recorded, and what the frame's earlier blocks on the layer did.
            if let recorder = svgRecorder {
                vectorLayers[ObjectIdentifier(target)]?.commands.removeAll()
                recorder.wipe()
            }
            // When nothing but this layer has drawn since the block opened, what
            // the block recorded is the end of every list and is cut off. Runs
            // that cannot be cut (an earlier block's, or this block's with
            // another layer's between them) are handed to a surface no pass
            // draws, in place.
            let opened = min(frame.snapshot.batches, batches.count)
            if batches[opened...].allSatisfy({ $0.target === target }) { truncate(to: frame.snapshot) }
            for i in batches.indices where batches[i].target === target { batches[i].target = wipedRuns }
            volumeDraws.removeAll { $0.target === target }
            // The solids that asked for a depth are gone with their runs;
            // what is drawn after the wipe asks again.
            target.needsDepth = false
            currentKind = nil
            currentBatchDepth = nil
            // Clip pushes recorded inside this target were truncated too; re-record
            // the still-open ones so drawing after the wipe stays clipped.
            reemitClipPushes(target: frame.target)
            return
        }
        // Inside a view box the frame's clear color belongs to the whole canvas and
        // to every other box on it, so a wipe here is a filled rectangle over this
        // box's own virtual canvas instead. The clip in force keeps it inside the
        // box, and drawing it in call order covers whatever the box drew first.
        if let canvas = viewBoxCanvases.last {
            let saved = fillPaint, savedStroke = strokePaint
            fillPaint = .color(color)
            strokePaint = nil
            drawRect(Rectangle(x: 0, y: 0, width: canvas.x, height: canvas.y))
            fillPaint = saved
            strokePaint = savedStroke
            return
        }
        backgroundColor = color
        backgroundSetThisFrame = true
        // What the canvas held is gone from the picture, so it goes from a
        // vector export's record too; a layer keeps its own drawing.
        svgRecorder?.wipe()
        batchRebuilds += 1
        // A layer drawn earlier this frame (`withTarget`, `withField`, ...) is
        // not the canvas, so its runs stay; only the canvas's own go. A frame
        // that set its background before any layer has none to keep.
        if batches.contains(where: { $0.target != nil }) {
            keepOnlyLayerRuns()
        } else {
            vertices.removeAll(keepingCapacity: true)
            sdfInstances.removeAll(keepingCapacity: true)
            imageVertices.removeAll(keepingCapacity: true)
            glyphVertices.removeAll(keepingCapacity: true)
            points.removeAll(keepingCapacity: true)
            lineCoreVertices.removeAll(keepingCapacity: true)
            lineFringeVertices.removeAll(keepingCapacity: true)
            meshVertices.removeAll(keepingCapacity: true)
            meshBoundsCache = nil
            instancedMeshVertices.removeAll(keepingCapacity: true)
            meshInstances.removeAll(keepingCapacity: true)
            sdfGroups.removeAll(keepingCapacity: true)
            sdfNodes.removeAll(keepingCapacity: true)
            sdf3DGroups.removeAll(keepingCapacity: true)
            sdf3DNodes.removeAll(keepingCapacity: true)
            batches.removeAll(keepingCapacity: true)
            webSources.removeAll(keepingCapacity: true)
        }
        // Mover ranges index the mesh lists the wipe just emptied or moved; a
        // range left behind would send the velocity pass past the frame's
        // vertex buffer. (The history keeps its entries: a redrawn block this
        // frame takes a fresh occurrence key, and unmatched entries prune next
        // frame.)
        moverRanges.removeAll(keepingCapacity: true)
        moverPreviousPositions.removeAll(keepingCapacity: true)
        instancedMoverRanges.removeAll(keepingCapacity: true)
        moverPreviousInstances.removeAll(keepingCapacity: true)
        volumeDraws.removeAll { $0.target == nil }
        hasOverlay = false   // the overlay's runs are the canvas's, and went with it
        currentKind = nil
        currentBatchDepth = nil
        hasDepthScene = false   // background wipes the recorded scene quad too
        // A background inside a withClip block: the recorded pushes were wiped with
        // the batches, so re-record the still-open ones. Inside an overlay block
        // the block's runs begin again here, after the canvas's own clips and
        // before the block's.
        reemitClipPushes(target: nil, overlay: false)
        if isDrawingOverlay {
            overlayStart = batches.count
            reemitClipPushes(target: nil, overlay: true)
        }
    }

    /// The canvas wipe on a frame that has already drawn into a layer: every
    /// shared list is rebuilt from the layer runs alone, in their order, each
    /// run's starts moved to where its geometry now sits, so the frame reads
    /// exactly as if the canvas had drawn nothing before the wipe. A run's
    /// geometry in a list is everything from its start up to the next run's
    /// (the extent the renderer reads); the instanced copies and the 3D lines
    /// move by their own counts, a distance-field group carries its node
    /// program with it, and a web source moves with the vertices it became.
    private func keepOnlyLayerRuns() {
        var kept: [GeometryBatch] = []
        var keptVertices: [OllinVertex] = [], keptSDF: [SDFInstance] = []
        var keptImage: [OllinImageVertex] = [], keptGlyph: [OllinImageVertex] = []
        var keptPoints: [OllinPoint] = [], keptMesh: [OllinMeshVertex] = []
        var keptGroups: [SDFGroupInstance] = [], keptNodes: [SDFNode] = []
        var keptGroups3D: [SDF3DGroupInstance] = [], keptNodes3D: [SDFNode3D] = []
        var keptInstanced: [OllinMeshVertex] = [], keptInstances: [OllinMeshInstance] = []
        var keptCore: [OllinLineVertex] = [], keptFringe: [OllinLineVertex] = []
        var keptSources: [WebSource] = []
        func move<T>(_ list: [T], _ range: Range<Int>, into moved: inout [T]) -> Int {
            let start = moved.count
            moved.append(contentsOf: list[range])
            return start
        }
        // Sources are recorded in vertex order, so one pass walks them beside the runs.
        var source = 0
        for i in batches.indices {
            let next = i + 1 < batches.count ? batches[i + 1] : nil
            let vertexEnd = next?.vertexStart ?? vertices.count
            guard batches[i].target != nil else {
                while source < webSources.count, webSources[source].vertexRange.lowerBound < vertexEnd { source += 1 }
                continue
            }
            var run = batches[i]
            let shift = keptVertices.count - run.vertexStart
            while source < webSources.count, webSources[source].vertexRange.lowerBound < vertexEnd {
                var moved = webSources[source]
                if moved.vertexRange.lowerBound >= run.vertexStart {
                    moved.vertexRange = (moved.vertexRange.lowerBound + shift) ..< (moved.vertexRange.upperBound + shift)
                    keptSources.append(moved)
                }
                source += 1
            }
            run.vertexStart = move(vertices, run.vertexStart ..< vertexEnd, into: &keptVertices)
            run.instanceStart = move(sdfInstances, run.instanceStart ..< (next?.instanceStart ?? sdfInstances.count),
                                     into: &keptSDF)
            run.imageStart = move(imageVertices, run.imageStart ..< (next?.imageStart ?? imageVertices.count),
                                  into: &keptImage)
            run.glyphStart = move(glyphVertices, run.glyphStart ..< (next?.glyphStart ?? glyphVertices.count),
                                  into: &keptGlyph)
            run.pointStart = move(points, run.pointStart ..< (next?.pointStart ?? points.count), into: &keptPoints)
            run.meshStart = move(meshVertices, run.meshStart ..< (next?.meshStart ?? meshVertices.count),
                                 into: &keptMesh)
            let groupEnd = next?.sdfGroupStart ?? sdfGroups.count
            let groups = sdfGroups[run.sdfGroupStart ..< groupEnd]
            run.sdfGroupStart = keptGroups.count
            for var group in groups {
                let nodes = Int(group.nodeStart) ..< Int(group.nodeStart + group.nodeCount)
                group.nodeStart = UInt32(move(sdfNodes, nodes, into: &keptNodes))
                keptGroups.append(group)
            }
            let fieldEnd = next?.sdf3DGroupStart ?? sdf3DGroups.count
            let fields = sdf3DGroups[run.sdf3DGroupStart ..< fieldEnd]
            run.sdf3DGroupStart = keptGroups3D.count
            for var field in fields {
                let nodes = Int(field.nodeStart) ..< Int(field.nodeStart + field.nodeCount)
                field.nodeStart = UInt32(move(sdf3DNodes, nodes, into: &keptNodes3D))
                keptGroups3D.append(field)
            }
            run.instancedVertexStart = move(instancedMeshVertices,
                                            run.instancedVertexStart ..< run.instancedVertexStart + run.instancedVertexCount,
                                            into: &keptInstanced)
            run.meshInstanceStart = move(meshInstances,
                                         run.meshInstanceStart ..< run.meshInstanceStart + run.meshInstanceCount,
                                         into: &keptInstances)
            run.lineCoreStart = move(lineCoreVertices, run.lineCoreStart ..< run.lineCoreStart + run.lineCoreCount,
                                     into: &keptCore)
            run.lineFringeStart = move(lineFringeVertices,
                                       run.lineFringeStart ..< run.lineFringeStart + run.lineFringeCount,
                                       into: &keptFringe)
            kept.append(run)
        }
        batches = kept
        vertices = keptVertices
        sdfInstances = keptSDF
        imageVertices = keptImage
        glyphVertices = keptGlyph
        points = keptPoints
        meshVertices = keptMesh
        sdfGroups = keptGroups
        sdfNodes = keptNodes
        sdf3DGroups = keptGroups3D
        sdf3DNodes = keptNodes3D
        instancedMeshVertices = keptInstanced
        meshInstances = keptInstances
        lineCoreVertices = keptCore
        lineFringeVertices = keptFringe
        webSources = keptSources
    }

    /// A run starts: `setup()` is about to be run for it. What a read was last
    /// answered belongs to the run before, and the renderer starts everything it
    /// keeps for this drawer over when it sees the new number (`runSerial`).
    func beginRun() {
        runSerial &+= 1
        layerReadbackRecords.removeAll()
        // The layers the sketch still holds start over here, ahead of
        // `setup()` and the first `draw()`: a pass count, a field read on the
        // CPU, a picture drawn before its block is opened would otherwise be
        // the run before's until the renderer met the new run.
        keepsAPicture.removeAll { $0.isGone }
        for kept in keepsAPicture {
            kept.owner?.startOverWithTheRun()
            for held in kept.layers { held.layer?.texture = nil }
        }
        // What the frame before left for motion is another run's too: the
        // camera it ended on (which the next frame would take for the one
        // before it), and where its movers stood.
        sketchCamera = nil
        previousSketchCamera = nil
        moverHistory.removeAll()
        instancedMoverHistory.removeAll()
    }

    /// How many entries `keepsAPicture` holds, the gone ones included.
    var keptPicturesListed: Int { keepsAPicture.count }

    /// Something that keeps a picture from frame to frame was made, with the
    /// layers it shows it through: each is told when a run starts over
    /// (`beginRun`).
    func noteKeepsAPicture(_ owner: any StartsOverWithARun, through layers: [RenderTarget]) {
        if keepsAPicture.count >= keepsAPictureLimit {
            keepsAPicture.removeAll { $0.isGone }
            keepsAPictureLimit = max(64, keepsAPicture.count * 2)
        }
        keepsAPicture.append(KeptPicture(owner: owner, layers: layers.map { KeptLayer(layer: $0) }))
    }

    /// Stop clearing the canvas each frame: drawing accumulates on a persistent
    /// surface across frames (progressive refinement, long-exposure stills,
    /// paint-on-canvas). Pairs with `blendMode(.add)` for light-accumulation
    /// ("sandpainting") sketches. Call `background(_:)` to wipe the pile, or
    /// `clearEachFrame()` to return to the default. `precision` picks the
    /// surface's bits per channel (`accumulationPrecision`).
    func noClear(precision: LayerPrecision = .float32) {
        if !accumulates { pileSerial &+= 1 }
        accumulates = true
        // The kept surface is multisampled and resolved in its own format, so
        // single precision needs a GPU that does both (as a feedback layer's does).
        accumulationPrecision = LayerPrecision.gpuKeepsALoopInSinglePrecision ? precision : .float16
    }

    /// Return to clearing the canvas every frame (the default).
    func clearEachFrame() { accumulates = false }

    /// Set how the linear-float frame maps to the 8-bit display. A mode like
    /// `accumulates` — it persists across frames (not reset in `beginFrame`).
    func toneMap(_ map: ToneMap, exposure: Double) {
        toneMapMode = map
        toneMapExposure = exposure
    }

    func fill(_ color: Color) { fillPaint = .color(color) }
    func fill(_ gradient: Gradient) { fillPaint = .gradient(gradient) }
    func fill(_ shader: Shader) { fillPaint = .shader(shader) }
    func fill(_ paint: Paint) { fillPaint = paint }
    func noFill() { fillPaint = nil }
    func stroke(_ color: Color) { strokePaint = .color(color); strokeSet = true }
    func stroke(_ gradient: Gradient) { strokePaint = .gradient(gradient); strokeSet = true }
    func stroke(_ shader: Shader) { strokePaint = .shader(shader); strokeSet = true }
    func stroke(_ paint: Paint) { strokePaint = paint; strokeSet = true }
    func noStroke() { strokePaint = nil }
    func strokeWeight(_ weight: Double, in units: StrokeUnits = .screen) {
        strokeWidth = max(0, weight)
        strokeUnitsMode = units
    }
    func pointSize(_ size: Double) { pointDiameter = max(0, size) }
    func pointMarker(_ marker: PointMarker) { self.marker = marker }

    /// Draw region shapes as a constant-width band hugging their outline instead
    /// of a solid interior: the `fill` color paints the band, and an active
    /// `stroke` borders both of its edges (the way `drawRing` can be stroked).
    /// `width` is the band thickness, centered on the shape's edge.
    func hollow(_ width: Double) { hollowWidth = max(0, width) }

    /// Return to solid fills (the default).
    func solid() { hollowWidth = 0 }

    /// Replicate subsequent 2D drawing into `folds` copies rotated evenly around
    /// the current origin; `mirrored: true` adds a reflected copy per fold (the
    /// kaleidoscope's dihedral symmetry, mirrored across the local x-axis). The
    /// fold transforms are built once from the CTM at this call, each local
    /// rotation/reflection conjugated into canvas space, so they pivot on the
    /// origin (and axes) the transform stack has established here, and later
    /// transforms compose *inside* every fold. `folds <= 1` with no mirror turns
    /// symmetry off, as `noSymmetry()` does.
    func symmetry(_ folds: Int, mirrored: Bool = false) {
        let n = max(1, folds)
        guard n > 1 || mirrored else { symmetryFolds = nil; return }
        // Conjugate each local fold by the CTM: F = C · R · C⁻¹, so a replica's
        // effective CTM is F · C · L (later transforms L apply inside the fold).
        // A degenerate CTM (zero scale) can't be conjugated; fold about the
        // canvas origin instead of poisoning the geometry with non-finite math.
        let base = transform
        let invertible = abs(base.determinant) > 1e-12
        let c = invertible ? base : matrix_identity_float3x3
        let cInv = invertible ? c.inverse : matrix_identity_float3x3
        let mirror = Drawer.scaling(1, -1)
        var built: [matrix_float3x3] = []
        built.reserveCapacity(mirrored ? 2 * n : n)
        for k in 0..<n {
            let rot = Drawer.rotation(Float(Double(k) * .tau / Double(n)))
            // Keep fold 0 the exact identity so the primary copy is untouched.
            built.append(k == 0 ? matrix_identity_float3x3 : c * rot * cInv)
            if mirrored { built.append(c * (rot * mirror) * cInv) }
        }
        symmetryFolds = built
    }

    /// Stop replicating; back to drawing each call once (the default).
    func noSymmetry() { symmetryFolds = nil }

    /// Put the 2D transform back to the canvas's own and stop replicating: the
    /// state a finished layer is laid down under, since whatever transform and
    /// symmetry were in force already placed the marks inside it.
    func placeAtCanvasOrigin() {
        transform = matrix_identity_float3x3
        transformIsIdentity = true
        symmetryFolds = nil
    }

    /// Tint subsequent `drawImage` calls: every texel is multiplied by `color`,
    /// so its RGB recolors the image and its alpha fades it. The default (no tint)
    /// is the image unchanged.
    func tint(_ color: Color) { tintColor = color }

    /// Stop tinting images — back to drawing them unchanged (the default).
    func noTint() { tintColor = nil }

    /// How subsequent `drawImage` calls read a picture drawn larger than it is:
    /// `.linear` blends neighboring pixels (the default), `.nearest` keeps each
    /// one a hard square. Carried on the image batch, where the renderer picks
    /// the sampler; a picture drawn smaller than its pixels is blended either
    /// way (see `ImageSampling`).
    func imageSampling(_ mode: ImageSampling) { imageSamplingMode = mode }

    /// Set how subsequent shapes combine with the canvas (see `BlendMode`):
    /// `.normal` (default, lay over) or a combining mode like `.add` (sum as
    /// light). Applies to every drawn primitive until changed.
    func blendMode(_ mode: BlendMode) { currentBlend = mode }

    /// Set where a shape's stroke sits relative to its outline (see `StrokeAlign`):
    /// `.center` (default), `.inside`, or `.outside`. Affects the analytic SDF
    /// shapes; lines, point markers, and the tessellated paths stay centered.
    func strokeAlign(_ align: StrokeAlign) { strokeAlignment = align }

    /// Set how a stroked path turns its corners (see `StrokeJoin`): `.miter`
    /// (default), `.bevel`, or `.round`. Affects the fringe stroked paths with
    /// interior corners (`drawPolyline`, the `drawPolygon` outline, `drawShape`
    /// contours, the flattened `drawBezier`).
    func strokeJoin(_ join: StrokeJoin) { strokeJoinStyle = join }

    /// Set how the open ends of a stroked path finish (see `StrokeCap`): `.butt`
    /// (default), `.round`, or `.square`. Affects the open fringe stroked paths
    /// (`drawLine`, `drawBezier`, `drawPolyline`, open `drawShape` contours);
    /// closed outlines have no ends.
    func strokeCap(_ cap: StrokeCap) { strokeCapStyle = cap }

    /// Set how the stroke width varies along a path (see `StrokeProfile`). The
    /// profile multiplies `strokeWeight`, so `.taper()` makes a mark that swells to
    /// the set weight in the middle and vanishes at both ends. Affects the fringe
    /// stroked paths; the analytic SDF shapes keep their constant width.
    func strokeProfile(_ profile: StrokeProfile) { strokeProfileShape = profile }

    /// Return to a constant-width stroke (the default).
    func noStrokeProfile() { strokeProfileShape = .uniform }

    /// Repeat a shape along the path instead of expanding it into a continuous
    /// ribbon (see `Brush`). The stamp takes its size from `strokeWeight` and its
    /// color from `stroke`, and an ambient `strokeProfile` still shapes the size
    /// along the path. Affects the stroked paths; the analytic SDF shapes keep
    /// their continuous outline.
    func strokeBrush(_ brush: Brush) { strokeBrushShape = brush }

    /// Return to a continuous stroke (the default).
    func noStrokeBrush() { strokeBrushShape = nil }

    /// Shade the ribbon strokes in a material (see `StrokeMedium`): the stroke's
    /// color is the pigment and its alpha the density. Affects the stroked paths
    /// and the analytic shapes with a polygonal outline, which hand their outline
    /// to the ribbon while a medium is on.
    func strokeMedium(_ medium: StrokeMedium) { strokeMediumShape = medium }

    /// Return to a plain ribbon (the default).
    func noStrokeMedium() { strokeMediumShape = nil }

    /// Shade the fills in what they are made of (see `FillMedium`): the fill's
    /// color is the pigment and its alpha the opacity. Affects `drawShape`,
    /// `drawPolygon`, and the analytic shapes with a polygonal outline, which
    /// hand their outline to the fill path while a medium is on.
    func fillMedium(_ medium: FillMedium) { fillMediumShape = medium }

    /// Return to a flat fill (the default).
    func noFillMedium() { fillMediumShape = nil }

    /// Cut every stroked path into dashes (see `StrokeDash`). The pattern is cut
    /// along the path before it is expanded, so each dash takes the caps and a
    /// corner inside one keeps its join, while a profile, a brush, and an
    /// along-path gradient still read their place on the whole path. Affects
    /// the stroked paths; the analytic shapes with a polygonal outline hand it
    /// over while a dash is on, and the rest keep their continuous outline.
    ///
    /// `units` is how a line through the 3D camera measures the lengths: canvas
    /// points along the line as the camera shows it, or world units along the
    /// line in space. It is set with the pattern every time, so a pattern never
    /// outlives the unit it was given in. A 2D stroke reads the lengths in the
    /// drawing's own units whichever is named.
    func strokeDash(_ dash: StrokeDash, in units: StrokeUnits = .screen) {
        strokeDashPattern = dash
        strokeDashUnitsMode = units
    }

    /// Return to a whole stroke (the default).
    func noStrokeDash() {
        strokeDashPattern = nil
        strokeDashUnitsMode = .screen
    }

    /// The half-width at each point of a path, or `nil` when the stroke is the
    /// plain constant-width kind. `points` is the path as it will be expanded
    /// (already flattened and de-duplicated); `closed` wraps the last segment back
    /// to the first, which also makes the profile's `0` and `1` ends meet.
    ///
    /// Width is sampled *per path vertex* rather than per segment, which is what
    /// keeps the joins simple: the two segments meeting at a corner agree on the
    /// width there, so a corner is still the constant-width corner problem, solved
    /// at the local width.
    ///
    /// `fractions`, when given, is where each point sits on the whole path this
    /// one was cut from (a dash of it), so the profile keeps reading the whole
    /// rather than starting over at every dash.
    func strokeHalfWidths(for points: [Vector2], closed: Bool,
                          fractions: [Double]? = nil) -> [Double]? {
        guard !strokeProfileShape.isUniform, points.count >= 2 else { return nil }
        let fractions = fractions?.count == points.count ? fractions : nil
        let n = points.count
        var cum = [Double](repeating: 0, count: n)
        for i in 1..<n { cum[i] = cum[i - 1] + (points[i] - points[i - 1]).length }
        var total = cum[n - 1]
        if closed { total += (points[0] - points[n - 1]).length }
        let invTotal = total > 0 ? 1 / total : 0

        let hw = strokeWidth / 2
        return (0..<n).map { i in
            // The tangent at a vertex: the mean of the segments meeting there, so a
            // nib's width turns continuously through a corner instead of jumping.
            let prev = (i == 0) ? (closed ? n - 1 : 0) : i - 1
            let next = (i == n - 1) ? (closed ? 0 : n - 1) : i + 1
            let d = points[next] - points[prev]
            let len = d.length
            let dir = len > 1e-9 ? d / len : Vector2(1, 0)
            let t = fractions?[i] ?? cum[i] * invTotal
            return hw * strokeProfileShape(t, direction: dir)
        }
    }

    /// Set the active text font to a bitmap (pixel-grid) font. Defaults to
    /// `.builtIn`.
    func textFont(_ font: BitmapFont) { currentFont = .bitmap(font) }

    /// Set the active text font to an outline (vector `.ttf`/`.otf`) font.
    func textFont(_ font: OutlineFont) { currentFont = .outline(font) }

    /// Set the active text font to a stroke (single-line / plotter) font.
    func textFont(_ font: StrokeFont) { currentFont = .stroke(font) }

    /// Set the rendered text height in points — the height one line of glyphs
    /// occupies on screen (`drawText`). Defaults to 24.
    func textSize(_ size: Double) { textPixelSize = max(0, size) }

    /// Set the text anchor relative to the `drawText` position (see `HorizontalTextAlign` /
    /// `VerticalTextAlign`): horizontal `.left`/`.center`/`.right`, vertical
    /// `.top`/`.middle`/`.baseline`/`.bottom`.
    func textAlign(_ horizontal: HorizontalTextAlign, _ vertical: VerticalTextAlign = .baseline) {
        textAlignH = horizontal
        textAlignV = vertical
    }

    /// Set how outline text is rendered (see `TextMode`): `.outline` (default,
    /// per-glyph vector fill) or `.atlas` (the SDF-atlas scale path). A no-op for
    /// bitmap and stroke fonts.
    func textMode(_ mode: TextMode) { textRenderMode = mode }

    /// Set the base direction a line of text runs in (see `TextDirection`).
    func textDirection(_ direction: TextDirection) { textWritingDirection = direction }

    /// Stretch wrapped text so both edges of the box are flush (see `textJustify`).
    func textJustify(_ on: Bool = true) { textJustifies = on }

    /// Leave wrapped text at its natural width, the default.
    func noTextJustify() { textJustifies = false }

    /// Let a full stop or comma at the end of a line sit past that end, rather than
    /// pushing the character it follows onto the next line (see
    /// `textHangingPunctuation`).
    func textHangingPunctuation(_ on: Bool = true) { textHangsPunctuation = on }

    /// Keep every character inside the box, the default.
    func noTextHangingPunctuation() { textHangsPunctuation = false }

    // MARK: 3D camera & point clouds

    /// Set the active 3D camera for this frame (see `Camera3D`); drawing a point
    /// cloud needs one. The camera is per-frame state and resets to none each
    /// frame, so set it from `draw()` (3D sketches typically animate it). Setting
    /// it is what puts the frame into 3D — the renderer allocates a depth buffer
    /// and draws 3D geometry through it. A 2D-only frame never calls this.
    ///
    /// Inside a layer's block (`withTarget`) the camera is that layer's: the layer
    /// is drawn through it, and the canvas and every other layer keep their own.
    ///
    /// What is kept is the camera with any number nothing could be drawn through
    /// replaced (`Camera3D.drawable`), so every pass and every question about the
    /// frame reads the one that draws.
    func camera(_ camera: Camera3D) {
        let camera = camera.drawable
        settleWorldOrigin(for: camera)
        sketchCamera = camera
        if let layer = layerCameraScopes.last?.target {
            layerCameras[ObjectIdentifier(layer)] = camera
            if firstLayerWithCamera == nil { firstLayerWithCamera = ObjectIdentifier(layer) }
        }
    }

    /// Re-aim the frame's camera after `draw()` has run, for the two renders the
    /// spatial-video export makes of a single drawn frame.
    ///
    /// A stereo pair has to come out of **one** `draw()`. Running it twice would
    /// roll the sketch's randomness twice and step every simulation twice, and the
    /// sims that document themselves as not reproducible frame for frame would
    /// hand the two eyes genuinely different content. So the frame is drawn once
    /// and rendered twice, with the camera swapped in between. `previous` moves
    /// with it because motion blur measures against the last frame's camera, and
    /// left against right would read the eye separation itself as a sideways
    /// lurch of the whole world.
    ///
    /// What this cannot re-aim is anything the sketch already flattened during
    /// `draw()`: a `project()`, a `depth(at:)` placement, a billboard. Those keep
    /// the center camera's answer in both eyes, which puts them flat on the
    /// screen plane, and for the notices and overlays that use them that is
    /// usually what you want anyway.
    ///
    /// `layers` re-aims the layers that look through cameras of their own
    /// (`layerViews`), each to its own eye: a layer is a second view of the
    /// world, and a view has two eyes like the canvas's.
    ///
    /// Every camera here is in the sketch's own world. The frame keeps the origin
    /// its drawing was measured from, whichever eye looks at it.
    func aimStereoEye(_ camera: Camera3D?, previous: Camera3D?,
                      layers: [ObjectIdentifier: Camera3D] = [:]) {
        sketchCamera = camera
        previousSketchCamera = previous
        for (layer, eye) in layers where layerCameras[layer] != nil { layerCameras[layer] = eye }
    }

    /// One layer that set a camera of its own this frame: the camera as `draw()`
    /// set it, and the layer's shape.
    struct LayerView {
        var layer: ObjectIdentifier
        var camera: Camera3D
        var aspect: Double
        /// Whether the layer is rendered again for a second view of the frame.
        /// A layer that keeps its picture across frames (a feedback layer, an
        /// accumulator, a simulation field's seeds) is filled once a frame,
        /// however many times the frame is rendered, so it has one picture.
        var rendersPerView: Bool
    }

    /// The layers looking through cameras of their own this frame, in the order
    /// the frame opened them. Read once `draw()` has run, by a drive that renders
    /// the one drawn frame from more than one eye.
    var layerViews: [LayerView] {
        renderTargets.compactMap { target in
            guard let camera = layerCameras[ObjectIdentifier(target)] else { return nil }
            let perView = if case .geometry = target.origin { true } else { false }
            return LayerView(layer: ObjectIdentifier(target), camera: camera,
                             aspect: target.height > 0 ? Double(target.width) / Double(target.height) : 1,
                             rendersPerView: perView)
        }
    }

    /// A perspective 3D camera looking from `eye` at `target` (sugar over `camera`).
    func perspective(eye: Vector3, target: Vector3 = .zero, up: Vector3 = .unitY,
                     fieldOfView: Double = .pi / 3, near: Double = 0.1, far: Double = 1000) {
        camera(.perspective(eye: eye, target: target, up: up,
                            fieldOfView: fieldOfView, near: near, far: far))
    }

    /// An orthographic 3D camera looking from `eye` at `target`, framing `height`
    /// world units top-to-bottom (sugar over `camera`).
    func ortho(eye: Vector3, target: Vector3 = .zero, up: Vector3 = .unitY,
               height: Double, near: Double = 0.1, far: Double = 1000) {
        camera(.orthographic(eye: eye, target: target, up: up,
                             height: height, near: near, far: far))
    }

    /// Add a light to this frame's 3D scene (see `Light`). Per-frame, like the
    /// camera; meshes drawn after it shade through the material model. Taking control
    /// of the lights this way replaces the default rig.
    func addLight(_ light: Light) {
        lightState.lights.append(light)
        lightState.mode = .custom
    }

    /// Set the ambient (flat fill) light for this frame's 3D scene. Setting it
    /// replaces the default rig (an ambient alone is a flat, unshaded fill).
    func ambientLight(_ color: Color) {
        lightState.ambient = color
        lightState.mode = .custom
    }

    /// Place a decal for this frame: a projection box centered at `position`,
    /// stamping the picture along `direction` onto whatever mesh surfaces sit
    /// inside it. Per-frame like a light; the box's world→box rows are built
    /// once here so the fragment pays one matrix row-dot per axis. `height`
    /// defaults to the picture's own proportions, `depth` to the smaller of
    /// the two sides. Capped at `OLLIN_MAX_DECALS` per frame with a one-time
    /// note; repeated placements of one `Decal` share a texture layer.
    func placeDecal(_ decal: Decal, at position: Vector3, direction: Vector3,
                    width: Double, height: Double?, depth: Double?,
                    roll: Double, opacity: Double) {
        guard placedDecals.count < Int(OLLIN_MAX_DECALS) else {
            noteOnce("a frame holds up to \(Int(OLLIN_MAX_DECALS)) decals; the extras were skipped.")
            return
        }
        let h = height ?? width * decal.aspect
        let dp = depth ?? min(width, h)
        let axisLength = direction.length
        guard width > 0, h > 0, dp > 0, axisLength > 1e-9, opacity > 0 else { return }
        let axis = direction / axisLength
        // The projector frame, the light-cookie convention exactly (the
        // measured `right = axis × ref` order): +up in box space reads as the
        // image's top, and `roll` spins the picture about the projection axis.
        let ref = abs(axis.y) > 0.99 ? Vector3(0, 0, 1) : Vector3(0, 1, 0)
        var right = axis.cross(ref).normalized
        var up = right.cross(axis)
        if roll != 0 {
            let c = cos(roll), s = sin(roll)
            let spun = right * c + up * s
            up = up * c - right * s
            right = spun
        }
        let layer: Int
        if let found = usedDecals.firstIndex(of: decal) {
            layer = found
        } else {
            usedDecals.append(decal)
            layer = usedDecals.count - 1
        }
        var gpu = OllinDecal()
        gpu.axis = SIMD4<Float>(Float(axis.x), Float(axis.y), Float(axis.z), 0)
        gpu.params = SIMD4<Float>(Float(layer), 0, 0, Float(min(opacity, 1)))
        placedDecals.append(PlacedDecal(position: position,
                                        axes: (right / width, up / h, axis / dp), box: gpu))
    }

    /// The frame's decal list packed for fragment buffer 2 (`OllinDecals`):
    /// the placements in call order behind their count, zero-filled past it.
    func decalsUniform() -> OllinDecals {
        var u = OllinDecals()
        let n = min(placedDecals.count, Int(OLLIN_MAX_DECALS))
        u.count = Int32(n)
        withUnsafeMutableBytes(of: &u.decals) { raw in
            let buf = raw.bindMemory(to: OllinDecal.self)
            for i in 0..<n { buf[i] = placedDecals[i].gpu(from: worldOrigin) }
        }
        return u
    }

    func environment(_ env: Environment, fedLayer: RenderTarget? = nil) {
        environment = env
        environmentLayer = fedLayer
    }
    func noEnvironment() { environment = nil; environmentLayer = nil }

    /// Turn off lighting for this frame: meshes draw flat in their `fill` color
    /// (unlit), overriding the auto-lit default.
    func noLights() {
        lightState.lights.removeAll(keepingCapacity: true)
        lightState.ambient = nil
        lightState.mode = .off
    }

    /// Set the material's specular highlight strength (`0` matte; `~0.5` glossy).
    /// Drawing state, saved by `withState`; bound per mesh batch as they're drawn.
    func specular(_ strength: Double) { currentMaterial.specular = max(0, strength) }

    /// Set the material's Blinn-Phong specular exponent (higher = tighter, sharper
    /// highlight). Drawing state, saved by `withState`.
    func specularSharpness(_ exponent: Double) { currentMaterial.specularSharpness = max(1, exponent) }

    /// Give subsequent meshes an ink line of `width` canvas pixels in `color` (see
    /// `Material.outlineWidth`). Drawing state, saved by `withState`; `noOutline()`
    /// takes it off. A width change breaks the solid mesh batch, since the line's
    /// width and color are carried in the per-batch material uniform.
    func outline(width: Double, color: Color) {
        currentMaterial.outlineWidth = max(0, width)
        currentMaterial.outlineColor = color
    }

    /// Draw subsequent meshes with no ink line (the default).
    func noOutline() { currentMaterial.outlineWidth = 0 }

    /// Apply a whole `Material` finish at once — its shading model and every finish
    /// (specular, rim, subsurface, iridescence). The surface color stays the current
    /// `fill`. Drawing state, saved by `withState`; bound per mesh batch.
    func material(_ m: Material) { currentMaterial = m }

    /// Draw subsequent meshes as their triangle edges (a wireframe net) rather than
    /// filled surfaces. The edges take the current `stroke` color (or `fill` if no
    /// stroke) and `strokeWeight`; the faces are see-through, so it doesn't light.
    /// Drawing state, saved by `withState`.
    func wireframe(_ on: Bool) { wireframeEnabled = on }

    /// Wrap subsequent meshes in a *matcap* — a sphere texture (`Matcap.chrome`, a
    /// `Matcap.shaded(…)`, or any matcap `Image`) sampled by the view-space normal, so
    /// the whole look (lighting included) comes from the image and the scene lights and
    /// `material(_:)` are bypassed. The surface is tinted by the current `fill`
    /// (`.white` shows the matcap as-is). `noMatcap()` (or `matcap(nil)`) returns to the
    /// lit material path. Drawing state, saved by `withState`.
    func matcap(_ image: Image?) { currentMatcap = image }

    /// Wrap subsequent meshes in a built-in or generated `Matcap` (`.chrome`,
    /// `Matcap.shaded(…)`, …).
    func matcap(_ matcap: Matcap) { currentMatcap = matcap.image }

    /// Stop matcap shading — subsequent meshes light through the normal material model.
    func noMatcap() { currentMatcap = nil }

    // MARK: Picture paint and depth-only meshes

    /// What a `painted` block holds: the picture, the matrix that carries a
    /// point of space to its place in the picture, and where the block opened.
    struct PicturePaint {
        var image: Image
        /// Space to the picture: a point `(x, y, z, 1)` comes out as its place in
        /// the picture (0…1 across and down from the top left) times its distance
        /// from the camera that took it, with that distance in `w`. `nil` when
        /// the picture is laid by each mesh's own texture coordinates, which
        /// are places in the picture already.
        var toPicture: simd_double4x4?
        /// The model matrix when the block opened: where a mesh's own points
        /// stood when they were painted, whatever moves them afterwards.
        var restModel: simd_double4x4
    }

    /// The matrix that carries a point of space to its place in a picture
    /// `camera` took, the picture filling the camera's whole view (see
    /// `PicturePaint.toPicture`).
    static func pictureMatrix(of camera: Camera3D, aspect: Double) -> simd_double4x4 {
        // Worked out from the camera's own place, so a camera far from the center
        // paints as finely as one beside it.
        let vp = camera.measured(from: camera.eye).viewProjectionMatrix(aspect: aspect)
        func row(_ i: Int) -> SIMD4<Double> {
            SIMD4<Double>(Double(vp.columns.0[i]), Double(vp.columns.1[i]),
                          Double(vp.columns.2[i]), Double(vp.columns.3[i]))
        }
        // Clip space runs -1…1 with y up; the picture runs 0…1 with y down.
        // Both are taken before the divide, so the distance stays a factor.
        let x = row(0), y = row(1), w = row(3)
        return simd_double4x4(rows: [(x + w) * 0.5, (w - y) * 0.5, SIMD4<Double>(repeating: 0), w])
            * Drawer.translation3(-camera.eye)
    }

    /// A single-precision matrix in doubles, entry for entry.
    static func doubled(_ m: simd_float4x4) -> simd_double4x4 {
        func column(_ c: SIMD4<Float>) -> SIMD4<Double> {
            SIMD4<Double>(Double(c.x), Double(c.y), Double(c.z), Double(c.w))
        }
        return simd_double4x4(columns: (column(m.columns.0), column(m.columns.1),
                                        column(m.columns.2), column(m.columns.3)))
    }

    /// Paint the meshes drawn in `body` with `image` as `camera` saw it. A
    /// mesh's place in the picture is taken where it stands when the block
    /// opens: a transform made inside the block moves the mesh and leaves what
    /// it is painted with alone.
    func painted(with image: Image, from camera: Camera3D, _ body: () -> Void) {
        guard image.width > 0, image.height > 0 else { return body() }
        let saved = (currentPicturePaint, currentOccluding)
        currentPicturePaint = PicturePaint(
            image: image,
            toPicture: Drawer.pictureMatrix(of: camera,
                                            aspect: Double(image.width) / Double(image.height)),
            restModel: worldModel)
        currentOccluding = false
        pushState()
        body()
        popState()
        (currentPicturePaint, currentOccluding) = saved
    }

    /// Paint the meshes drawn in `body` with `image` laid by each mesh's own
    /// texture coordinates: unlit, outside the lit scene, and with nothing
    /// drawn (not even depth) where the image is clear.
    func painted(with image: Image, _ body: () -> Void) {
        guard image.width > 0, image.height > 0 else { return body() }
        let saved = (currentPicturePaint, currentOccluding)
        currentPicturePaint = PicturePaint(image: image, toPicture: nil,
                                           restModel: worldModel)
        currentOccluding = false
        pushState()
        body()
        popState()
        (currentPicturePaint, currentOccluding) = saved
    }

    /// Draw the meshes in `body` as depth alone: each hides what is drawn
    /// behind it afterwards and puts no color of its own on the canvas.
    func occluding(_ body: () -> Void) {
        let saved = (currentPicturePaint, currentOccluding)
        currentPicturePaint = nil
        currentOccluding = true
        pushState()
        body()
        popState()
        (currentPicturePaint, currentOccluding) = saved
    }

    /// The gates a mesh drawn outside the lit scene shares with `drawMesh`,
    /// which hands it over here before working out any material: `mesh` painted
    /// with the open block's picture, or drawn as depth alone.
    private func drawFlatMesh(_ mesh: Mesh) {
        if wireframeEnabled || currentMatcap != nil {
            noteOnce("a mesh inside painted { } or occluding { } draws as the block says; wireframe() and a matcap do not apply to it.")
        }
        let paint = currentOccluding ? nil : currentPicturePaint
        // Paint laid by the mesh's own texture coordinates needs a coordinate
        // for every vertex. A mesh with none has nowhere to take the paint.
        let ownCoordinates = paint != nil && paint?.toPicture == nil
        if ownCoordinates, mesh.uvs.count != mesh.positions.count {
            noteOnce("a mesh inside painted(with:) { } takes the image by its own texture coordinates; this one has none and was not drawn.")
            return
        }
        // A mesh that carries its own paint is taken as a sheet, whatever it says
        // of itself: that is what a mask or a label is, and where the paint is
        // clear a closed shape shows its inside.
        ensureFlatMeshBatch(picture: paint?.image, closed: !ownCoordinates && mesh.isClosed ?? true)
        let place = placement
        let nm = worldIsIdentity ? matrix_identity_float3x3 : modelMatrix.normalMatrix
        if !batches.isEmpty {
            let last = batches.count - 1
            batches[last].worldBounds = unionWorldBounds(batches[last].worldBounds,
                                                         place.bounds(of: mesh.bounds))
        }
        // The fill tints a painted mesh. It rides in the tangent's four half
        // floats, since the color's slot holds the place in the picture.
        let fill = meshSurfaceColor.simd4
        let tint = SIMD4<UInt16>(Float16(fill.x).bitPattern, Float16(fill.y).bitPattern,
                                 Float16(fill.z).bitPattern, Float16(fill.w).bitPattern)
        let moverStart = meshVertices.count
        let corners = bakedCorners(of: mesh)
        meshVertices.reserveCapacity(meshVertices.count + corners.count)
        for idx in corners {
            let i = Int(idx)
            let p = mesh.positions[i]
            let n = i < mesh.normals.count ? mesh.normals[i] : Vector3.unitZ
            var v = OllinMeshVertex()
            // Roughness 1 and metalness 0 in the spare slots, the lit path's
            // reading of a plain surface, for a pass that reads them.
            v.position = place(p)
            let wn = nm.normal(SIMD3<Float>(Float(n.x), Float(n.y), Float(n.z)))
            v.normal = SIMD4<Float>(wn.x, wn.y, wn.z, 0)
            if let paint {
                if let toPicture = paint.toPicture {
                    // Where this point stood when the block opened, and from there
                    // its place in the picture, in doubles: the three numbers run
                    // straight across a triangle, and the fragment takes their ratio.
                    let rest = paint.restModel * SIMD4<Double>(p.x, p.y, p.z, 1)
                    let place = toPicture * rest
                    let down = paint.image.flipsVertically ? place.w - place.y : place.y
                    v.color = SIMD4<Float>(Float(place.x), Float(down), 0, Float(place.w))
                } else {
                    // The mesh's own coordinate is the place in the picture.
                    let uv = mesh.uvs[i]
                    v.color = SIMD4<Float>(Float(uv.x), Float(paint.image.flipsVertically ? 1 - uv.y : uv.y), 0, 1)
                }
                v.tangent = tint
            }
            meshVertices.append(v)
        }
        recordMoverRange(from: moverStart, wireframe: false, corners: corners)
    }

    /// Lay `image` on four points of space, its corners on the four and
    /// everything between where a flat sheet through them would carry it. The
    /// points go through the 3D transform like a mesh's.
    func drawImage(_ image: Image, topLeft: Vector3, topRight: Vector3,
                   bottomRight: Vector3, bottomLeft: Vector3) {
        if isRecordingBatch {
            noteBatchRecording("an image laid on points of space inside makeBatch { } is not recorded; draw it where the batch is drawn.")
            return
        }
        guard camera3D != nil else {
            noteOnce("drawImage(_:topLeft:topRight:bottomRight:bottomLeft:) lays an image on points of space and needs a camera; set one with camera(_:) first.")
            return
        }
        guard image.width > 0, image.height > 0, svgRecorder == nil, spatialRecorder == nil,
              combineStack.isEmpty else { return }
        // Where the sheet's two diagonals cross, measured along each. A sheet
        // seen at a slant maps its picture through that crossing: each corner
        // takes a weight from how the crossing divides its own diagonal, and
        // the picture's coordinates times those weights run straight across
        // the two triangles, where the coordinates alone would bend at the
        // diagonal between them.
        let corners = [topLeft, topRight, bottomRight, bottomLeft]
        let d1 = bottomRight - topLeft, d2 = bottomLeft - topRight
        let between = topRight - topLeft
        let normal = d1.cross(d2)
        let size = normal.lengthSquared
        guard size > 1e-30 else { return }      // the four along one line
        let t = between.cross(d2).dot(normal) / size      // along topLeft to bottomRight
        let s = between.cross(d1).dot(normal) / size      // along topRight to bottomLeft
        guard t > 1e-6, t < 1 - 1e-6, s > 1e-6, s < 1 - 1e-6 else {
            noteOnce("drawImage(_:topLeft:topRight:bottomRight:bottomLeft:) wants its four points in order around a sheet that does not fold; these cross over and nothing was drawn.")
            return
        }
        // Corner i sits (its share) of the way along its diagonal from the
        // crossing; its weight is the whole diagonal over the far share.
        let weights = [1 / (1 - t), 1 / (1 - s), 1 / t, 1 / s]
        // A live texture that keeps its rows from the bottom up (a shared frame)
        // is read the other way, as it is when it is drawn flat.
        let (top, bottom): (Double, Double) = image.flipsVertically ? (1, 0) : (0, 1)
        let uvs = [Vector2(0, top), Vector2(1, top), Vector2(1, bottom), Vector2(0, bottom)]

        currentTarget?.needsDepth = true
        ensureFlatMeshBatch(picture: image, closed: false)
        let place = placement
        var facing = modelMatrix * SIMD4<Float>(Float(normal.x), Float(normal.y), Float(normal.z), 0)
        let length = simd_length(SIMD3<Float>(facing.x, facing.y, facing.z))
        if length > 0 { facing /= length }
        let tintColor = (self.tintColor ?? .white).simd4
        let tint = SIMD4<UInt16>(Float16(tintColor.x).bitPattern, Float16(tintColor.y).bitPattern,
                                 Float16(tintColor.z).bitPattern, Float16(tintColor.w).bitPattern)
        var placed: [Vector3] = []
        for index in [0, 1, 2, 0, 2, 3] {
            let p = corners[index]
            var v = OllinMeshVertex()
            let wp = place(p)
            v.position = wp
            v.normal = SIMD4<Float>(-facing.x, -facing.y, -facing.z, 0)
            let q = weights[index]
            v.color = SIMD4<Float>(Float(uvs[index].x * q), Float(uvs[index].y * q), 0, Float(q))
            v.tangent = tint
            meshVertices.append(v)
            placed.append(Vector3(Double(wp.x), Double(wp.y), Double(wp.z)))
        }
        if !batches.isEmpty {
            var lo = placed[0], hi = placed[0]
            for p in placed {
                lo = Vector3(Swift.min(lo.x, p.x), Swift.min(lo.y, p.y), Swift.min(lo.z, p.z))
                hi = Vector3(Swift.max(hi.x, p.x), Swift.max(hi.y, p.y), Swift.max(hi.z, p.z))
            }
            let last = batches.count - 1
            batches[last].worldBounds = unionWorldBounds(batches[last].worldBounds,
                                                         Box3(min: lo, max: hi))
        }
    }

    /// Cast shadows from the scene's primary directional light this frame. Per-frame
    /// state like the lights — set it in `draw()`. The renderer renders a depth pass
    /// from that light and dims the light on meshes it can't reach. A no-op without a
    /// camera or a directional light. (`noShadows()` turns it back off.)
    func castShadows() { castsShadows = true }

    /// Stop casting shadows (the default). Per-frame state.
    func noShadows() { castsShadows = false }

    /// Add contact shadows this frame: a short screen-space ray marched from each mesh
    /// pixel toward the casting light through the scene's depth, darkening the fine
    /// contact where a shadow map's resolution and bias leave a gap (the seam under a
    /// resting object). Per-frame state like the lights; set it in `draw()` beside
    /// `castShadows()`, which it refines (a no-op without a caster or a camera).
    /// `length` is the ray's reach in world units; nil derives it from the scene scale.
    func contactShadows(length: Double? = nil) {
        contactShadowsEnabled = true
        contactShadowLength = length.map { max(0, $0) }
    }

    /// Stop adding contact shadows (the default). Per-frame state.
    func noContactShadows() {
        contactShadowsEnabled = false
        contactShadowLength = nil
    }

    /// Ray-trace reflections of the scene off its physically-based surfaces this frame.
    /// Per-frame state like the lights; set it in `draw()`. Every solid mesh reflects (the
    /// renderer reuses the shadow-caster acceleration structure, which already covers them all);
    /// a no-op without a ray-tracing device or an environment to fall back to on a miss.
    func rayTracedReflections(_ enabled: Bool = true) { rayTracedReflectionsEnabled = enabled }

    /// Show the scene *through* this frame's transmissive surfaces, on any Metal GPU.
    /// Per-frame state like the lights; set it in `draw()`. The renderer draws the frame
    /// a second time with every transmissive surface taken out, and the glass reads that
    /// layer where its own refracted view ray leaves the body. A no-op when nothing in
    /// the frame transmits, when there is no environment to transmit against, and
    /// wherever `rayTracedReflections` already traces the same view.
    func sceneThroughGlass(_ enabled: Bool = true) { sceneThroughGlassEnabled = enabled }

    /// Gather real-time global illumination this frame: bounce light between the scene's
    /// surfaces through a re-traced probe grid. Per-frame state like the lights; set it
    /// in `draw()`. `intensity` scales the bounce (1 = physical). A no-op without a
    /// ray-tracing device, a camera, or lights.
    func globalIllumination(_ enabled: Bool = true, intensity: Double = 1) {
        globalIlluminationEnabled = enabled
        giIntensity = max(0, intensity)
    }

    /// Stop gathering global illumination (the default). Per-frame state.
    func noGlobalIllumination() { globalIlluminationEnabled = false }

    /// Render caustics this frame: the light patterns a transmissive glass or a
    /// polished metal focuses onto the rough surfaces around it, photon-traced from
    /// the caster light (the shadow system's caster priority: directional, then
    /// spot, then point) and splatted where they land. `intensity` scales the
    /// brightness (1 = physical); `dispersion` splits refracted paths by
    /// wavelength (0 = none, 1 = full rainbow). Per-frame state like the lights;
    /// set it in `draw()`. A no-op without a ray-tracing device, a camera, or a
    /// light, and inert while no material transmits or mirrors.
    func caustics(intensity: Double = 1, dispersion: Double = 0) {
        causticsEnabled = true
        causticsIntensity = max(0, intensity)
        causticsDispersion = max(0, min(1, dispersion))
    }

    /// Stop rendering caustics (the default). Per-frame state.
    func noCaustics() { causticsEnabled = false }

    /// Temporally anti-alias the 3D scene this frame: jitter the projection
    /// sub-pixel and accumulate across frames (live), or average N deterministic
    /// jittered renders within the frame (export). Per-frame state like the lights;
    /// set it in `draw()`. A no-op without an active 3D camera.
    func temporalAntialiasing(_ enabled: Bool = true) { temporalAAEnabled = enabled }

    /// Stop temporally anti-aliasing (the default). Per-frame state.
    func noTemporalAntialiasing() { temporalAAEnabled = false }

    /// Widen the shading roughness of the lit meshes by the spread of shading normals
    /// each pixel covers, so a highlight too small for one sample stops flickering as
    /// the surface moves. `strength` scales the widening (1 = the published pixel
    /// filter). Per-frame state like the lights; set it in `draw()`. Physically-based
    /// surfaces only, and inert on everything else.
    func specularAntialiasing(_ enabled: Bool = true, strength: Double = 1) {
        specularAAStrength = enabled ? max(0, strength) : 0
    }

    /// Stop widening the roughness (the default). Per-frame state.
    func noSpecularAntialiasing() { specularAAStrength = 0 }

    /// Temporally upscale the 3D scene this frame: live, the whole canvas renders
    /// at a reduced resolution and is reconstructed full-size from the jittered
    /// history, buying performance headroom on a heavy scene. `quality` picks the
    /// render fraction (`.performance` half-size, `.default` two-thirds,
    /// `.detail` three-quarters), clamped to what the GPU supports. Per-frame
    /// state like the lights; set it in `draw()`. A no-op without an active 3D
    /// camera or on a GPU without temporal-scaling support; the headless/export
    /// path renders full-resolution with the temporal-AA supersample instead.
    func temporalUpscaling(_ quality: RenderQuality = .default) {
        temporalUpscalingEnabled = true
        temporalUpscalingQuality = quality
    }

    /// Stop temporally upscaling (the default). Per-frame state.
    func noTemporalUpscaling() { temporalUpscalingEnabled = false }

    /// Show a made frame between the drawn ones: live, the sketch draws on every
    /// other refresh and the platform interpolator builds the frame between the
    /// two it drew. Per-frame state like the lights; set it in `draw()`. A no-op
    /// without an active 3D camera that has a field of view, on a GPU without
    /// frame-interpolation support, while a take is playing or recording, on the
    /// accumulation surface, and on the headless/export path, which always writes
    /// the frames the sketch drew.
    func frameInterpolation() { frameInterpolationEnabled = true }

    /// Stop showing made frames (the default). Per-frame state.
    func noFrameInterpolation() { frameInterpolationEnabled = false }

    /// Motion-blur the 3D scene this frame: streak each pixel along its screen
    /// motion, camera motion read from the depth buffer and per-object motion from
    /// `withMotion` blocks. `shutter` is the fraction of a frame the virtual
    /// shutter stays open (0.5 = the film-standard 180-degree look). Per-frame
    /// state like the lights; set it in `draw()`. A no-op without an active 3D
    /// camera, and on the very first frame (nothing has moved yet).
    func motionBlur(shutter: Double = 0.5) {
        motionBlurEnabled = true
        motionBlurShutter = max(0, shutter)
    }

    /// Add the flare this lens makes of the frame's bright lights. Per-frame state
    /// like the lights; set it in `draw()`. A no-op without a perspective 3D camera
    /// or with no lights set.
    func lensFlare(_ flare: LensFlare = LensFlare()) { lensFlareSetting = flare }

    /// Stop flaring (the default). Per-frame state.
    func noLensFlare() { lensFlareSetting = nil }

    /// Stop motion-blurring (the default). Per-frame state.
    func noMotionBlur() { motionBlurEnabled = false }

    /// Blur the 3D frame by its own depth through the camera's lens this frame
    /// (`Camera3D.aperture`, `focusDistance`, `apertureBlades`), holding
    /// `focusRange` world units either side of the focus sharp and capping the
    /// blur at `maxBlur` canvas points. Per-frame state like the motion blur.
    func depthOfField(focusRange: Double = 0, maxBlur: Double = 48, quality: RenderQuality = .default) {
        depthOfFieldSetting = DepthOfFieldSetting(focusRange: max(0, focusRange),
                                                  maxBlur: max(0, maxBlur), quality: quality)
    }

    /// Stop the canvas depth of field (the default). Per-frame state.
    func noDepthOfField() { depthOfFieldSetting = nil }

    /// Set the global-illumination quality to a hardware-relative tier (the renderer picks
    /// the rays per probe for the GPU, and the headless convergence depth). Persistent
    /// (set once, in `setup()` or `draw()`).
    func globalIlluminationQuality(_ quality: RenderQuality) { giQualitySetting = quality }

    /// Set the caustics quality to a hardware-relative tier (the renderer picks the photon
    /// budget and emission-map size for the GPU). Persistent (set once, in `setup()` or
    /// `draw()`).
    func causticsQuality(_ quality: RenderQuality) { causticsQualitySetting = quality }

    /// Set the soft-shadow quality to a hardware-relative tier (the renderer picks the ray
    /// count for the GPU). Persistent (set once, in `setup()` or `draw()`).
    func shadowQuality(_ quality: RenderQuality) { shadowQualitySetting = .tier(quality) }

    func reflectionQuality(_ quality: RenderQuality) { reflectionQualitySetting = quality }

    /// Set how many surfaces a reflected ray may shade, clamped to 2…8. Persistent.
    func reflectionBounces(_ count: Int) {
        reflectionBouncesSetting = max(2, min(count, Int(OLLIN_MAX_REFLECTION_BOUNCES)))
    }

    /// Trace a rough surface's reflection as a lobe rather than a mirror ray. Persistent.
    func glossyReflections(_ enabled: Bool) { glossyReflectionsEnabled = enabled }

    /// Set the soft-shadow ray count to an exact value, clamped to 1…64 (hardware-independent).
    /// Persistent.
    func shadowSamples(_ count: Int) { shadowQualitySetting = .absolute(max(1, min(count, 64))) }

    /// Set how soft a cast shadow's penumbra is, 0…1 (clamped). 0 = a hard edge, 0.5 = the
    /// contact-hardening default, 1 = very soft. Persistent.
    func shadowSoftness(_ amount: Double) { shadowSoftnessAmount = min(1, max(0, amount)) }

    /// Set the raymarched-SDF (`drawSDF3D`) quality to a `RenderQuality` tier (the renderer
    /// resolves a march-step budget + internal render scale). Persistent.
    func raymarchQuality(_ quality: RenderQuality) { raymarchQualitySetting = .tier(quality) }

    /// Set the raymarched-SDF camera-march step count to an exact value, clamped to 16…512
    /// (full resolution). Persistent.
    func raymarchSteps(_ count: Int) { raymarchQualitySetting = .absolute(max(16, min(count, 512))) }

    /// Set the raymarched-SDF resolution budget to an exact fraction (0.1…1.0), the custom
    /// alternative to the `raymarchQuality` tiers' 1.0/0.5/0.25 (coverage-adaptive like them:
    /// the fraction applies at full screen coverage, a smaller field traces denser). Persistent.
    func raymarchResolution(_ fraction: Double) { raymarchQualitySetting = .resolution(min(1.0, max(0.1, fraction))) }

    /// Wrap this frame's 3D scene in fog. Per-frame state like the lights; set it in
    /// `draw()`. Every 3D surface fades toward the fog color with distance (and, with a
    /// height falloff, with depth below the fog's thinning), and the air itself washes
    /// over the backdrop. (`noFog()` turns it back off.)
    func fog(_ color: Color, density: Double, heightFalloff: Double) {
        fogColor = color
        fogDensity = max(0, density)
        fogHeightFalloff = max(0, heightFalloff)
        fogValue = nil
        aerialActive = false
    }

    /// Wrap this frame's 3D scene in a `Fog` value: the veil and the pooling
    /// are measured against the camera's target distance and turned into the
    /// world-unit density and falloff when the frame's lighting is packed.
    func fog(_ fog: Fog) {
        fogColor = fog.color
        fogDensity = 0
        fogHeightFalloff = 0
        fogValue = fog
        aerialActive = false
    }

    /// Clear the fog (the default). Per-frame state.
    func noFog() {
        fogColor = nil
        fogDensity = 0
        fogHeightFalloff = 0
        fogValue = nil
    }

    /// Wrap this frame's 3D scene in aerial perspective: the fog integral split by
    /// wavelength, so a far surface warms as the short wavelengths scatter out of its
    /// light while the air in front of it adds the sun's light scattered toward the
    /// eye (blue side-on, whiter and brighter looking sunward). Replaces `fog`; the
    /// two are exclusive and the last call wins. Per-frame state like the lights.
    func aerialPerspective(density: Double?, haziness: Double, heightFalloff: Double,
                           sun: Vector3?) {
        aerialActive = true
        fogColor = nil
        aerialDensity = density.map { max(0, $0) }
        aerialHaziness = min(1, max(0, haziness))
        fogHeightFalloff = max(0, heightFalloff)
        aerialSun = sun
    }

    /// Turn aerial perspective back off (the default). Per-frame state.
    func noAerialPerspective() { aerialActive = false }

    /// Make this frame's directional and spot lights visible in the air: a per-pixel march
    /// accumulates the light scattered toward the eye, so cones, cookies, IES profiles, and
    /// cast shadows become beams and shafts. Per-frame state like the lights. Works with or
    /// without `fog` (alone, the air stays clear and only the beams appear).
    func volumetricLight(_ amount: Double, anisotropy: Double) {
        volumetricAmount = max(0, amount)
        volumetricAnisotropy = min(0.99, max(-0.99, anisotropy))
    }

    /// Turn the volumetric march back off (the default). Per-frame state.
    func noVolumetricLight() { volumetricAmount = 0 }

    /// Set the volumetric march's quality to a tier (the renderer resolves the step budget;
    /// exports resolve `.default` up to `.detail`). Persistent like `shadowQuality`.
    func volumetricQuality(_ quality: RenderQuality) { volumetricQualitySetting = .tier(quality) }

    /// Set the volumetric march's step count to an exact value, clamped to 8…128
    /// (hardware-independent). Persistent.
    func volumetricSteps(_ count: Int) { volumetricQualitySetting = .absolute(max(8, min(count, 128))) }

    /// The molecular (Rayleigh) extinction's RGB ratios, normalized to the green
    /// channel: the 1/wavelength^4 law at the measured sea-level coefficients
    /// (5.802, 13.558, 33.1) e-6 per meter, so blue extincts ~2.4x green and red
    /// ~0.43x. Normalizing to green keeps `density` meaning what fog's does: the
    /// (green) optical depth per world unit. The shader mirrors these by hand
    /// (`OLLIN_AERIAL_RAYLEIGH`); keep the two in step.
    static let aerialRayleighRatios = SIMD3<Double>(0.428, 1.0, 2.442)
    /// The aerosol phase's forward anisotropy (the standard atmospheric value): the
    /// bright halo leaning into the sun. Fixed rather than a parameter; `haziness` decides
    /// how much of the extinction that lobe owns.
    static let aerialMieAnisotropy = 0.76

    /// The world direction toward the sun the aerial in-scatter uses: the sketch's
    /// explicit override, else the `.sky` environment's sun carried through its
    /// rotation (the skybox samples the environment at R_y(rotation) times the view
    /// ray, so content sits at R_y(-rotation) in the world), else the first
    /// directional light (whose `direction` is the light's travel, so the sun is its
    /// negation), else a default 35-degree elevation facing +z.
    private func resolvedAerialSun() -> Vector3 {
        if let s = aerialSun, s.length > 1e-6 { return s.normalized }
        if let env = environment, case .sky(_, let elevation, _) = env.source {
            let ce = cos(elevation)
            return Vector3(-sin(env.rotation) * ce, sin(elevation), cos(env.rotation) * ce)
        }
        if let d = activeLights.first(where: { $0.kind == .directional }),
           d.direction.length > 1e-6 {
            return (-d.direction).normalized
        }
        let e = 35.0 * .pi / 180
        return Vector3(0, sin(e), cos(e))
    }

    /// The sun radiance feeding the aerial in-scatter: white dimmed by the molecular
    /// extinction along the slant path down through the atmosphere (airmass roughly
    /// 1/sin(elevation)), so a low sun feeds the haze warm light and a sunset run
    /// reddens the whole aerial term, times a gain calibrated so a far surface under
    /// the defaults settles near the procedural sky's own horizon tone.
    static func aerialSunRadiance(elevationSine: Double) -> SIMD3<Float> {
        let airmass = 1.0 / max(elevationSine, 0.03)
        let depth = 0.12 * airmass
        let gain = 2.0
        let r = aerialRayleighRatios
        return SIMD3<Float>(Float(exp(-r.x * depth) * gain),
                            Float(exp(-r.y * depth) * gain),
                            Float(exp(-r.z * depth) * gain))
    }

    /// The light the aerial air gives at saturation, per channel, before the phase: the
    /// packed `aerialLight`, which the shader multiplies by the phase mix (the molecular
    /// and aerosol lobes, each weighed by its share of the extinction).
    ///
    /// Under a procedural `.sky` the far air is the sky's own horizon: the packed light
    /// is the horizon's radiance averaged over every compass direction, over the phase
    /// mix averaged the same way, so the veil a far wall takes averages to the horizon
    /// the backdrop draws behind it, at the backdrop's exposure and intensity (the haze's
    /// own halo still leans it toward the sun). Without a sky the air follows the scene's
    /// sun: the first directional light's linear color and intensity times the fixed
    /// sunlight `aerialSunRadiance` gives, so doubling that light doubles the veil. With
    /// no directional light at all, that fixed sunlight alone.
    func aerialAirLight(toward sun: Vector3) -> SIMD3<Float> {
        if let env = environment, let sky = skySun() {
            let exposure = Double(sky.exposure(sunLit: skySunLit, coverage: env.clouds?.coverage))
            let mix = Drawer.aerialPhaseMean(haziness: aerialHaziness, sunHeight: sun.y)
            let light = sky.horizon * (exposure * env.intensity) / mix
            return SIMD3<Float>(Float(light.x), Float(light.y), Float(light.z))
        }
        let base = Drawer.aerialSunRadiance(elevationSine: sun.y)
        guard let key = activeLights.first(where: { $0.kind == .directional }) else { return base }
        let k = key.intensity
        return base * SIMD3<Float>(Float(Color.srgbToLinear(key.color.red) * k),
                                   Float(Color.srgbToLinear(key.color.green) * k),
                                   Float(Color.srgbToLinear(key.color.blue) * k))
    }

    /// The aerial phase mix, per channel, averaged over the horizon's compass directions
    /// for a sun at height sine `sunHeight`: the shader's `ollin_aerial_split` weights
    /// (the molecular phase 3/4 (1 + c^2) and the aerosol's Henyey-Greenstein lobe, each
    /// by its share of the extinction), so dividing a radiance by it leaves the light whose
    /// veil averages to that radiance along the horizon.
    static func aerialPhaseMean(haziness: Double, sunHeight: Double) -> SIMD3<Double> {
        let haze = min(1, max(0, haziness))
        let g = aerialMieAnisotropy
        let sy = min(1, max(-1, sunHeight))
        let sz = (1 - sy * sy).squareRoot()
        let r = aerialRayleighRatios
        let n = 64
        var sum = SIMD3<Double>.zero
        for i in 0..<n {
            let azimuth = (Double(i) + 0.5) / Double(n) * 2 * Double.pi
            let c = sin(azimuth) * sz              // the horizon ray against the sun
            let phaseR = 0.75 * (1 + c * c)
            let denom = 1 + g * g - 2 * g * c
            let phaseM = (1 - g * g) / (denom * max(denom, 1e-6).squareRoot())
            let betaR = r * (1 - haze)
            sum += (betaR * phaseR + SIMD3<Double>(repeating: haze * phaseM)) / (betaR + haze)
        }
        return sum / Double(n)
    }

    /// Pack this frame's effective lighting into the GPU uniform. The mode decides
    /// the source: `.off` shades nothing (flat unlit, `enabled == 0`), `.auto` uses
    /// the default rig (the out-of-box shaded look), `.custom` uses the sketch's own
    /// lights and ambient.
    func makeLighting() -> OllinLighting { makeLighting(set: 0) }

    /// The frame origin's height as a fog's shader takes it: inside the exponent,
    /// `falloff` times the height, so the density at height 0 the sketch named is
    /// never multiplied down to nothing by a high origin (`fogParams2.w`).
    private func fogLift(falloff: Double) -> Float {
        guard worldOrigin.y != 0, falloff > 1e-5 else { return 0 }
        return Float(falloff * worldOrigin.y)
    }

    /// How far the light in the air is marched behind everything drawn, for a
    /// perspective with no far plane: as far as a camera whose far plane stood where
    /// its depth counts to (`Camera3D.measuredFar`). 0 = to the far plane, which is
    /// what every other camera has.
    private var airReach: Float {
        guard let camera = camera3D, camera.hasNoFarPlane, !camera.isFlat else { return 0 }
        return Float(camera.measuredFar - camera.near)
    }

    /// The same for one light set (0 = the frame's own): the lamps, the ambient, and
    /// the mode come from that set, while everything that belongs to the *frame*
    /// rather than to a set (the camera, the atmosphere, the environment, the
    /// reflection and specular-filter constants) reads the same values whichever
    /// set asks. A frame with no scoped set calls this for set 0 alone and packs
    /// exactly the bytes it always did.
    func makeLighting(set: Int) -> OllinLighting {
        let state = lightState(forSet: set)
        var u = OllinLighting()
        u.shadowLight = -1   // no shadows unless a caster is found below
        u.worldOrigin = originOnGPU
        if let eye = camera3D?.eye {
            u.cameraPosition = SIMD4<Float>(Float(eye.x), Float(eye.y), Float(eye.z), tracedPixelCone)
        }
        // Geometric specular anti-aliasing: the sketch's strength becomes the variance of
        // the pixel filter in image space, 0.25 at strength 1 for the published standard
        // deviation of half a pixel. 0 is the gate the fragments read, so a frame that
        // never asked for it shades exactly as before.
        u.specularFilter = Float(0.25 * specularAAStrength)
        // Atmosphere: the fog/volumetric constants gate every carrier's fog branch
        // (w = 0 leaves it untaken, byte-identical). Packed ahead of the `.off` early
        // return below on purpose: fog is a property of the air, so an unlit
        // (`noLights()`) scene still fogs; only the shaft march needs the lights.
        if aerialActive {
            // Aerial perspective uses the same slots under mode 2 (every fog gate
            // checks w > 0, so the carriers stay armed and pick the model with one
            // compare), plus the sun and the wavelength split in the two tail fields.
            // A nil density derives from the camera framing (the contact-shadow
            // default's rule), so a bare call reads alike at any scene scale.
            let radius = camera3D.map { max(($0.eye - $0.target).length, 1e-4) } ?? 1000
            let density = aerialDensity ?? 0.35 / radius
            let sun = resolvedAerialSun()
            u.fogColor = SIMD4<Float>(0, 0, 0, 2)
            u.fogParams = SIMD4<Float>(Float(density), Float(fogHeightFalloff),
                                       Float(volumetricAmount), Float(volumetricAnisotropy))
            u.fogParams2 = SIMD4<Float>(0, airReach, 0, fogLift(falloff: fogHeightFalloff))
            u.aerialSun = SIMD4<Float>(Float(sun.x), Float(sun.y), Float(sun.z),
                                       Float(Drawer.aerialMieAnisotropy))
            let tint = aerialAirLight(toward: sun)
            u.aerialLight = SIMD4<Float>(tint.x, tint.y, tint.z, Float(aerialHaziness))
        } else if fogColor != nil || volumetricAmount > 0 {
            let c = fogColor ?? .black
            u.fogColor = SIMD4<Float>(Float(Color.srgbToLinear(c.red)),
                                      Float(Color.srgbToLinear(c.green)),
                                      Float(Color.srgbToLinear(c.blue)), 1)
            // A `Fog` value is measured against the camera: its veil and pooling
            // become the world-unit density and falloff at the framing in force,
            // the same distance the aerial default derives from.
            var density = fogDensity, falloff = fogHeightFalloff
            if let fogValue {
                let radius = camera3D.map { max(($0.eye - $0.target).length, 1e-4) } ?? 1000
                density = fogValue.density(at: radius)
                falloff = fogValue.heightFalloff(at: radius)
            }
            u.fogParams = SIMD4<Float>(Float(density), Float(falloff),
                                       Float(volumetricAmount), Float(volumetricAnisotropy))
            // x (the march's step budget) stays 0 here: the renderer owns the
            // quality-to-budget mapping and fills it at encode time. y ends the air
            // backdrop's march where a camera has no far plane to end it.
            u.fogParams2 = SIMD4<Float>(0, airReach, 0, fogLift(falloff: falloff))
        }
        let ambient: Color
        switch state.mode {
        case .off:
            u.enabled = 0
            return u   // flat, unlit; lights/ambient/shadows unused
        case .auto:
            // An environment lights the scene through IBL, so it stands in for the
            // auto rig: no default lights, no flat ambient (the irradiance map is the
            // ambient). A sketch that wants both adds its own lights (→ `.custom`).
            ambient = environment != nil ? .black : Drawer.defaultAmbient
        case .custom:
            ambient = state.ambient ?? .black
        }
        let activeLights = self.activeLights(in: state)
        u.enabled = 1
        // The reflection chain's length. Packed always (the shader reads it only past the
        // shipped pair, and only with `rtReflections` on), so it needs no renderer gate.
        u.rtReflectionBounces = Int32(reflectionBouncesSetting)
        // The glossy lobe's roughness ceiling. Packed always and inert until the renderer
        // turns the deferred reflection on (the trace and the fragment both read it inside
        // that branch), so it needs no gate of its own.
        u.rtReflectionGloss = glossyReflectionsEnabled ? Drawer.glossyReflectionCeiling : 0
        // Ray-traced reflections' self-hit ray-origin offset, sized to the scene (the
        // eye→target distance, the scene-scale proxy the shadow framing also uses). The
        // renderer sets `rtReflections` itself (it owns the hardware check); this is inert
        // until then, so it's harmless to always pack.
        if let camera = camera3D {
            let radius = Drawer.framingScale(of: camera)
            u.rtReflectionBias = radius * 0.0015
            // The same framing proxy sizes the sparkle finish's flake cells, so the
            // default flake size reads alike at any scene scale.
            u.sceneScale = radius
        }
        u.ambient = SIMD4<Float>(Float(Color.srgbToLinear(ambient.red)),
                                 Float(Color.srgbToLinear(ambient.green)),
                                 Float(Color.srgbToLinear(ambient.blue)), 0)
        let packed = packedLights(in: state)
        let count = min(packed.count, Int(OLLIN_MAX_LIGHTS))
        u.lightCount = Int32(count)
        // A C fixed-size array imports as a homogeneous tuple; fill it through a
        // typed pointer rather than naming each element.
        withUnsafeMutablePointer(to: &u.lights) { tuplePtr in
            tuplePtr.withMemoryRebound(to: OllinLight.self, capacity: Int(OLLIN_MAX_LIGHTS)) { buf in
                for i in 0..<count { buf[i] = packed[i] }
            }
        }
        // The wavelength taps the hologram finish sums over, cooked once from the
        // tables behind Spectrum: the same tuple fill, read by a fragment only
        // while a batch's grating strength is above zero.
        let spectral = SpectralTaps.lightingTable
        withUnsafeMutablePointer(to: &u.spectralTaps) { tuplePtr in
            tuplePtr.withMemoryRebound(to: SIMD4<Float>.self, capacity: Int(OLLIN_SPECTRAL_TAPS)) { buf in
                for i in 0..<min(spectral.taps.count, Int(OLLIN_SPECTRAL_TAPS)) { buf[i] = spectral.taps[i] }
            }
        }
        withUnsafeMutablePointer(to: &u.spectralToRGB) { tuplePtr in
            tuplePtr.withMemoryRebound(to: SIMD4<Float>.self, capacity: 3) { buf in
                for i in 0..<min(spectral.rows.count, 3) { buf[i] = spectral.rows[i] }
            }
        }
        // `sceneLightCount` (the tiled path's gate) and the grid beside it stay 0
        // here: the renderer fills them in for the passes that actually bind the
        // grid, since the tiles are the render target's rather than the canvas's and
        // only the renderer knows that size. Every other pass therefore reads the
        // inline `lights` array, which is what it always read.

        // Shadow casters. A frame casts from a small ordered list of lights, so a key
        // light and a spot both throw a shadow. Slot 0 is the
        // *primary* caster: it keeps the priority the single caster had (a directional,
        // else a spot, else a point, else a rect/disk panel), the single-caster fields
        // below mirror it, and every dependent system still follows it alone (fog and
        // volumetric shafts, subsurface transmittance, contact shadows, the marched-field
        // cast, caustics, the traced export). The rest fill slots 1 upward in the order
        // the sketch set them, and only the lit mesh path dims by them.
        //
        // Each 2D caster renders into its own layer of the shadow-map array, and **the
        // layer index is the slot index**, so slot 0 owns layer 0 whatever kind it is and
        // a helper that reads the primary caster can name layer 0 as a constant. A tube
        // emits radially with no facing axis to render a map from, so it never casts. A
        // point light casts from any slot: the renderer hands each point caster its own
        // cube of the cube-map array, or traces every one of them against the frame's one
        // acceleration structure.
        // Casting belongs to the frame's own set. A caster is a depth pass over the
        // whole scene into its own layer of one map array, a cube of one cube array,
        // and a far-plane the renderer measures and files under the caster's index in
        // *its* light list, all three keyed by a light's position in the set that
        // holds it. A scoped set therefore lights its meshes and throws nothing, and
        // leaves the list empty rather than naming a slot whose map was rendered from
        // another set's lamp. What it does still receive: an unlit set needs no
        // shadow at all, and a lit one reads the frame's ambient and its own lamps.
        if castsShadows, set == 0, let camera = shadowFitCamera ?? camera3D {
            // A lamp that follows the camera hangs somewhere else in a view through
            // another camera, and no map was rendered from there: in a layer's own
            // view it lights and casts nothing. It keeps its slot (a slot is a
            // layer of the map array) with no strength.
            let followers: Set<Int> = shadowFitCamera == nil || state.mode != .custom ? []
                : Set(state.lights.indices.filter { state.lights[$0].frame == .camera })
            let target = camera.target.simd3
            // The eye→target distance (the orbit radius) is the scene-size proxy that
            // frames the box / fits the frustum, matching what the camera frames.
            let r = max(Float(simd_distance(camera.eye.simd3, target)), 1)
            // The directional/spot caster's penumbra radius in shadow-map texels (0 = the hard
            // legacy 3×3). Texel-space, so it's scene-scale-invariant: `shadowTexelWorld` already
            // scales with the scene, so the world penumbra (size · texelWorld) scales with it too,
            // and `castShadows()` "just works" at any scale with no per-scene tuning.
            let lightSizeTexels = shadowSoftnessAmount <= 0 ? Float(0) : Float(1 + shadowSoftnessAmount * 18)

            /// One light packed as a caster: the projection its map is rendered with and
            /// the constants the fragment samples that map by. Every field a kind leaves
            /// alone stays zero, which is the sentinel each consumer already reads.
            func packCaster(at index: Int) -> OllinShadowCaster {
                var c = OllinShadowCaster()
                c.lightIndex = Int32(index)
                c.strength = 1
                let light = activeLights[index]
                switch light.kind {
                case .directional:
                    // Look from above the target along the light's travel direction, an
                    // orthographic box sized to the scene.
                    let dirToLight = simd_normalize((light.direction * -1).normalized.simd3)
                    let d = 2 * r
                    let eye = target + dirToLight * d
                    // Pick an up vector not parallel to the light direction.
                    let up: SIMD3<Float> = abs(dirToLight.y) > 0.99 ? SIMD3<Float>(0, 0, 1) : SIMD3<Float>(0, 1, 0)
                    let view = Camera3D.lookAt(eye: eye, center: target, up: up)
                    let proj = Camera3D.orthographic(height: 2 * r, aspect: 1,
                                                     near: max(0.01, d - 1.5 * r), far: d + 1.5 * r)
                    c.lightViewProjection = proj * view
                    c.texelWorld = (2 * r) / Float(Drawer.shadowMapResolution)
                    // PCSS (`kind` 0): the penumbra radius in texels, and `depthB` = 0, the
                    // sentinel for an orthographic map (the shader uses plain depth
                    // separation, no perspective linearization).
                    c.depthA = lightSizeTexels
                    c.depthB = 0
                    // Depth→world-distance constants for the transmittance thickness read:
                    // an orthographic map's depth is already linear, so the shader only
                    // needs the projection's own scale to speak world units (z = 0 flags
                    // the orthographic form).
                    c.linearize = SIMD4<Float>(proj.columns.2.z, proj.columns.3.z, 0, 0)
                case .spot:
                    // A perspective frustum from the light's position, aimed down its cone
                    // axis, the vertical field of view set to the full cone angle (a small
                    // margin so the soft penumbra edge isn't clipped).
                    let eye = light.position.simd3
                    let axis = simd_normalize(light.direction.normalized.simd3)
                    let dist = max(simd_distance(eye, target), 1)
                    let center = eye + axis * dist
                    let up: SIMD3<Float> = abs(axis.y) > 0.99 ? SIMD3<Float>(0, 0, 1) : SIMD3<Float>(0, 1, 0)
                    let view = Camera3D.lookAt(eye: eye, center: center, up: up)
                    let fovY = Float(min(light.coneAngle * 1.05, Double.pi - 0.05))
                    let proj = Camera3D.perspective(fovY: fovY, aspect: 1,
                                                    near: max(0.1, dist - 1.5 * r), far: dist + 1.5 * r)
                    c.lightViewProjection = proj * view
                    // A perspective texel grows with depth; size the normal-offset bias from
                    // the frustum at the scene center (where the receivers mostly sit).
                    c.texelWorld = (2 * tan(fovY * 0.5) * dist) / Float(Drawer.shadowMapResolution)
                    // PCSS (`kind` 0): the penumbra radius in texels. `depthB` carries the
                    // projection's [2][2] term (column 2, z in column-major simd), which is
                    // all the shader needs to linearize the perspective depth for the
                    // penumbra ratio (the [3][2] term cancels). It's negative, which also
                    // flags the spot path.
                    c.depthA = lightSizeTexels
                    c.depthB = proj.columns.2.z
                    // Both projection constants, for the transmittance thickness read: an
                    // absolute world distance (unlike the penumbra ratio) needs [3][2] too
                    // (z = 1 flags the perspective form).
                    c.linearize = SIMD4<Float>(proj.columns.2.z, proj.columns.3.z, 1, 0)
                case .point:
                    // An omnidirectional caster. The renderer renders the scene into a
                    // six-face cube from the light, each face storing the nearest occluder's
                    // *linear distance to the light* normalized by the far plane. So all we
                    // carry is that far plane (to denormalize the sampled distance): the
                    // light position comes from the light entry. The far plane reaches past
                    // the scene from the light.
                    let dist = max(Float(simd_distance(light.position.simd3, target)), 1)
                    // The light's distance to the center of the drawn geometry (the camera's
                    // target only while the frame holds no mesh): what the shadow's texel
                    // size and its traced softness are measured against, so neither changes
                    // with where the camera aims. The far plane keeps the camera's framing,
                    // since it has to reach past what the camera frames.
                    let anchor = meshBoundsCenter ?? target
                    let sceneDist = max(simd_distance(light.position.simd3, anchor), 1)
                    c.kind = 1
                    c.depthA = dist + 1.5 * r      // far plane (linear-distance normalizer)
                    // A 90° cube face spans 2·d wide at distance d, so a texel there is
                    // 2·d/resolution, the world-space unit for the bias and PCF spread (the
                    // cube path takes it as a floor under each receiver's own figure; the
                    // traced path offsets its ray origin by it).
                    c.texelWorld = (2 * sceneDist) / Float(Drawer.pointShadowMapResolution)
                    // On a ray-tracing device the renderer traces this caster instead of
                    // sampling the cube (it bumps `kind` to 2); `depthB` then carries the
                    // area-light radius that softens the traced shadow into a
                    // contact-hardening penumbra. The cube path ignores it, so it's harmless
                    // to always pack. Driven by the same `shadowSoftness` parameter as the 2D
                    // casters (one control for every kind), and scaled by the light's distance
                    // to the scene, so the penumbra belongs to the light and the scene:
                    // measured from the camera's target, it changed with where the camera
                    // aimed (192 levels between two aims along one sight line, 92 of them
                    // from the texel size the ray origin is offset by) and breathed through
                    // a camera move.
                    c.depthB = sceneDist * 0.06 * Float(shadowSoftnessAmount)
                    // `samples` (rays/pixel) is resolved by the renderer from the GPU's
                    // capability + the sketch's quality tier; left 0 here (it has no device).
                case .rectangle, .disk:
                    // Rect/disk area caster: a spot-style perspective map rendered from the
                    // panel's center, aimed at the scene (the camera target, the same framing
                    // proxy the directional box uses; a panel lights its whole front
                    // hemisphere, so unlike a spot it has no cone to aim by), its PCSS
                    // penumbra sized by the panel's *real extent* rather than the parameter-only
                    // size, so a bigger softbox casts a proportionally softer shadow. The map
                    // is a from-the-center approximation of the panel; on a ray-tracing
                    // device the renderer traces visibility to the panel's actual surface
                    // instead (which also captures a rect's anisotropic penumbra). Receivers
                    // outside the fitted frustum shade lit, the same envelope as the other 2D
                    // casters.
                    let eye = light.position.simd3
                    let toTarget = target - eye
                    let span = simd_length(toTarget)
                    let dist = max(span, 1)
                    // A panel sitting on the target aims along its own facing normal instead.
                    let axis = span > 1e-5 ? toTarget / span
                                           : simd_normalize(light.direction.normalized.simd3)
                    let up: SIMD3<Float> = abs(axis.y) > 0.99 ? SIMD3<Float>(0, 0, 1) : SIMD3<Float>(0, 1, 0)
                    let view = Camera3D.lookAt(eye: eye, center: eye + axis * dist, up: up)
                    // Cover the scene sphere around the target (a margin past the framing
                    // radius), clamped like the spot frustum; a panel inside the scene clamps
                    // wide and loses depth precision (the documented envelope).
                    let fovY = Float(min(Double(2 * atan(1.2 * r / dist)), Double.pi - 0.05))
                    let proj = Camera3D.perspective(fovY: fovY, aspect: 1,
                                                    near: max(0.1, dist - 1.5 * r), far: dist + 1.5 * r)
                    c.lightViewProjection = proj * view
                    c.texelWorld = (2 * tan(fovY * 0.5) * dist) / Float(Drawer.shadowMapResolution)
                    // The PCSS penumbra radius is the panel's own half-extent (the disk's
                    // radius; a rect's geometric-mean half-extent, so a thin strip doesn't
                    // blur like a square of its long side) in map texels. `shadowSoftness`
                    // stays the one dial across every caster: 0 routes to the hard legacy
                    // 3×3, the 0.5 default is the physical extent exactly, 1 doubles it.
                    // The radius caps at 40 texels; past that the fixed tap budget spreads
                    // too thin and the penumbra dissolves into dither.
                    let halfExtent = light.kind == .disk
                        ? light.radius
                        : (light.width * light.height).squareRoot() / 2
                    let sizeTexels = Float(halfExtent) / c.texelWorld * Float(shadowSoftnessAmount * 2)
                    c.depthA = min(max(sizeTexels, 0), 40)
                    // The perspective linearization term for the PCSS ratio, like the spot.
                    // On a ray-tracing device the renderer overwrites this with the traced
                    // panel's sampling scale when it flips `kind` to 2.
                    c.depthB = proj.columns.2.z
                case .tube:
                    break   // never eligible: a tube has no facing axis to render a map from
                }
                if followers.contains(index) { c.strength = 0 }
                return c
            }

            // A tube never casts, and a light opts out with `castsShadow`.
            let eligible = (0..<count).filter {
                activeLights[$0].castsShadow && activeLights[$0].kind != .tube
            }
            var slots: [Int] = []
            if let primary = eligible.first(where: { activeLights[$0].kind == .directional })
                ?? eligible.first(where: { activeLights[$0].kind == .spot })
                ?? eligible.first(where: { activeLights[$0].kind == .point })
                ?? eligible.first(where: { activeLights[$0].kind == .rectangle || activeLights[$0].kind == .disk }) {
                slots.append(primary)
            }
            // A point light casts from any slot, beside a directional key or a spot: the
            // renderer gives each point caster its own cube of the cube-map array, or
            // traces every one of them against the frame's one acceleration structure.
            for i in eligible where !slots.contains(i) {
                if slots.count >= Int(OLLIN_MAX_SHADOW_CASTERS) { break }
                slots.append(i)
            }
            let built = slots.map(packCaster(at:))
            u.shadowCasterCount = Int32(built.count)
            // A C fixed-size array imports as a homogeneous tuple; fill it through a
            // typed pointer rather than naming each element.
            withUnsafeMutablePointer(to: &u.shadowCasters) { tuplePtr in
                tuplePtr.withMemoryRebound(to: OllinShadowCaster.self,
                                           capacity: Int(OLLIN_MAX_SHADOW_CASTERS)) { buf in
                    for (slot, c) in built.enumerated() { buf[slot] = c }
                }
            }
            // The single-caster fields mirror slot 0. Every dependent system reads the
            // list itself, so this mirror is only what keeps a one-caster frame
            // byte-identical to an unlisted one.
            if let primary = built.first {
                u.shadowLight = primary.lightIndex
                u.shadowKind = primary.kind
                u.shadowStrength = primary.strength
                u.lightViewProjection = primary.lightViewProjection
                u.shadowTexelWorld = primary.texelWorld
                u.shadowDepthA = primary.depthA
                u.shadowDepthB = primary.depthB
                u.shadowLinearize = primary.linearize
            }
            // Contact shadows refine whichever caster the frame resolved: pack the
            // screen-space ray's world length (the gate the mesh carriers and the
            // march pass read; the renderer zeroes it if the mask pass didn't run).
            // A nil length derives from the eye-to-target scene scale, so the
            // default seats objects at any scene size (the world-units-not-tuned-
            // constants rule).
            if contactShadowsEnabled && u.shadowLight >= 0 {
                u.contactShadow.x = Float(contactShadowLength ?? Double(r) * 0.025)
            }
        }
        return u
    }

    /// The frame's lights packed for the GPU, in the order the sketch set them and
    /// capped at `OLLIN_MAX_SCENE_LIGHTS`. One packing path: `makeLighting` takes the
    /// first `OLLIN_MAX_LIGHTS` of this for the inline array every shading path reads,
    /// and the renderer uploads the whole thing as the tiled path's device buffer, so
    /// the two can never disagree about what a light is. Assigning the profile and
    /// cookie layers here is what keeps the frame's texture arrays in step with it;
    /// the assignment only ever appends, so calling this twice in a frame is the same
    /// as calling it once.
    func packedLights() -> [OllinLight] { packedLights(in: baseLightState) }

    /// The same for one light set. The shaping layer indices are the *frame's*
    /// (`usedIESProfiles` / `usedLightCookies` are a union across the sets), so two
    /// sets' profiles share one baked texture array.
    func packedLights(in state: LightState) -> [OllinLight] {
        let active = activeLights(in: state)
        if active.count > Int(OLLIN_MAX_SCENE_LIGHTS) {
            noteOnce("a frame holds up to \(Int(OLLIN_MAX_SCENE_LIGHTS)) lights; the extras were skipped.")
        }
        let count = min(active.count, Int(OLLIN_MAX_SCENE_LIGHTS))
        var packed: [OllinLight] = []
        packed.reserveCapacity(count)
        for i in 0..<count {
            let light = active[i]
            // Light shaping uses two texture arrays; the packed layer index is the
            // profile/cookie's position in the frame's deduped list (the renderer
            // bakes the arrays from these).
            var profileLayer = -1, cookieLayer = -1
            if light.kind == .point || light.kind == .spot, let p = light.profile {
                if let found = usedIESProfiles.firstIndex(of: p) {
                    profileLayer = found
                } else {
                    usedIESProfiles.append(p)
                    profileLayer = usedIESProfiles.count - 1
                }
            }
            if light.kind == .spot, let c = light.cookie {
                if let found = usedLightCookies.firstIndex(of: c) {
                    cookieLayer = found
                } else {
                    usedLightCookies.append(c)
                    cookieLayer = usedLightCookies.count - 1
                }
            }
            packed.append(Drawer.packLight(light, profileLayer: profileLayer,
                                           cookieLayer: cookieLayer))
        }
        return packed
    }

    /// Convert a `Light` into its GPU form: linearized intensity-scaled color, the
    /// vectors a directional/point/spot light needs, and a spot's cone cosines.
    private static func packLight(_ light: Light, profileLayer: Int = -1,
                                  cookieLayer: Int = -1) -> OllinLight {
        var l = OllinLight()
        // Light shaping: the layer indices into the frame's IES/cookie texture
        // arrays (-1 = none; a zero-initialized struct would wrongly point at
        // layer 0) and the roll about the beam axis. The last lane carries the
        // light's own answer to "do you throw a shadow": the raster resolves that
        // on the CPU into `shadowCasters`, but the traced export sees only this
        // list, so without the flag every light there throws.
        l.shaping = SIMD4<Float>(Float(profileLayer), Float(cookieLayer),
                                 Float(light.roll), light.castsShadow ? 0 : 1)
        let i = light.intensity
        l.color = SIMD4<Float>(Float(Color.srgbToLinear(light.color.red) * i),
                               Float(Color.srgbToLinear(light.color.green) * i),
                               Float(Color.srgbToLinear(light.color.blue) * i), 0)
        // Specular tint: defaults to the diffuse color, so a single-color light shades
        // byte-identically; a distinct `specular` gives a separately-tinted highlight.
        let s = light.specular ?? light.color
        l.specular = SIMD4<Float>(Float(Color.srgbToLinear(s.red) * i),
                                  Float(Color.srgbToLinear(s.green) * i),
                                  Float(Color.srgbToLinear(s.blue) * i), 0)
        l.softness = Float(light.softness)   // 0 = hard Lambert (unchanged)
        // How far this light carries, stored in the position's free lane. 0 is the
        // unbounded model every light had before, and the shader's window returns
        // exactly 1 for it, so a light without a reach packs and shades identically.
        let reach = Float(max(0, light.reach ?? 0))
        switch light.kind {
        case .directional:
            l.kind = 0
            // Store the unit direction *to* the light (the negated travel direction).
            let d = (light.direction * -1).normalized
            l.direction = SIMD4<Float>(Float(d.x), Float(d.y), Float(d.z), 0)
        case .point:
            l.kind = 1
            l.position = SIMD4<Float>(Float(light.position.x), Float(light.position.y),
                                      Float(light.position.z), reach)
            // The fixture axis an IES profile aims along (straight down by
            // default) is stored in the otherwise-unused direction slot.
            let axis = light.direction.length > 0 ? light.direction.normalized
                                                  : Vector3(0, -1, 0)
            l.direction = SIMD4<Float>(Float(axis.x), Float(axis.y), Float(axis.z), 0)
        case .spot:
            l.kind = 2
            l.position = SIMD4<Float>(Float(light.position.x), Float(light.position.y),
                                      Float(light.position.z), reach)
            // The cone axis is the light's travel direction (source → lit surface).
            let axis = light.direction.normalized
            l.direction = SIMD4<Float>(Float(axis.x), Float(axis.y), Float(axis.z), 0)
            let half = max(0, light.coneAngle / 2)
            l.cosOuter = Float(cos(half))
            // Penumbra narrows the full-bright inner cone toward the center.
            let inner = half * (1 - max(0, min(1, light.penumbra)))
            l.cosInner = Float(cos(inner))
        case .rectangle, .disk:
            // A flat panel: center + unit normal (the way it faces, like a spot's axis)
            // + an orthonormal tangent frame with the half-extents stored in the w slots.
            // The frame is right-handed (tangent × bitangent = the facing normal), which
            // the shader's corner winding depends on for its one-sided front test.
            l.kind = light.kind == .rectangle ? 3 : 4
            l.position = SIMD4<Float>(Float(light.position.x), Float(light.position.y),
                                      Float(light.position.z), reach)
            let n = simd_normalize(light.direction.normalized.simd3)
            var up = light.up.simd3
            // Degenerate up hint (zero, or parallel to the normal): fall back to an axis
            // that isn't, so a straight-down panel still gets a stable frame.
            if simd_length(up) < 1e-6 { up = SIMD3<Float>(0, 1, 0) }
            up = simd_normalize(up)
            if abs(simd_dot(up, n)) > 0.999 {
                up = abs(n.y) > 0.999 ? SIMD3<Float>(0, 0, 1) : SIMD3<Float>(0, 1, 0)
            }
            let t = simd_normalize(simd_cross(up, n))
            let b = simd_cross(n, t)
            let halfW = Float(light.kind == .rectangle ? light.width / 2 : light.radius)
            let halfH = Float(light.kind == .rectangle ? light.height / 2 : light.radius)
            l.direction = SIMD4<Float>(n.x, n.y, n.z, light.isTwoSided ? 1 : 0)
            l.axisA = SIMD4<Float>(t.x, t.y, t.z, halfW)
            l.axisB = SIMD4<Float>(b.x, b.y, b.z, halfH)
        case .tube:
            // A glowing cylinder: center + unit axis with the half-length in w, and the
            // tube radius in axisB.w. Emits radially, so there's no facing normal.
            l.kind = 5
            l.position = SIMD4<Float>(Float(light.position.x), Float(light.position.y),
                                      Float(light.position.z), reach)
            let axis = simd_normalize(light.direction.normalized.simd3)
            l.axisA = SIMD4<Float>(axis.x, axis.y, axis.z, Float(light.length / 2))
            l.axisB = SIMD4<Float>(0, 0, 0, Float(max(light.radius, 1e-4)))
        }
        return l
    }

    /// Record a 3D point cloud, drawn as camera-facing disc splats through the
    /// active camera. World-space points (they go through the camera, not the 2D
    /// transform stack). A no-op without a camera or when the cloud is empty.
    func drawPointCloud(_ cloud: PointCloud) {
        // A recording has no camera (it's per-frame state); the points record
        // world-space and the replay draws them through whatever camera is active
        // at drawBatch time, so the guard relaxes while recording.
        guard isRecordingBatch || camera3D != nil, !cloud.isEmpty else { return }
        // SVG export is 2D vector only; a splat cloud has no vector outline.
        if svgRecorder != nil { return }
        if let spatialRecorder { spatialRecorder.skip("a point cloud"); return }
        currentTarget?.needsDepth = true   // 3D in a target → that pass carries depth
        ensureBatch(.points3D)
        points.reserveCapacity(points.count + cloud.count)
        // The model matrix bakes into each point CPU-side (the 2D affine bakes the
        // same way into triangle vertices), so the splat shader stays untouched. When
        // no 3D transform is active this is the original world-space copy, byte for
        // byte. Splat sizes are world units, so a scaling transform grows them too.
        if isRecordingBatch, recordingAnchor == nil, let first = cloud.points.first {
            recordingAnchor = Drawer.anchor(near: worldIsIdentity ? first.position : worldModel.transforming(first.position))
        }
        let place = placement
        let sizeScale = worldIsIdentity ? 1 : Drawer.averageScale(modelMatrix)
        for p in cloud.points {
            var op = OllinPoint()
            op.position = place(p.position)
            op.color = p.color.simd4
            op.size = Float(p.size) * sizeScale
            points.append(op)
        }
    }

    /// Declare that the meshes drawn inside `body` move together as one thing, so
    /// temporal anti-aliasing can reproject their history exactly while they move.
    /// The drawer remembers each draw's model matrix under a call-site identity
    /// and, from the second frame on, records the range with the transform back
    /// to last frame's placement; the renderer's velocity pass turns that into
    /// per-pixel screen motion, which temporal AA reprojects by and motion blur
    /// streaks along. Purely additive: without `temporalAntialiasing()` or
    /// `motionBlur()` (or before a mover's second frame) nothing changes, and
    /// geometry outside any block keeps the camera-only reprojection it has today.
    func withMotion(source: String, _ body: () -> Void) {
        let occurrence = moverOccurrence[source, default: 0]
        moverOccurrence[source] = occurrence + 1
        moverStack.append(MoverContext(source: source, occurrence: occurrence))
        defer { moverStack.removeLast() }
        body()
    }

    /// Whether a `withMotion` block is open, so `drawMesh(_:previous:)` can join
    /// the block's identity rather than open one of its own.
    var hasOpenMotionBlock: Bool { !moverStack.isEmpty }

    /// Record a solid 3D mesh that **changed shape** since last frame, handing the
    /// mover recorder last frame's vertex positions (same count and order as
    /// `mesh.positions`), so the velocity pass carries each vertex back to its
    /// own previous place rather than the range back through one transform. A
    /// count that does not match notes once and draws the mesh as `drawMesh(_:)`
    /// does (transform-only motion when a block is open). Everything else is
    /// `drawMesh(_:)`: the same batches, the same shading, the same exporters.
    func drawMesh(_ mesh: Mesh, previous: [Vector3]) {
        guard previous.count == mesh.positions.count else {
            noteOnce("drawMesh(_:previous:) wants one previous position per vertex, in the same order (got \(previous.count) for \(mesh.positions.count) vertices); drawing the mesh with transform-only motion.")
            drawMesh(mesh)
            return
        }
        pendingPreviousPositions = previous
        defer { pendingPreviousPositions = nil }
        drawMesh(mesh)
    }

    /// The corners a mesh is baked by under the current 3D transform, three to a
    /// triangle. A transform that mirrors runs every triangle the other way
    /// round, which puts its faces back on the side its normals are on.
    private func bakedCorners(of mesh: Mesh) -> [UInt32] {
        !worldIsIdentity && modelMatrix.isMirrored ? mesh.wholeIndices.turnedOver : mesh.wholeIndices
    }

    /// The `drawMesh` tail hook: record the just-appended vertex range as a mover
    /// when a `withMotion` block is open. Main canvas only (temporal AA never runs
    /// on a render target) and never for a wireframe (the velocity pass rasterizes
    /// solid triangles, which would fill a wireframe's see-through interior).
    /// First sighting of a key records nothing: with no previous matrix there is
    /// no motion to state, and the resolve's fallback handles the frame. A draw
    /// that handed previous positions (`drawMesh(_:previous:)`) records on its
    /// first sighting too, since the sketch has said where the vertices were:
    /// they are expanded by the same `corners` as the vertices themselves
    /// and baked through last frame's model matrix when the key has one (a
    /// mover that also moved whole writes the sum of both motions), else through
    /// this frame's (a transform that held still).
    private func recordMoverRange(from start: Int, wireframe: Bool, corners: [UInt32]) {
        guard !moverStack.isEmpty, currentTarget == nil, !wireframe else { return }
        let count = meshVertices.count - start
        guard count > 0 else { return }
        let top = moverStack.count - 1
        let key = MoverKey(source: moverStack[top].source,
                           occurrence: moverStack[top].occurrence,
                           draw: moverStack[top].draws)
        moverStack[top].draws += 1
        let m = worldModel
        let previous = moverHistory[key]
        moverHistory[key] = (matrix: m, frame: moverFrame)
        let hasHistory = moverFrame > 0 && previous?.frame == moverFrame - 1
        if let previousPositions = pendingPreviousPositions {
            let place = Placement(world: hasHistory ? previous!.matrix : m, isIdentity: false,
                                  origin: worldOrigin)
            let previousStart = moverPreviousPositions.count
            moverPreviousPositions.reserveCapacity(previousStart + count)
            for idx in corners {
                moverPreviousPositions.append(place(previousPositions[Int(idx)]))
            }
            moverRanges.append(MoverRange(start: start, count: count,
                                          previousOfCurrent: matrix_identity_float4x4,
                                          previousStart: previousStart))
            return
        }
        guard hasHistory, let previous else { return }
        // World now -> world last frame. A degenerate (non-invertible) transform
        // yields non-finite velocities, which the resolve's sentinel test reads
        // as unwritten, so it degrades to the fallback rather than mis-drawing.
        let delta = previous.matrix.measured(from: worldOrigin)
            * simd_inverse(m.measured(from: worldOrigin))
        moverRanges.append(MoverRange(start: start, count: count,
                                      previousOfCurrent: simd_float4x4(delta)))
    }

    /// Record a solid 3D mesh, drawn through the active camera with depth testing.
    /// World-aware geometry (it goes through the camera and the 3D transform stack, not the
    /// 2D affine): the model matrix bakes into each position and its normal matrix
    /// into each normal CPU-side, so the shader only applies the camera. Triangle
    /// indices are expanded into the flat per-frame `meshVertices` list. The surface
    /// takes the current `fill` color: flat (unlit) with no lights set, Blinn-Phong
    /// shaded once a light is added. A no-op without a camera or when the mesh is empty.
    func drawMesh(_ mesh: Mesh) {
        // A retained mesh would silently drop out of the shadow and reflection
        // passes (they read the frame's mesh buffer), so meshes stay per-frame.
        if isRecordingBatch {
            noteBatchRecording("meshes inside makeBatch { } are not recorded (a retained mesh would cast no shadow); draw meshes where the batch is drawn.")
            return
        }
        guard camera3D != nil, !mesh.isEmpty else { return }
        // Inside a combine block, only the SDF-able primitives (which route through
        // `drawMeshPrimitive` and never reach here) merge; any other mesh is ignored.
        if !combineStack.isEmpty {
            if !warnedMeshInCombine {
                print("Ollin: a mesh inside a combine block is ignored unless it's an SDF-able primitive (drawSphere/drawBox/drawRoundedBox/drawCylinder/drawCone/drawTorus/drawCapsule/drawOctahedron); a 3D combine merges those analytic fields.")
                warnedMeshInCombine = true
            }
            return
        }
        // SVG export is 2D vector only; a shaded solid has no vector outline.
        if svgRecorder != nil { return }
        // A mesh inside a `painted` or `occluding` block stands outside the lit
        // scene and takes none of the material work below. A spatial export has
        // no camera picture to paint with and nothing to show for a mesh that
        // only hides: the first goes as a plain surface, the second not at all.
        if currentOccluding || currentPicturePaint != nil {
            if spatialRecorder == nil {
                currentTarget?.needsDepth = true
                drawFlatMesh(mesh)
                return
            }
            if currentOccluding { return }
            if currentPicturePaint?.toPicture == nil {
                noteOnce("a mesh painted by its own texture coordinates exports as a plain surface: give the mesh its image with textured(_:) for a spatial file to carry it.")
            } else {
                noteOnce("a mesh painted with a camera's picture exports as a plain surface: the picture belongs to one view, which a spatial file has nowhere to put.")
            }
        }
        // Spatial export wants the mesh itself, not a rasterization of it: the
        // geometry in its own space beside the matrix that placed it.
        if let spatialRecorder {
            mesh.material?.forEachPicture(noteDrawn)
            spatialRecorder.record(mesh: mesh, transform: modelMatrix,
                                   surface: meshSurfaceColor, finish: currentMaterial,
                                   wireframe: wireframeEnabled, matcap: currentMatcap != nil)
            return
        }
        currentTarget?.needsDepth = true   // 3D in a target → that pass carries depth
        // A shader fill is the mesh's surface: baked this frame and read as its
        // base texture, so it takes the textured path below like any picture.
        let mesh = paintedForShaderFill(mesh)
        // Wireframe draws the triangle edges only (the faces are see-through), so it
        // ignores the texture and lighting; otherwise a texture maps when matching UVs
        // are present, else a flat base-color surface. Wireframe and textured meshes
        // each open their own batch (own pipeline / bound texture); a solid mesh merges.
        let material = mesh.material
        let wireframe = wireframeEnabled
        let matcap = !wireframe ? currentMatcap : nil
        let uvsAligned = mesh.uvs.count == mesh.positions.count
        // Triplanar projection: the base texture (and any normal map) read by
        // world position instead of uvs, so a mesh with none at all (a marched
        // isosurface, a grown or reconstructed shell) can show a picture. It
        // needs no uvs and no tangents. The rest of the surface-map set stays
        // uv-mapped, the named cut, so a triplanar mesh carrying one draws
        // without it and says so once.
        var triplanar = false
        if !wireframe, matcap == nil, let mat = material, mat.triplanarScale > 0,
           mat.texture != nil || (mat.normalTexture != nil && mat.normalScale > 0) {
            triplanar = true
            if mat.metallicRoughnessTexture != nil || mat.occlusionTexture != nil
                || mat.emissiveTexture != nil || mat.heightTexture != nil
                || mat.detailTexture != nil || mat.detailNormalTexture != nil {
                noteOnce("a triplanar mesh projects its base texture and normal map only; the other surface maps (metallic-roughness / occlusion / emissive / height / detail) stay uv-mapped and were skipped.")
            }
        }
        // A normal map needs the whole basis: matching uvs *and* matching
        // tangents. Attached without either, it degrades honestly (the mesh
        // draws with its geometric normals) and says so once. `normalScale == 0`
        // is the documented off switch, taking the plain textured path so the
        // frame is byte-identical to a mapless one. (A triplanar mesh's normal
        // map projects instead, needing neither, so it skips this gate.)
        var normalMapped = false
        if !triplanar, !wireframe, matcap == nil, let mat = material, mat.normalTexture != nil,
           mat.normalScale > 0 {
            if uvsAligned && mesh.tangents.count == mesh.positions.count {
                normalMapped = true
            } else if !uvsAligned {
                noteOnce("a normal map needs per-vertex uvs; drawing the mesh without it.")
            } else {
                noteOnce("a normal map needs per-vertex tangents (normalMapped(_:) or generatingTangents() sets them up); drawing the mesh without it.")
            }
        }
        // A height map (parallax occlusion) marches the eye ray in tangent
        // space, so it needs the same basis a normal map does: per-vertex uvs
        // and tangents. Attached without either it degrades honestly, like the
        // normal map; `heightScale == 0` is the documented off switch.
        var heightMapped = false
        if !triplanar, !wireframe, matcap == nil, let mat = material, mat.heightTexture != nil,
           mat.heightScale > 0 {
            if uvsAligned && mesh.tangents.count == mesh.positions.count {
                heightMapped = true
            } else if !uvsAligned {
                noteOnce("a height map needs per-vertex uvs; drawing the mesh without it.")
            } else {
                noteOnce("a height map needs per-vertex tangents (parallaxMapped(_:) or generatingTangents() sets them up); drawing the mesh without it.")
            }
        }
        // Detail maps tile a finer second texture pair across the base one.
        // The color half needs uvs like the base texture; the normal half
        // needs the full tangent basis like a normal map. Each degrades
        // honestly on its own; `detailAmount == 0` (or `detailScale == 0`)
        // is the documented off switch, keeping the frame byte-identical to
        // one with no detail maps at all.
        var detailColorMapped = false, detailNormalMapped = false
        if !triplanar, !wireframe, matcap == nil, let mat = material,
           mat.detailScale > 0, mat.detailAmount > 0,
           mat.detailTexture != nil || mat.detailNormalTexture != nil {
            if uvsAligned {
                detailColorMapped = mat.detailTexture != nil
                if mat.detailNormalTexture != nil {
                    if mesh.tangents.count == mesh.positions.count {
                        detailNormalMapped = true
                    } else {
                        noteOnce("a detail normal map needs per-vertex tangents (detailMapped(_:normal:) or generatingTangents() sets them up); drawing the mesh without it.")
                    }
                }
            } else {
                noteOnce("detail maps need per-vertex uvs; drawing the mesh without them.")
            }
        }
        let textured = !wireframe && matcap == nil && uvsAligned
            && (material?.texture != nil || normalMapped)
        // The rest of the surface-map set (a metallic-roughness map, an occlusion
        // map, an emissive map, or a constant emissive factor) routes to the
        // textured path's second twin. The map textures need per-vertex uvs like
        // the base texture (degrading honestly without them); a constant emissive
        // factor alone needs none. The gates are carried in the per-batch finish (the
        // `normalScale` pattern), doubling as the encode-side pipeline pick and
        // the shader-side sampling gates.
        var mrMapped = false, occlusionMapped = false, emissiveMapped = false
        var emissiveOn = false
        // The surface glowing in its own color uses the same pipeline as the
        // constant factor (it multiplies the fragment's resolved base, so it
        // needs no map and no uvs of its own) and the same routing rule.
        var selfGlow = false
        if !wireframe, matcap == nil, let mat = material {
            emissiveOn = mat.emissiveColor.red > 0 || mat.emissiveColor.green > 0
                || mat.emissiveColor.blue > 0
            selfGlow = mat.emissiveIntensity > 0
            if triplanar {
                // The sampled surface maps stay uv-mapped (the cut noted above);
                // a constant emissive factor needs no sampling and still adds.
            } else if uvsAligned {
                mrMapped = mat.metallicRoughnessTexture != nil
                occlusionMapped = mat.occlusionTexture != nil && mat.occlusionStrength > 0
                emissiveMapped = mat.emissiveTexture != nil && emissiveOn
            } else if mat.metallicRoughnessTexture != nil || mat.occlusionTexture != nil
                        || (mat.emissiveTexture != nil && emissiveOn) {
                noteOnce("a surface map (metallic-roughness / occlusion / emissive) needs per-vertex uvs; drawing the mesh without it.")
            }
        }
        // A textured mesh whose uvs are missing draws flat on the solid
        // path; keep it there rather than let an emissive factor route it to a
        // sampling pipeline (which would read the base texture at uv 0).
        // A height map routes here too: the parallax march lives in the
        // surface-mapped fragment, where the shifted uv reaches every map.
        let surfaceMapped = mrMapped || occlusionMapped || emissiveMapped || heightMapped
            || detailColorMapped || detailNormalMapped
            || triplanar || ((emissiveOn || selfGlow) && (uvsAligned || material?.texture == nil))
        let writesUV = textured || (surfaceMapped && uvsAligned)
        let closed = mesh.isClosed ?? true
        if wireframe {
            beginMeshBatch(material: nil, finish: OllinMaterial(), wireframe: true, closed: closed)
        } else if let matcap {
            beginMeshBatch(material: nil, finish: OllinMaterial(), matcap: matcap, closed: closed)
        } else if surfaceMapped {
            // The gates are carried in the finish like `normalScale` below; the mesh
            // material's own metallic/roughness fold in as the map's factors
            // (the file's intent), composing with the drawing-state finish the
            // shader then multiplies by the sampled channels.
            var finish = currentMaterial.gpuMaterial()
            if normalMapped, let mat = material {
                finish.normalScale = Float(mat.normalScale)
            }
            if let mat = material {
                // What the maps do outside the uv square. One answer covers the
                // set, and clamp is the zero, so a material that says nothing
                // packs the same bytes it always did.
                finish.uvWrap = mat.wrap.gpuValue
                if triplanar {
                    // The gate carries tiles per world unit; the projected
                    // normal map needs no tangent basis, so its gate depends on the
                    // map alone (the drawing-state finish never sets either).
                    finish.triplanar = Float(1 / mat.triplanarScale)
                    if mat.normalTexture != nil, mat.normalScale > 0 {
                        finish.normalScale = Float(mat.normalScale)
                    }
                }
                if mrMapped {
                    finish.mrGate = 1
                    finish.metallic *= Float(mat.metallic)
                    finish.roughness *= Float(mat.roughness)
                }
                if occlusionMapped {
                    finish.occlusionStrength = Float(mat.occlusionStrength)
                }
                if heightMapped {
                    finish.parallax = Float(mat.heightScale)
                }
                if detailColorMapped || detailNormalMapped {
                    finish.detailScale = Float(mat.detailScale)
                    finish.detailAmount = Float(mat.detailAmount)
                    finish.detailGates = SIMD4<Float>(detailColorMapped ? 1 : 0,
                                                      detailNormalMapped ? 1 : 0, 0, 0)
                }
                if emissiveOn {
                    let f = mat.emissiveColor
                    finish.emissive = SIMD4<Float>(Float(Color.srgbToLinear(f.red)),
                                                   Float(Color.srgbToLinear(f.green)),
                                                   Float(Color.srgbToLinear(f.blue)),
                                                   emissiveMapped ? 1 : 0)
                }
                if selfGlow {
                    finish.emissiveIntensity = Float(mat.emissiveIntensity)
                }
            }
            beginMeshBatch(material: material, finish: finish, closed: closed)
        } else if textured {
            // The map's strength is carried in the per-batch finish uniform: it's
            // per-mesh state (the drawing-state `material(_:)` knows nothing of
            // it), and nonzero only when the map actually draws, so it doubles
            // as the encode-side and shader-side gate.
            var finish = currentMaterial.gpuMaterial()
            if normalMapped, let mat = material {
                finish.normalScale = Float(mat.normalScale)
            }
            if let mat = material { finish.uvWrap = mat.wrap.gpuValue }
            beginMeshBatch(material: material, finish: finish, closed: closed)
        } else {
            ensureSolidMeshBatch(currentMaterial, closed: closed)
        }
        let m = modelMatrix
        let place = placement
        let nm = worldIsIdentity ? matrix_identity_float3x3 : m.normalMatrix
        // Where this mesh stands in the world, onto the batch's box (see
        // `GeometryBatch.worldBounds`).
        if !batches.isEmpty {
            let last = batches.count - 1
            batches[last].worldBounds = unionWorldBounds(batches[last].worldBounds,
                                                         place.bounds(of: mesh.bounds))
        }
        // The vertex color: for a wireframe, the edge (stroke) color; otherwise the
        // current fill tinted by the material's base color (white = the fill unchanged,
        // so a material-less mesh's color is exactly the fill, and a base-color-only
        // material just tints — the textured fragment multiplies its sample by this).
        // For a wireframe, the edge (stroke) color; for a matcap, the fill alone (the
        // matcap carries the surface color, so its mesh's base-color material is ignored);
        // otherwise the fill tinted by the material's base color.
        let color: SIMD4<Float>
        if wireframe {
            color = meshStrokeColor.simd4
        } else if matcap != nil {
            color = meshSurfaceColor.simd4
        } else {
            color = meshSurfaceColor.simd4 * (material?.baseColor.simd4 ?? SIMD4<Float>(1, 1, 1, 1))
        }
        // The material finish is bound per batch as an `OllinMaterial` uniform; two values
        // also go in the otherwise-spare vertex `w` slots for the ray-traced reflection path
        // to read: metalness in normal.w and roughness in position.w. A physically-based lit
        // mesh bakes its own metalness + roughness, so a reflection hit shades it as the metal
        // it is (its tinted environment reflection); a non-PBR lit mesh bakes metalness 0 +
        // roughness 1, so a reflection treats it as a flat diffuse surface. A wireframe instead
        // stores its line width in position.w (it has no specular to reflect). The lit vertex
        // shaders read only the xyz, so all of this is inert for the primary render.
        let pbr = !wireframe && currentMaterial.shading == .physicallyBased
        let metalW: Float = pbr ? Float(currentMaterial.metallic) : 0
        let posW: Float = wireframe ? Float(strokeWidth) : (pbr ? Float(currentMaterial.roughness) : 1)
        // Per-vertex mesh colors multiply the resolved surface color (the texture
        // contract: fill stays a whole-mesh tint). A wireframe draws its edges in
        // the stroke color alone, so it ignores them; a count that doesn't match
        // `positions` is ignored too (the `uvs` rule). An empty `colors` takes the
        // constant-color path untouched, byte for byte.
        let vertexColored = !wireframe && mesh.colors.count == mesh.positions.count
        let moverStart = meshVertices.count
        let corners = bakedCorners(of: mesh)
        let mirrored = !worldIsIdentity && m.isMirrored
        meshVertices.reserveCapacity(meshVertices.count + corners.count)
        for idx in corners {
            let i = Int(idx)
            let p = mesh.positions[i]
            let n = i < mesh.normals.count ? mesh.normals[i] : Vector3.unitZ
            var v = OllinMeshVertex()
            v.position = place(p)
            v.position.w = posW
            if worldIsIdentity {
                let nn = n.normalized
                v.normal = SIMD4<Float>(Float(nn.x), Float(nn.y), Float(nn.z), metalW)
            } else {
                let wn = nm.normal(SIMD3<Float>(Float(n.x), Float(n.y), Float(n.z)))
                v.normal = SIMD4<Float>(wn.x, wn.y, wn.z, metalW)
            }
            v.color = vertexColored ? color * mesh.colors[i].simd4 : color
            if writesUV {
                let uv = mesh.uvs[i]
                v.uv = SIMD2<Float>(Float(uv.x), Float(uv.y))
            }
            if normalMapped || heightMapped || detailNormalMapped {
                // The tangent transforms by the model's linear part (it's a
                // surface direction, covariant with positions, unlike the
                // normal's inverse-transpose), then packs as four Float16 bit
                // patterns into the vertex's spare 8 bytes; the shader reads
                // them back as a native half4 and renormalizes after
                // interpolation. A height map uses the same basis (the
                // parallax march projects the eye ray through it), and a
                // detail normal map bends through it too.
                let t = mesh.tangents[i]
                var d = SIMD3<Float>(Float(t.direction.x), Float(t.direction.y),
                                     Float(t.direction.z))
                if !worldIsIdentity {
                    let lin = simd_float3x3(SIMD3<Float>(m.columns.0.x, m.columns.0.y, m.columns.0.z),
                                            SIMD3<Float>(m.columns.1.x, m.columns.1.y, m.columns.1.z),
                                            SIMD3<Float>(m.columns.2.x, m.columns.2.y, m.columns.2.z))
                    d = lin * d
                }
                let len = simd_length(d)
                if len > 0 { d /= len }
                v.tangent = SIMD4<UInt16>(Float16(d.x).bitPattern,
                                          Float16(d.y).bitPattern,
                                          Float16(d.z).bitPattern,
                                          Float16(Float(mirrored ? -t.handedness : t.handedness)).bitPattern)
            }
            meshVertices.append(v)
        }
        recordMoverRange(from: moverStart, wireframe: wireframe, corners: corners)
        if featureEdgeAngle != nil, !wireframe {
            let anchor = Drawer.anchor(of: mesh)
            var copy = OllinMeshInstance()
            copy.model = anchor != .zero ? model(anchoredAt: anchor)
                : modelIsIdentity ? matrix_identity_float4x4 : m
            copy.color = SIMD4<Float>(1, 1, 1, 1)
            meshInstances.append(copy)
            recordFeatureEdges(of: mesh, copies: .list(start: meshInstances.count - 1, count: 1),
                               bounds: place.bounds(of: mesh.bounds), anchor: anchor)
        }
    }

    /// Draw `mesh` once per placement in `instances`, as ONE instanced GPU draw:
    /// the mesh's local-space vertices are expanded once, each copy's matrix is
    /// applied per vertex on the GPU, and the whole field costs one draw call.
    /// Copies shade exactly like solid meshes (the current `fill` and
    /// `material(_:)` finish, lights, shadows received, IBL, GI, fog); the
    /// per-copy `color` tints on top. The surrounding 3D transform stack moves
    /// the whole field. Instanced copies cast into the directional/spot and
    /// point shadow maps, and they stand in the ray-traced scene as well
    /// (reflections, ray-traced shadows, and global illumination all see them);
    /// the screen-space pre-passes still leave them out.
    func drawMeshInstanced(_ mesh: Mesh, instances: [MeshInstance]) {
        guard !instances.isEmpty else { return }
        guard prepareInstancedMeshDraw(mesh) else { return }
        if let spatialRecorder {
            // Spatial export wants each copy as the mesh plus the matrix that
            // placed it, exactly like a loop of drawMesh calls would record.
            mesh.material?.forEachPicture(noteDrawn)
            for inst in instances {
                let m = placed(inst)
                spatialRecorder.record(mesh: mesh, transform: m,
                                       surface: meshSurfaceColor, finish: currentMaterial,
                                       wireframe: false, matcap: false)
            }
            return
        }
        currentTarget?.needsDepth = true
        let anchor = Drawer.anchor(of: mesh)
        let vertexRange = appendInstancedBaseMesh(mesh, anchor: anchor)
        let iStart = meshInstances.count
        meshInstances.reserveCapacity(iStart + instances.count)
        // Where the copies stand in the world (see `GeometryBatch.worldBounds`): the
        // base mesh's bounding sphere through each placement, which costs one
        // matrix product a copy where the eight corners would cost eight.
        let base = mesh.bounds
        let center = base.center - anchor
        let radius = base.size.lengthSquared.squareRoot() * 0.5
        var lo = Vector3(.infinity, .infinity, .infinity), hi = -lo
        for inst in instances {
            var gi = OllinMeshInstance()
            gi.model = placed(inst, anchoredAt: anchor)
            gi.color = inst.color?.simd4 ?? SIMD4<Float>(1, 1, 1, 1)
            meshInstances.append(gi)
            let mm = gi.model
            let c = mm * SIMD4<Float>(Float(center.x), Float(center.y), Float(center.z), 1)
            let r = radius * Double(mm.largestStretch)
            lo = Vector3(Swift.min(lo.x, Double(c.x) - r), Swift.min(lo.y, Double(c.y) - r),
                         Swift.min(lo.z, Double(c.z) - r))
            hi = Vector3(Swift.max(hi.x, Double(c.x) + r), Swift.max(hi.y, Double(c.y) + r),
                         Swift.max(hi.z, Double(c.z) + r))
        }
        appendInstancedMeshBatch(mesh, vertexRange: vertexRange,
                                 instanceStart: iStart, instanceCount: instances.count)
        if let last = batches.indices.last, batches[last].kind == .meshInstanced,
           batches[last].meshInstanceStart == iStart, batches[last].meshInstanceCount == instances.count {
            batches[last].worldBounds = Box3(min: lo, max: hi)
        }
        recordInstancedMover(vertexRange: vertexRange, instanceStart: iStart,
                             instanceCount: instances.count, anchor: anchor)
        recordFeatureEdges(of: mesh, copies: .list(start: iStart, count: instances.count),
                           bounds: Box3(min: lo, max: hi), anchor: anchor)
    }

    /// The instanced draw's tail hook, the copies' side of `recordMoverRange`:
    /// inside a `withMotion` block, keep this frame's copy placements under the
    /// block's key, and when last frame drew the same number of copies under it,
    /// record each copy's move from its old matrix to its new one. Copies are
    /// matched by their place in the list, so the order is the sketch's to keep
    /// stable. A changed count, a first sighting, or a skipped frame records no
    /// motion this frame (the resolve's fallback handles it) and starts the
    /// history over. Main canvas only, like every mover.
    private func recordInstancedMover(vertexRange: (start: Int, count: Int),
                                      instanceStart: Int, instanceCount: Int, anchor: Vector3) {
        guard !moverStack.isEmpty, currentTarget == nil, instanceCount > 0 else { return }
        let top = moverStack.count - 1
        let key = MoverKey(source: moverStack[top].source,
                           occurrence: moverStack[top].occurrence,
                           draw: moverStack[top].draws)
        moverStack[top].draws += 1
        let models = meshInstances[instanceStart ..< instanceStart + instanceCount].map(\.model)
        let previous = instancedMoverHistory[key]
        instancedMoverHistory[key] = (models: models, origin: worldOrigin, anchor: anchor, frame: moverFrame)
        guard moverFrame > 0, let previous, previous.frame == moverFrame - 1,
              previous.models.count == instanceCount else { return }
        let previousStart = moverPreviousInstances.count
        if previous.origin == worldOrigin, previous.anchor == anchor {
            moverPreviousInstances.append(contentsOf: previous.models)
        } else {
            // Last frame's placements, moved to this frame's origin and taking the
            // points as kept from this frame's anchor: a mesh whose anchor changed
            // (its first point crossed a step) has not moved for that.
            let moved = SIMD4<Float>((previous.origin - worldOrigin).simd3, 0)
            let shift = SIMD4<Float>((anchor - previous.anchor).simd3, 0)
            moverPreviousInstances.append(contentsOf: previous.models.map { model in
                var model = model
                if shift != .zero { model.columns.3 += model * shift }
                model.columns.3 += moved
                return model
            })
        }
        instancedMoverRanges.append(InstancedMoverRange(vertexStart: vertexRange.start,
                                                        vertexCount: vertexRange.count,
                                                        instanceStart: instanceStart,
                                                        instanceCount: instanceCount,
                                                        previousStart: previousStart))
    }

    /// The GPU-resident sibling: draw `count` copies whose `OllinMeshInstance`
    /// placements live in a compute buffer a kernel writes (positions never
    /// round-trip through the CPU, the particle/point-cloud rule). The matrices
    /// are absolute world space: the transform stack is NOT composed on top,
    /// since the kernel owns the placement. These copies reach the ray-traced
    /// scene too: their placements never visit the CPU, so a kernel writes their
    /// instance descriptors beside the ones the CPU writes for a list.
    func drawMeshInstanced(_ mesh: Mesh, instanceBuffer: ComputeBindable, count: Int) {
        guard count > 0 else { return }
        guard prepareInstancedMeshDraw(mesh) else { return }
        if spatialRecorder != nil {
            noteOnce("a GPU-instanced mesh's placements live on the GPU, so a spatial export can't record them; use the [MeshInstance] form for exportable copies.")
            return
        }
        currentTarget?.needsDepth = true
        if !moverStack.isEmpty {
            noteOnce("withMotion streaks instanced copies placed from a [MeshInstance] list; copies placed by a compute buffer keep the camera's motion only.")
        }
        // Placements a kernel writes cannot carry an anchor, so the mesh goes as it is.
        let vertexRange = appendInstancedBaseMesh(mesh, anchor: .zero)
        appendInstancedMeshBatch(mesh, vertexRange: vertexRange,
                                 instanceStart: 0, instanceCount: 0,
                                 gpuInstances: instanceBuffer, gpuCount: count)
        recordFeatureEdges(of: mesh, copies: .buffer(instanceBuffer, count: count), bounds: nil)
    }

    /// The shared gates of an instanced mesh draw (the `drawMesh` set): batch
    /// recording, camera, combine blocks, SVG. Returns false when the draw
    /// should not record. The solid lit path is the one instanced pipeline, so
    /// wireframe and matcap modes fall back to it with a note.
    private func prepareInstancedMeshDraw(_ mesh: Mesh) -> Bool {
        if isRecordingBatch {
            noteBatchRecording("instanced meshes inside makeBatch { } are not recorded (a retained mesh would cast no shadow); draw them where the batch is drawn.")
            return false
        }
        guard camera3D != nil, !mesh.isEmpty else { return false }
        if fillPaint?.shader != nil {
            noteOnce("fill(shader) paints a mesh through its texture, and an instanced mesh draws untextured; the copies draw white.")
        }
        if !combineStack.isEmpty {
            if !warnedMeshInCombine {
                print("Ollin: a mesh inside a combine block is ignored unless it's an SDF-able primitive (drawSphere/drawBox/drawRoundedBox/drawCylinder/drawCone/drawTorus/drawCapsule/drawOctahedron); a 3D combine merges those analytic fields.")
                warnedMeshInCombine = true
            }
            return false
        }
        // SVG export is 2D vector only; a shaded solid has no vector outline.
        if svgRecorder != nil { return false }
        if wireframeEnabled {
            noteOnce("instanced meshes draw on the solid lit path; wireframe() doesn't apply to them yet.")
        }
        if currentMatcap != nil {
            noteOnce("instanced meshes draw on the solid lit path; a matcap doesn't apply to them yet.")
        }
        if mesh.material?.texture != nil || mesh.material?.normalTexture != nil {
            noteOnce("an instanced mesh draws untextured (its base color still tints); texture and surface maps aren't instanced yet.")
        }
        return true
    }

    /// Expand the base mesh once into `instancedMeshVertices`, LOCAL space (no
    /// model bake; each instance's matrix is applied on the GPU), measured from
    /// `anchor` (`anchor(of:)`). Returns the run.
    private func appendInstancedBaseMesh(_ mesh: Mesh, anchor: Vector3) -> (start: Int, count: Int) {
        // The vertex color is the current fill tinted by the material's base
        // color, times any per-vertex mesh colors (the solid-mesh rules); the
        // PBR metalness/roughness go in the spare w slots like the solid path.
        let color = meshSurfaceColor.simd4 * (mesh.material?.baseColor.simd4 ?? SIMD4<Float>(1, 1, 1, 1))
        let pbr = currentMaterial.shading == .physicallyBased
        let metalW: Float = pbr ? Float(currentMaterial.metallic) : 0
        let posW: Float = pbr ? Float(currentMaterial.roughness) : 1
        let start = instancedMeshVertices.count
        Drawer.expandBaseMesh(mesh, surface: color, posW: posW, metalW: metalW, anchor: anchor,
                              into: &instancedMeshVertices)
        return (start, instancedMeshVertices.count - start)
    }

    /// Expand `mesh`'s indexed triangles into a flat LOCAL-space vertex list for
    /// an instanced path (no model matrix baked; each copy's matrix applies on
    /// the GPU). `surface` multiplies per-vertex mesh colors when they align
    /// (the solid-mesh rules); `posW`/`metalW` fill the spare w slots. Shared by
    /// the per-frame instanced recorder and the retained `MeshField` build.
    static func expandBaseMesh(_ mesh: Mesh, surface: SIMD4<Float>,
                               posW: Float, metalW: Float, anchor: Vector3 = .zero,
                               into vertices: inout [OllinMeshVertex]) {
        let vertexColored = mesh.colors.count == mesh.positions.count
        let corners = mesh.wholeIndices
        vertices.reserveCapacity(vertices.count + corners.count)
        for idx in corners {
            let i = Int(idx)
            let p = mesh.positions[i]
            let n = i < mesh.normals.count ? mesh.normals[i] : Vector3.unitZ
            var v = OllinMeshVertex()
            let q = anchor == .zero ? p : p - anchor
            v.position = SIMD4<Float>(Float(q.x), Float(q.y), Float(q.z), posW)
            let nn = n.normalized
            v.normal = SIMD4<Float>(Float(nn.x), Float(nn.y), Float(nn.z), metalW)
            v.color = vertexColored ? surface * mesh.colors[i].simd4 : surface
            vertices.append(v)
        }
    }

    /// Open the `.meshInstanced` batch (always its own; never merges).
    private func appendInstancedMeshBatch(_ mesh: Mesh,
                                          vertexRange: (start: Int, count: Int),
                                          instanceStart: Int, instanceCount: Int,
                                          gpuInstances: ComputeBindable? = nil,
                                          gpuCount: Int = 0) {
        guard vertexRange.count > 0 else { return }
        currentBatchLightSet = resolveLightSet()
        batches.append(GeometryBatch(kind: .meshInstanced, vertexStart: vertices.count,
                                     instanceStart: sdfInstances.count,
                                     imageStart: imageVertices.count,
                                     glyphStart: glyphVertices.count,
                                     pointStart: points.count,
                                     meshStart: meshVertices.count,
                                     sdfGroupStart: sdfGroups.count,
                                     sdf3DGroupStart: sdf3DGroups.count,
                                     blendMode: currentBlend,
                                     particleBuffer: gpuInstances,
                                     particleCount: gpuCount,
                                     depth: currentDepth,
                                     instancedVertexStart: vertexRange.start,
                                     instancedVertexCount: vertexRange.count,
                                     meshInstanceStart: instanceStart,
                                     meshInstanceCount: instanceCount,
                                     finish: currentMaterial.gpuMaterial(),
                                     target: currentTarget, clipLevel: activeClipLevel,
                                     lightSet: currentBatchLightSet))
        batches[batches.count - 1].meshClosed = mesh.isClosed ?? true
        currentKind = nil
    }

    /// Draw a retained `MeshField`: the whole world of placed meshes in one
    /// GPU-culled indirect draw. The 3D CTM at this call composes onto every
    /// copy (the field moves as a unit); the current `material(_:)` finish
    /// shades it. A field can be drawn more than once a frame: each draw is
    /// culled through its own pass's view into products of its own, so the same
    /// copies show on the canvas and in a layer, and a draw under another
    /// matrix is the field's copies placed again somewhere else.
    func drawMeshField(_ field: MeshField) {
        if isRecordingBatch {
            noteBatchRecording("a MeshField inside makeBatch { } is not recorded (it is already retained and GPU-resident); draw it where the batch is drawn.")
            return
        }
        guard camera3D != nil, !field.isEmpty else { return }
        if !combineStack.isEmpty {
            if !warnedMeshInCombine {
                print("Ollin: a mesh inside a combine block is ignored unless it's an SDF-able primitive (drawSphere/drawBox/drawRoundedBox/drawCylinder/drawCone/drawTorus/drawCapsule/drawOctahedron); a 3D combine merges those analytic fields.")
                warnedMeshInCombine = true
            }
            return
        }
        // SVG export is 2D vector only; a shaded solid has no vector outline.
        if svgRecorder != nil { return }
        if featureEdgeAngle != nil {
            noteOnce("a mesh field draws its faces without feature edges (the GPU culls its copies, and the edges have no cull of their own yet); drawMesh(_:instances:) draws copies with their edges.")
        }
        if let spatialRecorder {
            // Spatial export walks the field's CPU-side placements: each copy as
            // the mesh plus the matrix that placed it, like a loop of drawMesh.
            for placement in field.placements {
                placement.mesh.material?.forEachPicture(noteDrawn)
                for copy in placement.copies {
                    let m = placed(copy)
                    spatialRecorder.record(mesh: placement.mesh, transform: m,
                                           surface: .white, finish: currentMaterial,
                                           wireframe: false, matcap: false)
                }
            }
            return
        }
        if !moverStack.isEmpty {
            noteOnce("withMotion streaks instanced copies placed from a [MeshInstance] list; a MeshField's copies keep the camera's motion only.")
        }
        // The frame's earlier draws of this field: this one takes the next view,
        // and is a repeat when one of them placed the copies by the same matrix.
        let transform = modelIsIdentity ? matrix_identity_float4x4 : modelMatrix
        var view = 0, repeats = false
        for batch in batches where batch.kind == .meshField && batch.field === field {
            view += 1
            if batch.fieldTransform == transform { repeats = true }
        }
        currentTarget?.needsDepth = true
        currentBatchLightSet = resolveLightSet()
        batches.append(GeometryBatch(kind: .meshField, vertexStart: vertices.count,
                                     instanceStart: sdfInstances.count,
                                     imageStart: imageVertices.count,
                                     glyphStart: glyphVertices.count,
                                     pointStart: points.count,
                                     meshStart: meshVertices.count,
                                     sdfGroupStart: sdfGroups.count,
                                     sdf3DGroupStart: sdf3DGroups.count,
                                     blendMode: currentBlend, depth: currentDepth,
                                     field: field,
                                     fieldTransform: transform,
                                     fieldView: view,
                                     fieldPlacementRepeats: repeats,
                                     finish: currentMaterial.gpuMaterial(),
                                     target: currentTarget, clipLevel: activeClipLevel,
                                     lightSet: currentBatchLightSet))
        currentKind = nil
    }

    /// Draw a `StrandField`: blades a mesh pipeline synthesizes inside the draw
    /// call itself (no geometry buffers exist), tile-culled against the camera
    /// and detail-graded by distance on the GPU. Blades shade on the solid lit
    /// path with the current `material(_:)` finish; the 3D CTM moves the patch.
    /// The geometry exists only in-draw, so strands are skipped by the shadow
    /// casters, the vector recorder, and the spatial recorder (each with a note
    /// where surprising).
    func drawStrands(_ field: StrandField) {
        if isRecordingBatch {
            noteBatchRecording("a StrandField inside makeBatch { } is not recorded (its blades are grown by the GPU each frame); draw it where the batch is drawn.")
            return
        }
        guard camera3D != nil, field.count > 0 else { return }
        if !combineStack.isEmpty {
            if !warnedMeshInCombine {
                print("Ollin: a mesh inside a combine block is ignored unless it's an SDF-able primitive (drawSphere/drawBox/drawRoundedBox/drawCylinder/drawCone/drawTorus/drawCapsule/drawOctahedron); a 3D combine merges those analytic fields.")
                warnedMeshInCombine = true
            }
            return
        }
        if svgRecorder != nil { return }
        if spatialRecorder != nil {
            noteOnce("a StrandField's blades exist only inside the draw, so a spatial export can't record them.")
            return
        }
        currentTarget?.needsDepth = true
        currentBatchLightSet = resolveLightSet()
        batches.append(GeometryBatch(kind: .strands, vertexStart: vertices.count,
                                     instanceStart: sdfInstances.count,
                                     imageStart: imageVertices.count,
                                     glyphStart: glyphVertices.count,
                                     pointStart: points.count,
                                     meshStart: meshVertices.count,
                                     sdfGroupStart: sdfGroups.count,
                                     sdf3DGroupStart: sdf3DGroups.count,
                                     blendMode: currentBlend, depth: currentDepth,
                                     fieldTransform: modelIsIdentity ? matrix_identity_float4x4 : modelMatrix,
                                     strandField: field,
                                     finish: currentMaterial.gpuMaterial(),
                                     target: currentTarget, clipLevel: activeClipLevel,
                                     lightSet: currentBatchLightSet))
        currentKind = nil
    }

    /// Record one frame of a wave field: the spectrum pass, the inverse Fourier
    /// ladder, and the resolve all run on the GPU before the frame's geometry,
    /// like a generator's single pass. The amplitude is worked out here, on the
    /// CPU, because it is a closed form of the sea state and the shader would
    /// otherwise have to be tuned by eye.
    func makeOceanField(_ ocean: Ocean, time: Double, resolution: Int) -> OceanField {
        let n = Ocean.roundedResolution(resolution)
        if n != resolution {
            noteOnce("an ocean field is transformed as a power of two, so \(resolution) became \(n).")
        }
        let key = OceanAmplitudeKey(ocean: ocean, resolution: n)
        let amplitude: Double
        if let cached = oceanAmplitudes[key] {
            amplitude = cached
        } else {
            amplitude = ocean.amplitude(resolution: n)
            if oceanAmplitudes.count >= 256 { oceanAmplitudes.removeAll(keepingCapacity: true) }
            oceanAmplitudes[key] = amplitude
        }
        let request = OceanRequest(ocean: ocean, time: time, amplitude: amplitude, resolution: n)
        let target = RenderTarget(width: n, height: n, scale: 1, drawer: self,
                                  origin: .ocean(request))
        renderTargets.append(target)
        return OceanField(ocean: ocean, resolution: n, layer: target)
    }

    /// Draw a wave field as water: a grid with no geometry buffers, each corner
    /// working out where it sits from its own vertex index and reading the field
    /// for where the waves have moved it. The surface shades through its own
    /// water fragment (body color, reflection, sun sparkle, foam) rather than
    /// the lit mesh path, so `material(_:)` does not apply to it; the 3D CTM
    /// moves the patch, and the current camera decides the view.
    ///
    /// Like a `StrandField`, the geometry exists only inside the draw, so the
    /// shadow casters, the vector recorder, and the spatial recorder skip it.
    func drawOcean(_ field: OceanField, segments: Int, tiles: Int, water: WaterSurface) {
        if isRecordingBatch {
            noteBatchRecording("an ocean inside makeBatch { } is not recorded (its surface is built by the GPU each frame); draw it where the batch is drawn.")
            return
        }
        guard camera3D != nil else { return }
        if !combineStack.isEmpty {
            if !warnedMeshInCombine {
                print("Ollin: an ocean inside a combine block is ignored (a 3D combine merges analytic fields only).")
                warnedMeshInCombine = true
            }
            return
        }
        if svgRecorder != nil { return }
        if spatialRecorder != nil {
            noteOnce("an ocean's surface exists only inside the draw, so a spatial export can't record it.")
            return
        }
        currentTarget?.needsDepth = true
        let draw = OceanDraw(field: field, water: water,
                             segments: min(512, max(2, segments)),
                             tiles: min(16, max(1, tiles)))
        currentBatchLightSet = resolveLightSet()
        batches.append(GeometryBatch(kind: .ocean, vertexStart: vertices.count,
                                     instanceStart: sdfInstances.count,
                                     imageStart: imageVertices.count,
                                     glyphStart: glyphVertices.count,
                                     pointStart: points.count,
                                     meshStart: meshVertices.count,
                                     sdfGroupStart: sdfGroups.count,
                                     sdf3DGroupStart: sdf3DGroups.count,
                                     blendMode: currentBlend, depth: currentDepth,
                                     fieldTransform: modelIsIdentity ? matrix_identity_float4x4 : modelMatrix,
                                     oceanDraw: draw,
                                     target: currentTarget, clipLevel: activeClipLevel,
                                     lightSet: currentBatchLightSet))
        currentKind = nil
    }

    /// Draw every node of a loaded `Scene` at its authored place: walk the node
    /// tree, composing each node's local transform onto the 3D model matrix, and
    /// `drawMesh` each node's geometry. A node with morph targets draws its
    /// blended shape, and a skinned node draws posed by its skin's joints. Every
    /// mesh rule applies unchanged (fill tint, materials, lights, shadows,
    /// reflections); the scene's cameras and lights are data the sketch applies
    /// itself (`camera(_:)` / `light(_:)`). A no-op without a camera, like
    /// `drawMesh`.
    func drawScene(_ scene: Scene) {
        // Skinning reads joints anywhere in the tree, so a scene with skins
        // resolves every node's root-relative transform in one walk up front;
        // a skinless scene skips the walk.
        let worlds = scene.skins.isEmpty ? nil : scene.nodeWorldTransforms()
        // A skinned mesh's placement comes entirely from its joints (its own
        // node chain is ignored, the format's rule), so it draws under the model
        // matrix of this call, not the walk's composed one.
        let root = worldModel
        let rootIsIdentity = worldIsIdentity
        // The nodes wait on a list with the model matrix their parent
        // composed, parents before children and siblings in order, so the
        // depth of the tree never reaches the call stack; each node's matrix
        // is set from its parent's rather than pushed and popped around its
        // children, and the call's own is put back at the end.
        var pending: [(node: SceneNode, parent: simd_double4x4)] = scene.nodes.reversed().map { ($0, root) }
        while let (node, parent) = pending.popLast() {
            let model = parent * Drawer.doubled(node.localTransform)
            setWorldModel(model)
            if let mesh = node.mesh {
                let shaped = node.morphedMesh() ?? mesh
                if let si = node.skinIndex, let worlds {
                    if scene.skins.indices.contains(si),
                       let posed = node.posedMesh(shaped, skin: scene.skins[si],
                                                  worlds: worlds) {
                        setWorldModel(root, isIdentity: rootIsIdentity)
                        drawNodeMesh(posed.mesh, node: node, mirrored: posed.mirrored)
                        setWorldModel(model)
                    } else {
                        noteOnce("a skinned node's skin or vertex weights don't line up; drawing \"\(node.name)\" undeformed.")
                        drawNodeMesh(shaped, node: node)
                    }
                } else {
                    drawNodeMesh(shaped, node: node)
                }
            }
            pending.append(contentsOf: node.children.reversed().map { ($0, model) })
        }
        setWorldModel(root, isIdentity: rootIsIdentity)
    }

    /// Draw a node's shaped (morphed and posed) mesh: one `drawMesh` per
    /// material slice when the loader split the mesh into `meshParts`, else the
    /// whole mesh in one call. Each slice is an ordinary mesh sharing the shaped
    /// vertex arrays (copy-on-write, so no geometry is duplicated) with its own
    /// triangle list and material, which keeps every mesh rule (fill tint,
    /// lighting, shadows, reflections) applying per slice with no new machinery.
    /// A mesh swapped under the node no longer matches the parts and draws
    /// whole with its own material (the skin-alignment treatment). `mirrored` is
    /// which vertices the pose turned into their mirror image, for the slices'
    /// own triangle lists.
    private func drawNodeMesh(_ shaped: Mesh, node: SceneNode, mirrored: [Bool] = []) {
        guard !node.meshParts.isEmpty,
              node.partsVertexCount == shaped.positions.count else {
            drawMesh(shaped)
            return
        }
        for part in node.meshParts {
            var slice = shaped
            slice.indices = part.indices.turnedOver(where: mirrored)
            slice.material = part.material
            drawMesh(slice)
        }
    }

    /// The base color baked into a mesh's vertices: the current solid `fill`, or
    /// white for a gradient/`noFill` (mesh surfaces take a solid color — gradient
    /// paint isn't supported on the 3D path) and for a shader, whose picture
    /// reaches the mesh as its texture instead (`paintBake(_:)`). It's the surface
    /// color, flat without lights and the diffuse color when lit.
    private var meshSurfaceColor: Color {
        switch fillPaint {
        case .color(let c): return c
        case .gradient, .shader, .none: return .white
        }
    }

    /// The layer `shader` is baked into this frame for a mesh to read as its base
    /// texture: a square generator pass at `paintBakeSize`, made once per frame
    /// per shader however many meshes read it, and filled before any geometry
    /// pass (generators go first), so a mesh in any layer samples this frame's
    /// picture. A texture is what every pass a mesh is drawn by reads (the lit
    /// fragment, a reflection hit, the tracer, a USD export), which is why the
    /// shader reaches a mesh as one rather than as a fragment of its own.
    private func paintBake(_ shader: Shader) -> RenderTarget {
        if let baked = paintBakes[shader] { return baked }
        let baked = generate(.shader(shader), width: Drawer.paintBakeSize,
                             height: Drawer.paintBakeSize, scale: 1)
        paintBakes[shader] = baked
        return baked
    }

    /// `mesh` with a shader fill applied as its base texture (the shader baked
    /// this frame), or the mesh as it is under a color or gradient fill. A mesh
    /// with no uvs has nowhere to read the picture, so it draws white, like a
    /// gradient fill, and says so once.
    private func paintedForShaderFill(_ mesh: Mesh) -> Mesh {
        guard let shader = fillPaint?.shader else { return mesh }
        guard mesh.uvs.count == mesh.positions.count else {
            noteOnce("fill(shader) paints a mesh through its uvs; this mesh has none and draws white.")
            return mesh
        }
        var painted = mesh
        var material = painted.material ?? MeshMaterial()
        material.texture = paintBake(shader).image
        painted.material = material
        return painted
    }

    /// The current solid `fill` color (white for a gradient or `noFill`), for
    /// helpers that bake one flat color into geometry (the point-cloud attractor
    /// sugar).
    var currentFillColor: Color { meshSurfaceColor }

    /// The edge color for a wireframe mesh: the current solid `stroke`, falling back to
    /// the fill color when there's no stroke (so the net is always visible).
    var meshStrokeColor: Color {
        switch strokePaint {
        case .color(let c): return c
        case .gradient, .shader, .none: return meshSurfaceColor
        }
    }

    /// Place subsequent 2D drawing at the depth of a world point in the active 3D
    /// scene, so it z-tests against 3D geometry — hidden where the scene is nearer,
    /// hiding the scene where it's in front. The world point's clip-space z (against
    /// this frame's camera) is what the 2D vertex shaders emit. A no-op without a
    /// camera (the depth resets to "draw over"). Camera-derived, so it resets each
    /// frame with the camera; saved by `withState`.
    func depth(at worldPoint: Vector3) {
        guard let camera = camera3D else { currentDepth = nil; return }
        // The point is in the current model space (like the geometry it accompanies),
        // so push it through the model matrix first — identity today, so unchanged.
        let p = placement(worldPoint)
        // Clip-space z is independent of the viewport aspect (the projection's z and
        // w rows don't touch x/y), so any aspect gives the right NDC depth.
        let clip = camera.drawnViewProjection(aspect: 1) * p
        currentDepth = clip.w != 0 ? clip.z / clip.w : nil
    }

    /// Return subsequent 2D drawing to drawing *over* the 3D scene (the default):
    /// it ignores the depth buffer and composites in draw order.
    func noDepth() { currentDepth = nil }

    /// Place subsequent 2D drawing at a normalized scene depth `t` (0 = nearest, 1
    /// = farthest), the companion to `depth(at:)` for a depth-map scene
    /// (`drawDepthScene`) that has no 3D camera. It tests against the depth the scene
    /// wrote from its map: a mark at `t` is hidden where the scene is nearer and drawn
    /// over where it's farther. The buffer runs the other way (`CameraDepth`), so what
    /// is kept is one less `t`. Clamped to 0…1; saved by `withState`.
    func depth(_ t: Double) { currentDepth = Float(1 - min(max(t, 0), 1)) }

    /// Project a point of the current 3D coordinates through the active camera to
    /// its canvas-space position (top-left origin, points), or `nil` if there's no
    /// camera or the point is behind it. `viewport` is the canvas size (the `Sketch`
    /// passes `width`/`height`).
    func project(_ point: Vector3, viewport: Vector2) -> Vector2? {
        cameraProjector(for: viewport)?.place(of: worldIsIdentity ? point : worldModel.transforming(point))
    }

    // MARK: Frame lifecycle

    /// Close the frame once `draw()` has returned, before anything renders it.
    ///
    /// A frame whose canvas set no camera while a layer did keeps that layer's
    /// camera as the frame's: the passes that belong to the frame and not to a
    /// surface (the shadow maps and the structure rays are traced against, the
    /// bounced-light probes, the grid of light lists) are still built, around
    /// the one view the frame has, so a sketch whose only camera is its layer's
    /// renders as it always did. Nothing was drawn on that canvas through it:
    /// while `draw()` ran the canvas had no camera, and its 3D calls drew nothing.
    func endFrame() {
        isFrameOpen = false
        if layerCameraScopes.isEmpty, sketchCamera == nil, let borrowed = firstLayerWithCamera.flatMap({ layerCameras[$0] }) {
            sketchCamera = borrowed
        }
        layWorldPatterns()
    }

    /// Count every finish's world patterns from the frame's origin (`inWorld`),
    /// once the frame is drawn, when the camera each picture is drawn through is
    /// settled: a layer's own, or else the canvas's last. A pattern goes by that
    /// camera, whichever camera was in force when its mesh was drawn.
    private func layWorldPatterns() {
        for i in batches.indices {
            let f = batches[i].finish
            guard f.sparkleColor.w > 0 || f.iridescenceFlow > 0 || f.triplanar > 0 else { continue }
            let camera = batches[i].target.flatMap { layerCameras[ObjectIdentifier($0)] } ?? sketchCamera
            batches[i].finish = inWorld(f, seenThrough: camera)
        }
    }

    /// Drop last frame's geometry but keep drawing state. Called once per frame
    /// by the runner before `Sketch.draw()`.
    func beginFrame() {
        hasOverlay = false
        overlayDepth = 0     // a block left open by an early exit closes with the frame
        vertices.removeAll(keepingCapacity: true)
        sdfInstances.removeAll(keepingCapacity: true)
        imageVertices.removeAll(keepingCapacity: true)
        glyphVertices.removeAll(keepingCapacity: true)
        points.removeAll(keepingCapacity: true)
        lineCoreVertices.removeAll(keepingCapacity: true)
        lineFringeVertices.removeAll(keepingCapacity: true)
        meshVertices.removeAll(keepingCapacity: true)
        meshBoundsCache = nil
        featureEdgeCache.beginFrame()
        instancedMeshVertices.removeAll(keepingCapacity: true)
        meshInstances.removeAll(keepingCapacity: true)
        sdfGroups.removeAll(keepingCapacity: true)
        sdfNodes.removeAll(keepingCapacity: true)
        sdf3DGroups.removeAll(keepingCapacity: true)
        sdf3DNodes.removeAll(keepingCapacity: true)
        volumeDraws.removeAll(keepingCapacity: true)
        combineStack.removeAll(keepingCapacity: true)   // close any block left open by an early exit
        combineGroupTransform = nil
        combineGroupModel = nil
        warnedMeshInCombine = false
        batches.removeAll(keepingCapacity: true)
        currentPaintShader = nil
        currentBatchPaintShader = nil
        currentPaintMedium = nil
        currentBatchMedium = nil
        currentPaintFillMedium = nil
        currentBatchFillMedium = nil
        fillRingCache.swapAndClear()
        currentPaintCoat = nil
        currentBatchCoat = nil
        mediumStrokeCount = 0
        usesCoatStencil = false
        paintBakes.removeAll(keepingCapacity: true)
        webSources.removeAll(keepingCapacity: true)
        dispatches.removeAll(keepingCapacity: true)
        currentKind = nil
        currentBatchPicture = nil
        // Keep last frame's camera for the motion-blur velocity fill before the
        // slot resets; a frame that set none leaves the previous one in place so
        // one camera-less frame doesn't erase the cross-frame memory.
        // A block left open by an early exit still holds the canvas's camera.
        previousSketchCamera = canvasSketchCamera ?? previousSketchCamera
        sketchCamera = nil
        worldOrigin = .zero
        hasWorldOrigin = false
        layerCameras.removeAll(keepingCapacity: true)
        layerCameraScopes.removeAll(keepingCapacity: true)
        firstLayerWithCamera = nil
        // The mover registry: ranges and occurrence counters are per-frame; the
        // history persists (it's the cross-frame memory) but drops entries not
        // refreshed last frame, so a mover that skipped a frame starts over.
        moverFrame += 1
        if recordsSourceSites { sourcePickTargets.removeAll(keepingCapacity: true) }
        moverRanges.removeAll(keepingCapacity: true)
        moverPreviousPositions.removeAll(keepingCapacity: true)
        instancedMoverRanges.removeAll(keepingCapacity: true)
        moverPreviousInstances.removeAll(keepingCapacity: true)
        moverOccurrence.removeAll(keepingCapacity: true)
        moverStack.removeAll(keepingCapacity: true)
        if !moverHistory.isEmpty {
            let cutoff = moverFrame - 1
            moverHistory = moverHistory.filter { $0.value.frame >= cutoff }
        }
        if !instancedMoverHistory.isEmpty {
            let cutoff = moverFrame - 1
            instancedMoverHistory = instancedMoverHistory.filter { $0.value.frame >= cutoff }
        }
        // Lights are per-frame like the camera (set in `draw()` each frame). They
        // reset here but *not* in `background()`, which only wipes geometry mid-frame
        // while the camera/lights stay, matching the camera's lifetime. The scoped
        // sets and the baked shaping layers go with the geometry that recorded them.
        lightState = LightState()
        lightSets.removeAll(keepingCapacity: true)
        usedIESProfiles.removeAll(keepingCapacity: true)
        usedLightCookies.removeAll(keepingCapacity: true)
        // Decals are per-frame like the lights: place them each `draw()`.
        placedDecals.removeAll(keepingCapacity: true)
        usedDecals.removeAll(keepingCapacity: true)
        environment = nil
        environmentLayer = nil
        castsShadows = false
        contactShadowsEnabled = false
        contactShadowLength = nil
        rayTracedReflectionsEnabled = false
        sceneThroughGlassEnabled = false
        globalIlluminationEnabled = false
        giIntensity = 1
        causticsEnabled = false
        causticsIntensity = 1
        causticsDispersion = 0
        temporalAAEnabled = false
        specularAAStrength = 0
        temporalUpscalingEnabled = false
        temporalUpscalingQuality = .default
        frameInterpolationEnabled = false
        motionBlurEnabled = false
        motionBlurShutter = 0.5
        depthOfFieldSetting = nil
        lensFlareSetting = nil
        // Atmosphere is per-frame like the lights (the quality setting persists).
        fogColor = nil
        fogDensity = 0
        fogHeightFalloff = 0
        fogValue = nil
        aerialActive = false
        aerialDensity = nil
        aerialHaziness = 0.3
        aerialSun = nil
        volumetricAmount = 0
        volumetricAnisotropy = 0.5
        hasDepthScene = false
        // The 2D depth is camera-derived (a clip-z against this frame's camera), so
        // it resets with the camera each frame — set it from `draw()` after the
        // camera, like the camera itself.
        currentDepth = nil
        // `accumulates` is a mode and persists; only the per-frame "did the sketch
        // wipe the pile this frame" flag resets here.
        backgroundSetThisFrame = false
        // The row table is per-frame like the geometry (a row index is only
        // meaningful against this frame's strip); the bake cache persists.
        gradientRows.removeAll(keepingCapacity: true)
        gradientRowIndex.removeAll(keepingCapacity: true)
        // Effects layers are per-frame: targets are created inside draw() and their
        // recorded geometry/filters reset here with everything else.
        targetStack.removeAll(keepingCapacity: true)
        // A layer the renderer makes (a filter's or a combine's result, a
        // generated pattern, an ocean field) belongs to the frame that asked
        // for it. Its texture is the pool's again after that frame, so the
        // handle lets go of it here: kept in a property and drawn on a later
        // frame, it draws nothing, where it would otherwise show whatever the
        // pool has put in that texture since. A plain layer keeps its handle's
        // texture: two layers that draw each other read the frame before on
        // purpose, and a plain layer the frame leaves alone is filled empty.
        for made in renderTargets where !made.takesDrawing && !made.isCarrier { made.texture = nil }
        for result in filterOps { result.texture = nil }
        // What a layer's pass needs (a depth for its solids, a stencil for
        // its clips) is asked by what a frame draws into it, so each frame
        // asks again: a layer that held a solid once does not carry a depth
        // pass on every frame after.
        for drawn in renderTargets {
            drawn.needsDepth = false
            drawn.needsStencil = false
        }
        renderTargets.removeAll(keepingCapacity: true)
        keptSchedule = nil
        readsLayerPictures = false
        frameSerial &+= 1
        frameTag = Drawer.frameTags.withLock { $0 += 1; return $0 }
        isFrameOpen = true
        layerOwners.removeAll(keepingCapacity: true)
        filterOps.removeAll(keepingCapacity: true)
        frameFilters.removeAll(keepingCapacity: true)
        // The requests are per-frame. A read answers from the frame before, so
        // one the frame just ended did not make ends its run of asks, and what
        // is kept for it is let go: an answer two frames old is no answer.
        closeLayerReadbacks()
        layerReadbacks.removeAll(keepingCapacity: true)
        // Clip regions are per-frame (close any block left open by an early exit);
        // the canvas needs a stencil only on frames that actually clip.
        clipStack.removeAll(keepingCapacity: true)
        activeClipLevel = 0
        currentBatchClip = 0
        usesClipStencil = false
        transform = matrix_identity_float3x3
        transformIsIdentity = true
        setWorldModel(matrix_identity_double4x4, isIdentity: true)
        stateStack.removeAll(keepingCapacity: true)
    }

    // MARK: Transforms & state stack

    /// Shift the origin by `offset` (points). Composes with the current
    /// transform; reset each frame.
    func translate(_ offset: Vector2) {
        transform = transform * Drawer.translation(Float(offset.x), Float(offset.y))
        transformIsIdentity = false
    }

    /// Rotate subsequent drawing by `radians` (clockwise, in Ollin's y-down space).
    func rotate(_ radians: Double) {
        transform = transform * Drawer.rotation(Float(radians))
        transformIsIdentity = false
    }

    /// Scale subsequent drawing by `(sx, sy)`.
    func scale(_ sx: Double, _ sy: Double) {
        transform = transform * Drawer.scaling(Float(sx), Float(sy))
        transformIsIdentity = false
    }

    // MARK: 3D transforms (the model matrix)
    //
    // The spatial siblings of the 2D `translate`/`rotate`/`scale` above: these build
    // the `modelMatrix` and move 3D geometry (point clouds) inside the active camera,
    // not the 2D canvas. World space is right-handed, y-up (the `Camera3D`
    // convention); rotations are right-handed (counter-clockwise looking from the
    // positive axis toward the origin). They compose by post-multiplication like the
    // 2D affine, so `translate` then `rotateY` then draw places a point at
    // `T · R · p`. A 2D-only sketch never calls these.

    /// Move subsequent 3D geometry by `offset` in world units.
    func translate(_ offset: Vector3) {
        setWorldModel(worldModel.translated(by: offset))
    }

    /// Move subsequent 3D geometry by `(x, y, z)` in world units.
    func translate(_ x: Double, _ y: Double, _ z: Double) {
        translate(Vector3(x, y, z))
    }

    /// Rotate subsequent 3D geometry by `radians` about the world x-axis.
    func rotateX(_ radians: Double) {
        setWorldModel(worldModel.turned(radians, about: 0))
    }

    /// Rotate subsequent 3D geometry by `radians` about the world y-axis.
    func rotateY(_ radians: Double) {
        setWorldModel(worldModel.turned(radians, about: 1))
    }

    /// Rotate subsequent 3D geometry by `radians` about the world z-axis.
    func rotateZ(_ radians: Double) {
        setWorldModel(worldModel.turned(radians, about: 2))
    }

    /// Rotate subsequent 3D geometry by `radians` about an arbitrary `axis`
    /// (need not be unit length). A no-op for a zero-length axis.
    func rotate(_ radians: Double, axis: Vector3) {
        let a = axis.normalized
        guard a.lengthSquared > 0 else { return }
        setWorldModel(worldModel * Drawer.rotation3(radians, axis: a))
    }

    /// Compose an arbitrary 4x4 `matrix` onto subsequent 3D geometry, for a
    /// transform that arrives whole (a streamed anchor, a joint pose, a scene
    /// node) rather than as separate translate/rotate/scale steps.
    func transform(_ matrix: simd_float4x4) {
        setWorldModel(worldModel * Drawer.doubled(matrix))
    }

    /// Draw a capsule spanning `from` to `to` end to end, its round tips on the
    /// two points (the straight section shortens by the radius at each end), the
    /// solid way to draw a bone or strut between two 3D points.
    func drawCapsule(from: Vector3, to: Vector3, radius: Double, segments: Int, rings: Int) {
        let d = to - from
        let length = d.length
        guard length > 1e-9, radius > 0 else { return }
        let saved = worldModel
        let savedIdentity = worldIsIdentity
        defer { setWorldModel(saved, isIdentity: savedIdentity) }
        translate((from + to) * 0.5)
        // Turn the capsule's y axis onto the segment's direction.
        let dir = d / length
        let up = Vector3(0, 1, 0)
        let axis = up.cross(dir)
        if axis.lengthSquared > 1e-12 {
            rotate(acos(max(-1, min(1, up.dot(dir)))), axis: axis)
        } else if dir.y < 0 {
            rotateX(.pi)
        }
        let height = max(0, length - radius * 2)
        drawMeshPrimitive(.capsule(radius: radius, height: height),
                          mesh: .capsule(radius: radius, height: height,
                                         segments: segments, rings: rings))
    }

    /// Scale subsequent 3D geometry by `(x, y, z)` per axis.
    func scale(_ x: Double, _ y: Double, _ z: Double) {
        setWorldModel(worldModel.scaled(x, y, z))
    }

    /// Scale subsequent 3D geometry by per-axis `factors`. Uniform scale is
    /// `scale(Vector3(s, s, s))`.
    func scale(_ factors: Vector3) {
        scale(factors.x, factors.y, factors.z)
    }

    // MARK: Symmetry replication

    /// Run `body` (one primitive's emission into a single open batch) and then
    /// append a fold-transformed copy of everything it recorded, once per
    /// remaining symmetry fold. The copies transform the recorded canvas-space
    /// vertices directly; a fold is rigid, so the screen-space quantities baked
    /// into them (fringe AA coverage, flattening density, stroke width) stay
    /// exact, and the copies extend the batch the body opened, so draw order and
    /// pipeline selection are untouched. The body must emit into one batch kind:
    /// wrap a primitive's fill section and its stroke section separately (a
    /// stroke funnel reached *inside* a wrapped body passes through untouched;
    /// see `isReplicating`). SDF instances and combinator groups replicate at
    /// their own append sites instead (a matrix column rewrite, cheaper than a
    /// range copy).
    func replicated(_ body: () -> Void) {
        guard let folds = symmetryFolds, !isReplicating else { body(); return }
        isReplicating = true
        let vertexStart = vertices.count
        let imageStart = imageVertices.count
        let glyphStart = glyphVertices.count
        let sourceStart = webSources.count
        body()
        isReplicating = false
        let vertexEnd = vertices.count
        Drawer.replicate(&vertices, from: vertexStart, folds: folds)
        Drawer.replicate(&imageVertices, from: imageStart, folds: folds)
        Drawer.replicate(&glyphVertices, from: glyphStart, folds: folds)
        // A source the body recorded has a copy per fold too: the same points
        // under the fold composed onto its transform, covering the vertices the
        // copy above appended for it.
        if recordsWebSources, webSources.count > sourceStart {
            let recorded = Array(webSources[sourceStart...])
            let span = vertexEnd - vertexStart
            for (k, fold) in folds.dropFirst().enumerated() {
                let shift = (k + 1) * span
                for source in recorded {
                    var copy = source
                    copy.transform = fold * (source.transform ?? matrix_identity_float3x3)
                    copy.vertexRange = (source.vertexRange.lowerBound + shift) ..< (source.vertexRange.upperBound + shift)
                    webSources.append(copy)
                }
            }
        }
    }

    /// Append a fold-transformed copy of `array[start...]` per remaining fold
    /// (the first fold is the identity: the primary copy, already recorded).
    private static func replicate(_ array: inout [OllinVertex], from start: Int,
                                  folds: [matrix_float3x3]) {
        let end = array.count
        guard end > start else { return }
        array.reserveCapacity(end + (end - start) * (folds.count - 1))
        for fold in folds.dropFirst() {
            for i in start..<end {
                var v = array[i]
                let p = fold * SIMD3<Float>(v.position.x, v.position.y, 1)
                v.position = SIMD2<Float>(p.x, p.y)
                array.append(v)
            }
        }
    }

    /// The textured-quad twin of the vertex replicate above (image and glyph
    /// quads share `OllinImageVertex`; uv and tint copy through unchanged).
    private static func replicate(_ array: inout [OllinImageVertex], from start: Int,
                                  folds: [matrix_float3x3]) {
        let end = array.count
        guard end > start else { return }
        array.reserveCapacity(end + (end - start) * (folds.count - 1))
        for fold in folds.dropFirst() {
            for i in start..<end {
                var v = array[i]
                let p = fold * SIMD3<Float>(v.position.x, v.position.y, 1)
                v.position = SIMD2<Float>(p.x, p.y)
                array.append(v)
            }
        }
    }

    /// Save the current transform and style (fill/stroke/weight).
    func pushState() {
        stateStack.append(SavedState(transform: transform, transformIsIdentity: transformIsIdentity,
                                     worldModel: worldModel, worldIsIdentity: worldIsIdentity,
                                     modelMatrix: modelMatrix, modelIsIdentity: modelIsIdentity,
                                     measuredFrom: worldOrigin,
                                     fillPaint: fillPaint, strokePaint: strokePaint,
                                     strokeSet: strokeSet,
                                     strokeWidth: strokeWidth, pointDiameter: pointDiameter,
                                     marker: marker, hollowWidth: hollowWidth,
                                     strokeAlignment: strokeAlignment,
                                     strokeJoinStyle: strokeJoinStyle,
                                     strokeCapStyle: strokeCapStyle,
                                     strokeProfileShape: strokeProfileShape,
                                     strokeOpacityShape: strokeOpacityShape,
                                     strokePaceShape: strokePaceShape,
                                     strokeBrushShape: strokeBrushShape,
                                     strokeMediumShape: strokeMediumShape,
                                     fillMediumShape: fillMediumShape,
                                     strokeDashPattern: strokeDashPattern,
                                     strokeDashUnitsMode: strokeDashUnitsMode,
                                     strokeUnitsMode: strokeUnitsMode,
                                     currentMaterial: currentMaterial,
                                     wireframeEnabled: wireframeEnabled,
                                     featureEdgeAngle: featureEdgeAngle,
                                     currentMatcap: currentMatcap,
                                     currentFont: currentFont, textPixelSize: textPixelSize,
                                     textAlignH: textAlignH, textAlignV: textAlignV,
                                     textRenderMode: textRenderMode,
                                     textWritingDirection: textWritingDirection,
                                     textJustifies: textJustifies,
                                     textHangsPunctuation: textHangsPunctuation,
                                     tintColor: tintColor,
                                     imageSamplingMode: imageSamplingMode,
                                     currentBlend: currentBlend,
                                     currentDepth: currentDepth,
                                     symmetryFolds: symmetryFolds,
                                     lightState: lightState))
    }

    /// Restore the most recently pushed transform and style. No-op if unbalanced.
    func popState() {
        guard let s = stateStack.popLast() else { return }
        transform = s.transform
        transformIsIdentity = s.transformIsIdentity
        if s.measuredFrom == worldOrigin {
            worldModel = s.worldModel
            worldIsIdentity = s.worldIsIdentity
            modelMatrix = s.modelMatrix
            modelIsIdentity = s.modelIsIdentity
        } else {
            setWorldModel(s.worldModel, isIdentity: s.worldIsIdentity)
        }
        fillPaint = s.fillPaint
        strokePaint = s.strokePaint
        strokeSet = s.strokeSet
        strokeWidth = s.strokeWidth
        pointDiameter = s.pointDiameter
        marker = s.marker
        hollowWidth = s.hollowWidth
        strokeAlignment = s.strokeAlignment
        strokeJoinStyle = s.strokeJoinStyle
        strokeCapStyle = s.strokeCapStyle
        strokeProfileShape = s.strokeProfileShape
        strokeOpacityShape = s.strokeOpacityShape
        strokePaceShape = s.strokePaceShape
        strokeBrushShape = s.strokeBrushShape
        strokeMediumShape = s.strokeMediumShape
        fillMediumShape = s.fillMediumShape
        strokeDashPattern = s.strokeDashPattern
        strokeDashUnitsMode = s.strokeDashUnitsMode
        strokeUnitsMode = s.strokeUnitsMode
        currentMaterial = s.currentMaterial
        wireframeEnabled = s.wireframeEnabled
        featureEdgeAngle = s.featureEdgeAngle
        currentMatcap = s.currentMatcap
        currentFont = s.currentFont
        textPixelSize = s.textPixelSize
        textAlignH = s.textAlignH
        textAlignV = s.textAlignV
        textRenderMode = s.textRenderMode
        textWritingDirection = s.textWritingDirection
        textJustifies = s.textJustifies
        textHangsPunctuation = s.textHangsPunctuation
        tintColor = s.tintColor
        imageSamplingMode = s.imageSamplingMode
        currentBlend = s.currentBlend
        currentDepth = s.currentDepth
        symmetryFolds = s.symmetryFolds
        lightState = s.lightState
    }

    // MARK: Batches

    // Collection-call sugar over the single-shape primitives: one Swift call
    // emits the whole array. The current fill/stroke/transform applies to every
    // shape (vary them per shape with the single-shape calls in a loop instead).
    // Each shape is still its own instanced quad, so the array draws at the same
    // per-shape cost as the loop it replaces.

    /// Draw every circle in `circles`.
    func drawCircles(_ circles: [Circle]) {
        for c in circles { drawCircle(c.center.x, c.center.y, c.radius) }
    }

    /// Draw a circle of the same `radius` at each center in `centers`.
    func drawCircles(_ centers: [Vector2], radius: Double) {
        for c in centers { drawCircle(c.x, c.y, radius) }
    }

    /// Draw a `pointSize` marker at each point in `points`.
    func drawPoints(_ points: [Vector2]) {
        for p in points { drawPoint(p.x, p.y) }
    }

    /// Draw a marker of the same `size` at each point in `points`.
    func drawPoints(_ points: [Vector2], size: Double) {
        for p in points { drawPoint(p.x, p.y, size) }
    }

    /// Draw every rectangle in `rectangles`, each with the same `cornerRadius`.
    func drawRects(_ rectangles: [Rectangle], cornerRadius: Double = 0) {
        for r in rectangles { drawRect(r, cornerRadius: cornerRadius) }
    }
    func drawRects(_ rectangles: [Rectangle], cornerRadii: CornerRadii) {
        for r in rectangles { drawRect(r, cornerRadii: cornerRadii) }
    }
}

extension Color {
    /// GPU vertex-color representation.
    var simd4: SIMD4<Float> {
        SIMD4<Float>(Float(red), Float(green), Float(blue), Float(alpha))
    }
}

extension Vector2 {
    /// GPU-boundary representation: components narrowed to `Float`. Mirrors
    /// `Color.simd4`; the renderer's vertices are `SIMD2<Float>` positions.
    var simd2: SIMD2<Float> {
        SIMD2<Float>(Float(x), Float(y))
    }
}

// MARK: - What the drawer holds

extension Drawer {
    /// What the drawer keeps from one frame to the next, counted by kind, the
    /// drawer's half of `MetalRenderer.census`: the caches a long run could
    /// grow, and the stacks a frame should leave empty.
    var census: [String: Int] {
        [
            "bakedGradients": bakedGradients.count,
            "oceanAmplitudes": oceanAmplitudes.count,
            "moverHistory": moverHistory.count,
            "instancedMoverHistory": instancedMoverHistory.count,
            "drawerNotes": drawerNotes.count,
            "batchRecordingNotes": batchRecordingNotes.count,
            "stateStack": stateStack.count,
            "targetStack": targetStack.count,
            "clipStack": clipStack.count,
        ]
    }
}
