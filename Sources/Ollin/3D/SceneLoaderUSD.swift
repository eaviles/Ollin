import Foundation
import simd

// The USD leg of structure-preserving scene import, read natively: one
// `USDStage` parse serves the whole `Scene`. The node tree keeps the file's
// authored child order and every node carries real per-prim identity
// (`sourceIndex`, assigned depth-first in authored order), which is what
// animation and skinning tracks bind by. Meshes rebuild from their authored
// data (points kept indexed where attributes allow, expanded per face corner
// when normals or texture coordinates are faceVarying or per-face), materials
// read the bound preview surface spec-correctly (linear colors re-encoded to
// sRGB, textures resolved through the package or the file's folder), cameras
// resolve from their prims' authored attributes, and the UsdLux lights, the
// baked transform animation, and the UsdSkel deforming tier come from the same
// parse (`SceneLoaderUSDLights` / `SceneLoaderUSDAnimation` /
// `SceneLoaderUSDSkinning`).
//
// The reading envelope is the parser core's: flattened single layers and
// self-contained packages. Schema semantics honored here: `visibility =
// "invisible"` hides a subtree (nodes stay, nothing renders or images),
// a `guide` or `proxy` purpose skips rendering for its subtree, Scope prims
// arrive as plain grouping nodes, and material/shader/skel-support prims
// (Material, Shader, NodeGraph, Skeleton, SkelAnimation, BlendShape,
// GeomSubset) are consumed by their own resolution passes rather than
// becoming nodes. `upAxis` and `metersPerUnit` are deliberately *not*
// applied: a scene arrives in its author's own units and orientation, the
// `loadMesh` contract. A subdivision-surface mesh draws its control cage
// (refine one yourself with `mesh.subdivided(_:)` when the smooth limit
// matters).

extension Scene {

    /// Read a USD file's default layer with structure kept: the node tree in
    /// authored order (names, local transforms, per-node meshes in node-local
    /// space, per-prim identity), the authored cameras and UsdLux lights
    /// resolved through their prims' world transforms, the authored transform
    /// animation, and the UsdSkel deforming tier. Returns `nil` when the file
    /// can't be parsed or holds no prims at all.
    static func loadUSDScene(_ url: URL) -> Scene? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return loadUSDScene(data: data, fileURL: url)
    }

    /// The scene in the bytes of a USD file, with the assets it names resolved
    /// beside `fileURL`: the half of `loadUSDScene(_:)` that reads no file.
    static func loadUSDScene(data: Data, fileURL url: URL) -> Scene? {
        guard let opened = try? USDStage.open(data: data),
              !opened.stage.prims.isEmpty else { return nil }
        let stage = opened.stage

        var build = USDBuild(stage: stage, assets: USDAssetStore(fileURL: url, opened: opened))
        var scene = Scene(nodes: buildNodes(stage.prims, build: &build))
        Scene.normalizeLightSpecs(in: &scene.nodes)

        // The stage's one animation: baked xformOp tracks plus the SkelAnimation
        // channels, every track bound by prim identity. Each animated prim's
        // rest pose (the decomposed op stack at rest) installs as its node's
        // TRS base, the field `apply` requires. Skeleton subtrees append after
        // the tree nodes, their joints numbered past every prim index.
        var tracks: [SceneAnimation.Track] = []
        var duration = 0.0
        if let baked = resolveUSDAnimation(stage) {
            for entry in baked.entries {
                guard let index = build.indexOfPath[entry.path] else { continue }
                _ = Scene.withNode(sourceIndex: index, in: &scene.nodes) { $0.trs = entry.rest }
                var track = entry.track
                track.nodeIndex = index
                tracks.append(track)
            }
            duration = baked.duration
        }
        let skel = resolveUSDSkinning(stage, into: &scene, indexOfPath: build.indexOfPath,
                                      firstJointIndex: build.nextIndex)
        tracks += skel.tracks
        duration = Swift.max(duration, skel.duration)
        if !tracks.isEmpty {
            scene.animations = [SceneAnimation(name: "", duration: duration, tracks: tracks)]
        }
        let physics = resolveUSDPhysics(stage)
        if !physics.isEmpty { scene.physicsDescription = physics }
        attachUSDTangents(in: &scene.nodes)
        return scene
    }

    /// Generate tangents for every normal-mapped mesh in the tree: USD has no
    /// standard authored-tangent attribute (glTF's `TANGENT`), so a mesh whose
    /// bound preview surface connects a normal map gets the MikkTSpace basis
    /// over its own uvs, the `loadGLTF` rule. Runs after the skinning pass so
    /// the one guard can see everything, and it's glTF's guard verbatim:
    /// generation may *split* a vertex at a mirrored-UV seam, and a node's
    /// skin/morph/part arrays all follow the vertex order, so a splitting result
    /// is accepted only when nothing else is aligned to it (a model that loses
    /// the map this way still draws, with its geometry normals and a one-time
    /// note at draw).
    private static func attachUSDTangents(in nodes: inout [SceneNode]) {
        Scene.mutateAll(&nodes) { attachUSDTangents(to: &$0) }
    }

    private static func attachUSDTangents(to node: inout SceneNode) {
        guard let mesh = node.mesh, mesh.tangents.count != mesh.positions.count,
              !mesh.uvs.isEmpty,
              mesh.material?.normalTexture != nil || mesh.material?.heightTexture != nil
                  || node.meshParts.contains(where: {
                      $0.material?.normalTexture != nil || $0.material?.heightTexture != nil
                  }) else { return }
        let generated = mesh.generatingTangents()
        let hasAligned = node.skinIndex != nil || !node.vertexJoints.isEmpty
            || !node.morphTargets.isEmpty || !node.meshParts.isEmpty
        if generated.positions.count == mesh.positions.count || !hasAligned {
            node.mesh = generated
        }
    }

    // MARK: - The walk

    /// Prim types that never become scene nodes: each is consumed by its own
    /// resolution pass (materials by the mesh read, Skeleton by the skinning
    /// pass, which synthesizes the real joint subtree).
    private static let usdNonNodeTypes: Set<String> = [
        "Material", "Shader", "NodeGraph", "Skeleton", "SkelAnimation",
        "BlendShape", "GeomSubset",
    ]

    private struct USDBuild {
        var stage: USDStage
        var assets: USDAssetStore
        /// Every built node's identity, keyed by its prim's absolute path.
        var indexOfPath: [String: Int] = [:]
        /// The next identity to assign; after the walk, the floor for the
        /// skinning pass's synthesized joint indices.
        var nextIndex = 0
        /// Resolved materials by material prim path (decoding a texture twice
        /// would be wasteful; `nil` records a material that resolved to nothing).
        var materials: [String: MeshMaterial?] = [:]
    }

    /// The prims as `SceneNode`s, depth-first: identity assigned in authored
    /// order, children in authored order, the mesh built when a prim is a
    /// renderable Mesh. `hidden` carries an ancestor's `visibility =
    /// "invisible"` (nothing under it renders or images); `renderSkipped` adds
    /// the `guide`/`proxy` purpose (meshes and lights skip, cameras still
    /// resolve). Both inherit down the subtree, the schema's pruning rules.
    private static func buildNodes(_ prims: [USDPrim], build: inout USDBuild) -> [SceneNode] {
        // Walked with a stack of its own, in the order a depth-first walk
        // takes, so every prim keeps the index it has always had; the nodes
        // are then put together children first. Nothing recurses while
        // holding a node: a node is a large value, and a recursion that builds
        // one per level takes about twenty kilobytes of stack a level in a
        // debug build, so a stage twenty-six deep would fill a background
        // thread's half megabyte.
        struct Pending { var node: SceneNode; var children: [Int] = [] }
        var pending: [Pending] = []
        var roots: [Int] = []
        var stack: [(prim: USDPrim, parentPath: String, parent: simd_double4x4,
                     hidden: Bool, renderSkipped: Bool, owner: Int?)] = prims.reversed().map {
            ($0, "", matrix_identity_double4x4, false, false, nil)
        }
        while let item = stack.popLast() {
            guard let made = node(for: item.prim, parentPath: item.parentPath, parent: item.parent,
                                  hidden: item.hidden, renderSkipped: item.renderSkipped,
                                  build: &build) else { continue }
            let id = pending.count
            pending.append(Pending(node: made.node))
            if let owner = item.owner { pending[owner].children.append(id) } else { roots.append(id) }
            for child in item.prim.children.reversed() {
                stack.append((child, made.path, made.world, made.hidden, made.renderSkipped, id))
            }
        }
        // A prim's children always follow it, so walking back from the end
        // finishes every child before its parent takes it.
        for id in pending.indices.reversed() where !pending[id].children.isEmpty {
            pending[id].node.children = pending[id].children.map { pending[$0].node }
        }
        return roots.map { pending[$0].node }
    }

    /// One prim's node, without its children, and what its children inherit:
    /// its path, its world transform, and whether it is hidden or not drawn.
    /// `nil` for a prim that is not a node (a class, a material, a shader).
    private static func node(for prim: USDPrim, parentPath: String, parent: simd_double4x4,
                             hidden: Bool, renderSkipped: Bool, build: inout USDBuild)
        -> (node: SceneNode, path: String, world: simd_double4x4, hidden: Bool, renderSkipped: Bool)? {
        guard prim.specifier != .class, !usdNonNodeTypes.contains(prim.typeName) else {
            return nil
        }
        let path = parentPath + "/" + prim.name
        let (composed, resets) = prim.localXform()
        // A `!resetXformStack!` prim discards its inherited stack; the tree
        // still composes parents, so bake the discard into the local matrix.
        let local = resets ? parent.inverse * composed : composed
        let world = resets ? composed : parent * local

        let hidden = hidden
            || prim.attribute("visibility")?.authoredValue?.usdToken == "invisible"
        var renderSkipped = renderSkipped || hidden
        if let purpose = prim.attribute("purpose")?.authoredValue?.usdToken,
           purpose == "guide" || purpose == "proxy" {
            renderSkipped = true
        }

        var mesh: Mesh?
        var meshParts: [SceneMeshPart] = []
        if prim.typeName == "Mesh", !renderSkipped {
            // A deforming mesh must keep the authored points indexed: every
            // skel primvar and blend-shape offset is authored against them.
            let base = resolveUSDMaterial(for: prim, build: &build)
            let subsets = usdMaterialSubsets(of: prim, base: base, build: &build)
            if let built = buildUSDMesh(prim, keepIndexed: prim.isSkelDeforming,
                                        material: base, subsets: subsets) {
                mesh = built.mesh
                meshParts = built.parts
            }
        }

        let index = build.nextIndex
        build.nextIndex += 1
        build.indexOfPath[path] = index

        var node = SceneNode(name: prim.name, mesh: mesh, children: [],
                             localTransform: f4x4(local), sourceIndex: index)
        if let mesh, !meshParts.isEmpty {
            node.meshParts = meshParts
            node.partsVertexCount = mesh.positions.count
        }
        // Cameras and lights follow their nodes: the projection / emission
        // halves attach here and the pose resolves from the node's world
        // transform on every `cameras` / `lights` read.
        if prim.typeName == "Camera", !hidden {
            node.cameraSpec = usdCameraSpec(prim)
        }
        if usdLightTypeNames.contains(prim.typeName), !renderSkipped {
            node.lightSpec = usdLightSpec(prim)
        }
        return (node, path, world, hidden, renderSkipped)
    }

    /// Mutate the first node carrying `sourceIndex` (depth-first), in place.
    @discardableResult
    static func withNode(sourceIndex: Int, in nodes: inout [SceneNode],
                         _ body: (inout SceneNode) -> Void) -> Bool {
        mutateFirst(in: &nodes, where: { $0.sourceIndex == sourceIndex }, body)
    }

    // MARK: - Cameras

    /// A camera prim's authored projection as a node-local spec: field of view
    /// from focal length over vertical aperture (both spelled in the same
    /// tenth-of-unit scale, so only the ratio matters), an orthographic
    /// aperture in tenths of a world unit, near/far from `clippingRange`. A lens
    /// whose window is slid to one side comes in as a measured one, the only
    /// projection with a middle that can be off center.
    /// Schema defaults apply; the pose resolves later from the node's world
    /// transform.
    private static func usdCameraSpec(_ prim: USDPrim) -> SceneCameraSpec {
        var near = 1.0
        var far = 1_000_000.0
        if case .tuple(let clip)? = prim.attribute("clippingRange")?.authoredValue,
           clip.count == 2 {
            near = clip[0]
            far = clip[1]
        }
        // An eye of a stereo pair this library wrote: its window is slid on top of
        // whatever the lens itself does, so that part is taken off again.
        let lateral = prim.attribute("ollin:stereoLateral")?.authoredValue?.usdScalar ?? 0
        let convergence = prim.attribute("ollin:stereoConvergence")?.authoredValue?.usdScalar ?? 0
        let isEye = lateral != 0 && lateral.isFinite && convergence > 0 && convergence.isFinite
        let projection: Camera3D.Projection
        if prim.attribute("projection")?.authoredValue?.usdToken == "orthographic" {
            let aperture = prim.attribute("verticalAperture")?.authoredValue?.usdScalar ?? 15.2908
            projection = .orthographic(height: aperture / 10)
        } else {
            let focal = prim.attribute("focalLength")?.authoredValue?.usdScalar ?? 50
            let aperture = prim.attribute("verticalAperture")?.authoredValue?.usdScalar ?? 15.2908
            let across = prim.attribute("horizontalAperture")?.authoredValue?.usdScalar ?? 20.955
            var slideX = prim.attribute("horizontalApertureOffset")?.authoredValue?.usdScalar ?? 0
            var isMeasured = false
            if case .bool(true)? = prim.attribute("ollin:measuredLens")?.authoredValue { isMeasured = true }
            // A plain lens has nothing under the lean, only the rounding of the numbers.
            if isEye { slideX = isMeasured ? slideX + focal * lateral / convergence : 0 }
            let slideY = prim.attribute("verticalApertureOffset")?.authoredValue?.usdScalar ?? 0
            if isMeasured || slideX != 0 || slideY != 0, let lens = usdLens(focal: focal, across: across, down: aperture,
                                                              slideX: slideX, slideY: slideY) {
                projection = .intrinsic(lens)
            } else {
                let fov = focal > 0 && aperture > 0 ? 2 * atan(aperture / (2 * focal)) : 0.7
                projection = .perspective(fieldOfView: fov)
            }
            if !(near > 0) { near = 1e-4 }
        }
        return SceneCameraSpec(projection: projection, near: near, far: far,
                               stereoLateral: isEye ? lateral : 0, stereoConvergence: isEye ? convergence : 0)
    }

    /// A film back and a focal length as a lens measured in pixels, on a picture
    /// of the film back's own shape. `nil` for numbers no lens has.
    private static func usdLens(focal: Double, across: Double, down: Double,
                                slideX: Double, slideY: Double) -> CameraIntrinsics? {
        guard focal > 0, across > 0, down > 0,
              [focal, across, down, slideX, slideY].allSatisfy({ $0.isFinite }) else { return nil }
        let height = 4096
        guard let width = (across / down * Double(height)).int(rounded: .toNearestOrAwayFromZero),
              (1...1_000_000).contains(width) else { return nil }
        let w = Double(width), h = Double(height)
        return CameraIntrinsics(fx: focal * w / across, fy: focal * h / down,
                                cx: w / 2 - slideX * w / across, cy: h / 2 + slideY * h / down,
                                width: width, height: height)
    }

    // MARK: - Meshes

    /// One material-binding GeomSubset resolved for the mesh build: the
    /// authored face indices and the material those faces use.
    struct USDMaterialSubset {
        var faces: [Int]
        var material: MeshMaterial?
    }

    /// A Mesh prim's geometry from its authored data. The indexed form keeps
    /// the authored points (vertex-interpolated normals and texture
    /// coordinates honored, anything else smoothed or dropped); the general
    /// form expands per face corner when normals or `primvars:st` are
    /// faceVarying or per-face, so those looks survive. Faces
    /// fan-triangulate in authored winding (reversed under a `leftHanded`
    /// orientation); a face with a bad index is skipped whole rather than
    /// mis-wound. `subsets` partitions the faces into per-material `parts`
    /// (first claim wins on an overlap; faces no subset names keep the mesh's
    /// own `material` as the remainder part), empty when the mesh authored
    /// none or no subset claims a face. Returns `nil` when the geometry is
    /// unreadable.
    static func buildUSDMesh(_ prim: USDPrim, keepIndexed: Bool, material: MeshMaterial?,
                             subsets: [USDMaterialSubset] = [])
        -> (mesh: Mesh, parts: [SceneMeshPart])? {
        guard let pointsFlat = prim.attribute("points")?.authoredValue?.usdFlatTuples(arity: 3),
              case .intArray(let counts)? = prim.attribute("faceVertexCounts")?.authoredValue,
              case .intArray(let rawIndices)? = prim.attribute("faceVertexIndices")?.authoredValue
        else { return nil }
        let pointCount = pointsFlat.count / 3
        guard pointCount > 0 else { return nil }
        var points = [Vector3]()
        points.reserveCapacity(pointCount)
        for i in 0..<pointCount {
            points.append(Vector3(pointsFlat[i * 3], pointsFlat[i * 3 + 1], pointsFlat[i * 3 + 2]))
        }
        let leftHanded = prim.attribute("orientation")?.authoredValue?.usdToken == "leftHanded"
        // A face of fewer than no corners is not a face, and it would walk the
        // reading back over the faces before it, so a mesh that has one (or
        // corners past counting) is unreadable. A face of one or two corners is
        // only skipped below.
        var cornerCount = 0
        for count in counts {
            guard count >= 0 else { return nil }
            let (sum, overflow) = cornerCount.addingReportingOverflow(Int(count))
            guard !overflow else { return nil }
            cornerCount = sum
        }
        let faceCount = counts.count

        // `primvars:normals` wins over `normals` when both are authored (the
        // schema's precedence); normals default to vertex interpolation.
        let normalsAttr = prim.attribute("primvars:normals") ?? prim.attribute("normals")
        let normalsSpec = USDPrimvarSpec(normalsAttr, indices: nil, arity: 3,
                                         defaultInterpolation: .vertex, pointCount: pointCount,
                                         cornerCount: cornerCount, faceCount: faceCount)
        let stSpec = USDPrimvarSpec(prim.attribute("primvars:st"),
                                    indices: prim.attribute("primvars:st:indices"), arity: 2,
                                    defaultInterpolation: nil, pointCount: pointCount,
                                    cornerCount: cornerCount, faceCount: faceCount)

        // Material-binding subsets assign each authored face a part slot
        // (first claim wins on an overlap, out-of-range face indices are
        // ignored); the faces no subset claims form a remainder slot using
        // the mesh's own material. No claimed face at all means no parts:
        // the mesh draws whole, exactly the subset-less path.
        var slotOfFace: [Int]?
        var partMaterials: [MeshMaterial?] = []
        if !subsets.isEmpty {
            var assignment = [Int](repeating: -1, count: faceCount)
            var claimed = false
            for (s, subset) in subsets.enumerated() {
                for f in subset.faces where f >= 0 && f < faceCount && assignment[f] == -1 {
                    assignment[f] = s
                    claimed = true
                }
            }
            if claimed {
                partMaterials = subsets.map(\.material)
                if assignment.contains(-1) {
                    let remainder = subsets.count
                    partMaterials.append(material)
                    for i in assignment.indices where assignment[i] == -1 {
                        assignment[i] = remainder
                    }
                }
                slotOfFace = assignment
            }
        }

        // Per-corner and per-face data can't be stored on shared vertices; expand
        // unless the mesh must stay indexed (the deforming form, where such a
        // set drops instead).
        let expand = !keepIndexed && (normalsSpec?.needsExpansion == true
            || stSpec?.needsExpansion == true)
        let built = expand
            ? expandedUSDMesh(points: points, counts: counts, rawIndices: rawIndices,
                              leftHanded: leftHanded, normalsSpec: normalsSpec, stSpec: stSpec,
                              material: material, slotOfFace: slotOfFace,
                              slotCount: partMaterials.count)
            : indexedUSDMesh(points: points, counts: counts, rawIndices: rawIndices,
                             leftHanded: leftHanded, normalsSpec: normalsSpec, stSpec: stSpec,
                             material: material, slotOfFace: slotOfFace,
                             slotCount: partMaterials.count)
        guard let built else { return nil }
        // A slot whose faces all skipped (bad indices) contributes nothing.
        let parts = zip(built.partIndices, partMaterials)
            .filter { !$0.0.isEmpty }
            .map { SceneMeshPart(indices: $0.0, material: $0.1) }
        return (built.mesh, parts)
    }

    /// The indexed form: the mesh on its authored points.
    private static func indexedUSDMesh(points: [Vector3], counts: [Int64],
                                       rawIndices: [Int64], leftHanded: Bool,
                                       normalsSpec: USDPrimvarSpec?, stSpec: USDPrimvarSpec?,
                                       material: MeshMaterial?, slotOfFace: [Int]?,
                                       slotCount: Int)
        -> (mesh: Mesh, partIndices: [[UInt32]])? {
        let pointCount = points.count
        var indices: [UInt32] = []
        var partIndices = [[UInt32]](repeating: [], count: slotCount)
        var cursor = 0
        var faceIndex = -1
        for count in counts {
            faceIndex += 1
            let c = Int(count)
            defer { cursor += c }
            guard c >= 3, cursor + c <= rawIndices.count else { continue }
            let face = Array(rawIndices[cursor..<(cursor + c)])
            guard face.allSatisfy({ $0 >= 0 && $0 < pointCount }) else { continue }
            let slot = slotOfFace?[faceIndex]
            for k in 1..<(c - 1) {
                let i0 = UInt32(face[0])
                let i1 = UInt32(face[leftHanded ? k + 1 : k])
                let i2 = UInt32(face[leftHanded ? k : k + 1])
                indices += [i0, i1, i2]
                if let slot { partIndices[slot] += [i0, i1, i2] }
            }
        }
        guard !indices.isEmpty else { return nil }

        var normals = [Vector3](repeating: .zero, count: pointCount)
        if let spec = normalsSpec, spec.interpolation == .vertex {
            for i in 0..<pointCount {
                normals[i] = unitNormal(spec.element(at: i))
            }
        } else {
            Mesh.smoothNormals(into: &normals, positions: points, indices: indices,
                               vertexRange: 0..<pointCount)
        }

        var uvs: [Vector2] = []
        if let spec = stSpec, spec.interpolation == .vertex {
            for i in 0..<pointCount { uvs.append(uv(spec.element(at: i))) }
        }
        return (Mesh(positions: points, normals: normals, indices: indices,
                     uvs: uvs, material: material), partIndices)
    }

    /// The expanded form: one vertex per face corner, so per-corner and
    /// per-face attributes land exactly.
    private static func expandedUSDMesh(points: [Vector3], counts: [Int64],
                                        rawIndices: [Int64], leftHanded: Bool,
                                        normalsSpec: USDPrimvarSpec?, stSpec: USDPrimvarSpec?,
                                        material: MeshMaterial?, slotOfFace: [Int]?,
                                        slotCount: Int)
        -> (mesh: Mesh, partIndices: [[UInt32]])? {
        let pointCount = points.count
        var positions: [Vector3] = []
        var normals: [Vector3] = []
        var uvs: [Vector2] = []
        var indices: [UInt32] = []
        var partIndices = [[UInt32]](repeating: [], count: slotCount)
        var haveAllNormals = normalsSpec != nil
        var haveAllUVs = stSpec != nil

        // Attribute element for one corner: by corner, point, face, or the
        // shared constant, per the spec's interpolation.
        func element(_ spec: USDPrimvarSpec, corner: Int, point: Int, face: Int) -> [Double]? {
            switch spec.interpolation {
            case .faceVarying: spec.element(at: corner)
            case .vertex: spec.element(at: point)
            case .uniform: spec.element(at: face)
            case .constant: spec.element(at: 0)
            }
        }

        var cursor = 0
        var faceIndex = -1
        for count in counts {
            faceIndex += 1
            let c = Int(count)
            let base = cursor
            defer { cursor += c }
            guard c >= 3, base + c <= rawIndices.count else { continue }
            let face = Array(rawIndices[base..<(base + c)])
            guard face.allSatisfy({ $0 >= 0 && $0 < pointCount }) else { continue }

            let first = UInt32(positions.count)
            for k in 0..<c {
                let point = Int(face[k])
                positions.append(points[point])
                if let spec = normalsSpec,
                   let n = element(spec, corner: base + k, point: point, face: faceIndex) {
                    normals.append(unitNormal(n))
                } else {
                    normals.append(.zero)
                    haveAllNormals = false
                }
                if let spec = stSpec,
                   let t = element(spec, corner: base + k, point: point, face: faceIndex) {
                    uvs.append(uv(t))
                } else {
                    uvs.append(.zero)
                    haveAllUVs = false
                }
            }
            let slot = slotOfFace?[faceIndex]
            for k in 1..<(c - 1) {
                let i0 = first
                let i1 = first + UInt32(leftHanded ? k + 1 : k)
                let i2 = first + UInt32(leftHanded ? k : k + 1)
                indices += [i0, i1, i2]
                if let slot { partIndices[slot] += [i0, i1, i2] }
            }
        }
        guard !indices.isEmpty else { return nil }
        if !haveAllNormals {
            // No shared vertices to smooth across, so this is the flat-facet
            // fallback, the honest look for a mesh authored without normals.
            Mesh.smoothNormals(into: &normals, positions: positions, indices: indices,
                               vertexRange: 0..<positions.count)
        }
        return (Mesh(positions: positions, normals: normals, indices: indices,
                     uvs: haveAllUVs ? uvs : [], material: material), partIndices)
    }

    private static func unitNormal(_ c: [Double]?) -> Vector3 {
        guard let c, c.count == 3 else { return .unitY }
        let v = Vector3(c[0], c[1], c[2])
        return v.lengthSquared > 1e-12 ? v.normalized : .unitY
    }

    /// A texture coordinate flipped to the top-left convention.
    private static func uv(_ c: [Double]?) -> Vector2 {
        guard let c, c.count == 2 else { return .zero }
        return Vector2(c[0], 1 - c[1])
    }

    // MARK: - Materials

    /// The mesh's bound preview surface resolved spec-correctly: a connected
    /// `UsdUVTexture` becomes the material's texture (its file read through
    /// the package or the layer's folder), a `diffuseColor` value re-encodes
    /// linear to sRGB (the treatment every loader's authored color gets), and
    /// a mesh with no binding falls back to its first `displayColor`. Nil
    /// when none of those are authored.
    private static func resolveUSDMaterial(for prim: USDPrim,
                                           build: inout USDBuild) -> MeshMaterial? {
        if let bound = boundMaterial(of: prim, build: &build) { return bound }
        if let flat = prim.attribute("primvars:displayColor")?.authoredValue?
            .usdFlatTuples(arity: 3), flat.count >= 3 {
            return MeshMaterial(baseColor: encodedColor(flat[0], flat[1], flat[2]))
        }
        return nil
    }

    /// The material bound to `prim` (a mesh or one of its GeomSubsets) through
    /// its `material:binding` relationship, resolved once per material path
    /// through the build's cache. `nil` when nothing is bound or the target
    /// resolves to nothing.
    private static func boundMaterial(of prim: USDPrim,
                                      build: inout USDBuild) -> MeshMaterial? {
        guard let target = prim.relationship("material:binding")?.targets.first
        else { return nil }
        let path = usdPrimPath(ofPropertyPath: target)
        if let cached = build.materials[path] { return cached }
        let resolved = build.stage.prim(atPath: path).flatMap {
            resolvePreviewSurface($0, build: &build)
        }
        build.materials[path] = resolved
        return resolved
    }

    /// The mesh prim's material-binding GeomSubset children, in authored
    /// order: each subset's authored face indices plus the material its own
    /// binding resolves to. Only the `materialBind` family partitions
    /// materials (a physics or other family is ignored), and only face
    /// subsets can (the schema's default `elementType`); a subset with no
    /// resolvable binding keeps the mesh's own material for its faces (the
    /// schema's binding inheritance).
    private static func usdMaterialSubsets(of prim: USDPrim, base: MeshMaterial?,
                                           build: inout USDBuild) -> [USDMaterialSubset] {
        var out: [USDMaterialSubset] = []
        for child in prim.children where child.typeName == "GeomSubset" {
            guard child.attribute("familyName")?.authoredValue?.usdToken == "materialBind"
            else { continue }
            if let element = child.attribute("elementType")?.authoredValue?.usdToken,
               element != "face" { continue }
            guard case .intArray(let faces)? = child.attribute("indices")?.authoredValue
            else { continue }
            out.append(USDMaterialSubset(faces: faces.map(Int.init),
                                         material: boundMaterial(of: child, build: &build) ?? base))
        }
        return out
    }

    /// A connected preview-surface input resolved to the `UsdUVTexture` it
    /// taps: the file's image, the output channel the connection names
    /// (`outputs:r`/`g`/`b`/`a`, or -1 for `rgb`), and the texture shader's
    /// own `scale`/`bias` multipliers.
    private struct USDTextureTap {
        var image: Image
        var channel: Int
        var scale: [Double]?
        var bias: [Double]?
        /// What the texture does outside the 0…1 square, from the shader's own
        /// `wrapS`. The spec's unstated value defers to the image file's
        /// metadata, which Ollin does not read, so an unstated tap keeps the
        /// clamp default rather than guessing. `black` has no border color here
        /// and reads as clamp too.
        var wrap: TextureWrap = .clamp

        /// The scale on the tapped channel, the slot a preview surface keeps a
        /// factor in (1 when none is authored).
        var channelScale: Double {
            guard let scale, scale.count == 4 else { return 1 }
            return scale[max(0, min(channel, 3))]
        }
    }

    /// The first `UsdPreviewSurface` shader in the material's subtree
    /// (authored order, which covers the flattened export shapes: the shader
    /// directly under the material, or nested in a NodeGraph), read
    /// spec-correctly across the whole surface: the diffuse color or texture,
    /// the normal map (its `scale`/`bias` decode carrying the map strength),
    /// metallic/roughness/occlusion as constants or connected textures (single
    /// taps repacked into the standard occlusion-roughness-metallic channel
    /// layout when they aren't already), the emissive color or map, and the
    /// carried finish constants the spatial exporter writes.
    private static func resolvePreviewSurface(_ material: USDPrim,
                                              build: inout USDBuild) -> MeshMaterial? {
        guard let shader = firstPreviewSurface(in: material) else { return nil }
        func input(_ name: String) -> USDAttribute? {
            shader.attribute("inputs:" + name) ?? shader.attribute(name)
        }
        func tap(_ attr: USDAttribute?) -> USDTextureTap? {
            guard let connection = attr?.connections.first,
                  let texture = build.stage.prim(atPath: usdPrimPath(ofPropertyPath: connection)),
                  texture.attribute("info:id")?.authoredValue?.usdToken == "UsdUVTexture",
                  case .asset(let file)? = (texture.attribute("inputs:file")
                      ?? texture.attribute("file"))?.authoredValue,
                  let image = build.assets.image(atAssetPath: file) else { return nil }
            let output = connection.split(separator: ".").last.map(String.init) ?? ""
            let channel: Int = switch output {
            case "outputs:r": 0
            case "outputs:g": 1
            case "outputs:b": 2
            case "outputs:a": 3
            default: -1
            }
            func four(_ name: String) -> [Double]? {
                (texture.attribute("inputs:" + name) ?? texture.attribute(name))?
                    .authoredValue?.usdComponents(count: 4)
            }
            let wrapToken = (texture.attribute("inputs:wrapS")
                ?? texture.attribute("wrapS"))?.authoredValue?.usdToken
            let wrap: TextureWrap = switch wrapToken {
            case "repeat": .tile
            case "mirror": .mirror
            default: .clamp
            }
            return USDTextureTap(image: image, channel: channel,
                                 scale: four("scale"), bias: four("bias"), wrap: wrap)
        }
        func scalar(_ attr: USDAttribute?) -> Double? {
            switch attr?.authoredValue {
            case .double(let d): d
            case .int(let i): Double(i)
            case .uint(let u): Double(u)
            default: nil
            }
        }

        var out = MeshMaterial()
        var any = false

        let diffuse = input("diffuseColor")
        if let t = tap(diffuse) {
            out.texture = t.image
            out.wrap = t.wrap
            any = true
        } else if let c = diffuse?.authoredValue?.usdComponents(count: 3) {
            out.baseColor = encodedColor(c[0], c[1], c[2])
            any = true
        }

        // The normal map: its strength is carried in the texture's decode, which our
        // writer authors as scale (2s, 2s, 2, 1) / bias (−s, −s, −1, 0), so
        // half the first scale component recovers it (the plain (2, 2, 2, 1)
        // decode, and an unauthored one, both read back as 1).
        if let t = tap(input("normal")) {
            out.normalTexture = t.image
            if out.texture == nil { out.wrap = t.wrap }
            if let s = t.scale, s.count == 4, s[0] != 0 { out.normalScale = abs(s[0]) / 2 }
            any = true
        }

        // Metallic / roughness / occlusion: a connected input replaces the
        // constant (its factor is the tap's own channel scale); the taps
        // resolve to the packed map the renderer samples, reused directly in
        // the standard layout and repacked channel-by-channel otherwise.
        let metallicTap = tap(input("metallic"))
        let roughnessTap = tap(input("roughness"))
        let occlusionTap = tap(input("occlusion"))
        if let m = scalar(input("metallic")) { out.metallic = m; any = true }
        if let r = scalar(input("roughness")) { out.roughness = r; any = true }
        if metallicTap != nil || roughnessTap != nil {
            out.metallicRoughnessTexture = packedMetallicRoughness(metallic: metallicTap,
                                                                   roughness: roughnessTap)
            if out.metallicRoughnessTexture != nil {
                out.metallic = metallicTap.map(\.channelScale) ?? 1
                out.roughness = roughnessTap.map(\.channelScale) ?? 1
                any = true
            }
        }
        if let t = occlusionTap {
            out.occlusionTexture = t.channel == 0 || t.channel == -1
                ? t.image
                : repackedChannels(r: t, g: nil, b: nil)
            if out.occlusionTexture != nil {
                out.occlusionStrength = t.channelScale
                any = true
            }
        }

        // The height map: the preview surface's `displacement` input (surface
        // displacement along the normal, in scene units), which our writer
        // authors as scale s / bias −s on the tapped channel, the exact
        // spelling of s·(h − 1): white sits at the authored surface, darker
        // carves in below it, Ollin's parallax datum. The tap's channel scale
        // recovers the depth, so `heightScale` round-trips losslessly; a
        // constant (unconnected) displacement is a uniform offset with no
        // relief in it and stays unread.
        if let t = tap(input("displacement")) {
            out.heightTexture = t.channel == 0 || t.channel == -1
                ? t.image
                : repackedChannels(r: t, g: nil, b: nil)
            if out.heightTexture != nil {
                out.heightScale = t.channelScale
                any = true
            }
        }

        // Emissive: a value is the constant factor; a map emits scaled by its
        // own `scale` multiplier (white when none is authored).
        let emissive = input("emissiveColor")
        if let t = tap(emissive) {
            out.emissiveTexture = t.image
            if let s = t.scale, s.count == 4 {
                out.emissiveColor = encodedColor(s[0], s[1], s[2])
            } else {
                out.emissiveColor = .white
            }
            any = true
        } else if let c = emissive?.authoredValue?.usdComponents(count: 3),
                  c[0] > 0 || c[1] > 0 || c[2] > 0 {
            out.emissiveColor = encodedColor(c[0], c[1], c[2])
            any = true
        }

        // The carried finish constants, the writer's round trip.
        if let v = scalar(input("opacity")) { out.opacity = v; any = true }
        if let v = scalar(input("ior")) { out.ior = v; any = true }
        if let v = scalar(input("clearcoat")) { out.clearcoat = v; any = true }
        if let v = scalar(input("clearcoatRoughness")) { out.clearcoatRoughness = v; any = true }

        return any ? out : nil
    }

    /// The packed metallic-roughness map for a pair of texture taps: the
    /// source image itself when the taps already read the standard packing
    /// (roughness g, metallic b of one image), else a repack of the tapped
    /// channels into that layout, the untapped channel filled white (the
    /// multiply identity, so the authored constant factor carries it).
    private static func packedMetallicRoughness(metallic: USDTextureTap?,
                                                roughness: USDTextureTap?) -> Image? {
        if let m = metallic, let r = roughness, m.image === r.image,
           m.channel == 2, r.channel == 1 {
            return m.image
        }
        if metallic == nil, roughness == nil { return nil }
        return repackedChannels(r: nil, g: roughness, b: metallic)
    }

    /// The size of a picture packed from maps of `sizes`: the size of the map
    /// with the most pixels, the first of them when two tie. The other maps are
    /// read at their nearest texel. The widest width with the tallest height
    /// would be a size no map has, and for a wide map beside a tall one it is
    /// the product of the two.
    static func repackSize(of sizes: [(width: Int, height: Int)]) -> (width: Int, height: Int) {
        var best = (width: 1, height: 1), most = 0
        for size in sizes where size.width > 0 && size.height > 0 {
            let (pixels, past) = size.width.multipliedReportingOverflow(by: size.height)
            if !past, pixels > most { most = pixels; best = size }
        }
        return best
    }

    /// The texel of a map `source` texels long that cell `i` of `count` reads.
    /// A map as long as the packed picture, or shorter, is read texel by texel,
    /// each one repeated. A longer one is read at the texel under the cell's
    /// center: the first texel of every run would lean the map toward its
    /// start.
    static func repackSource(_ i: Int, of count: Int, from source: Int) -> Int {
        guard source > count else { return min(source - 1, i * source / count) }
        return min(source - 1, (2 * i + 1) * source / (2 * count))
    }

    /// An RGBA image built channel-by-channel from optional texture taps
    /// (nearest-sampled when sizes differ; a channel with no source reads
    /// white, the multiply identity). Nil when no source has CPU pixels.
    private static func repackedChannels(r: USDTextureTap?, g: USDTextureTap?,
                                         b: USDTextureTap?) -> Image? {
        let taps = [r, g, b].compactMap { $0 }
        let sources = taps.compactMap { t in t.image.mapNumbers().map { (tap: t, numbers: $0) } }
        guard !sources.isEmpty, sources.count == taps.count else { return nil }
        let (width, height) = repackSize(of: sources.map { ($0.tap.image.width, $0.tap.image.height) })
        guard let count = Image.byteCount(width: width, height: height) else { return nil }
        // As deep as the deepest of them, so a 16-bit height stays a slope and
        // a float one keeps what lies outside 0...1.
        let isFloat = sources.contains { if case .halves = $0.numbers.values { true } else { false } }
        let isDeep = !isFloat && sources.contains { if case .words = $0.numbers.values { true } else { false } }
        var bytes = [UInt8](repeating: 255, count: isDeep || isFloat ? 0 : count)
        var words = [UInt16](repeating: 65_535, count: isDeep ? count : 0)
        var halves = [Float16](repeating: 1, count: isFloat ? count : 0)
        func write(_ tap: USDTextureTap?, into slot: Int) {
            guard let tap,
                  let source = sources.first(where: { $0.tap.image === tap.image }) else { return }
            let sw = tap.image.width, sh = tap.image.height
            let channel = max(0, min(tap.channel, 3))
            for y in 0..<height {
                let sy = repackSource(y, of: height, from: sh)
                for x in 0..<width {
                    let sx = repackSource(x, of: width, from: sw)
                    let number = source.numbers.channel(channel, at: sy * sw + sx), i = (y * width + x) * 4 + slot
                    if isFloat {
                        halves[i] = Float16(number)
                    } else if isDeep {
                        words[i] = UInt16((number * 65_535).rounded())
                    } else {
                        bytes[i] = Image.byte(ofUnit: number)
                    }
                }
            }
        }
        write(r, into: 0)
        write(g, into: 1)
        write(b, into: 2)
        if isDeep || isFloat {
            return MapNumbers(width: width, height: height, values: isFloat ? .halves(halves) : .words(words), carriesCoverage: false)
                .cgImage().map { Image(cgImage: $0) }
        }
        return try? Image(width: width, height: height, premultipliedRGBA: bytes)
    }

    private static func firstPreviewSurface(in prim: USDPrim) -> USDPrim? {
        // The prims still to look at wait on a list, parents before
        // children, so a shader network's depth never reaches the call stack.
        var pending = [prim]
        while let prim = pending.popLast() {
            if prim.attribute("info:id")?.authoredValue?.usdToken == "UsdPreviewSurface" {
                return prim
            }
            pending.append(contentsOf: prim.children.reversed())
        }
        return nil
    }

    /// A linear color component set re-encoded to sRGB (authored USD colors
    /// are linear, `Color` is display-encoded).
    private static func encodedColor(_ r: Double, _ g: Double, _ b: Double) -> Color {
        func enc(_ x: Double) -> Double { Color.linearToSrgb(min(max(x, 0), 1)) }
        return Color(red: enc(r), green: enc(g), blue: enc(b))
    }

    /// The prim half of a property path: `</a/b.outputs:surface>` names prim
    /// `/a/b` (prim names can't contain a dot).
    static func usdPrimPath(ofPropertyPath path: String) -> String {
        guard let dot = path.firstIndex(of: ".") else { return path }
        return String(path[..<dot])
    }

    static func f4x4(_ m: simd_double4x4) -> simd_float4x4 {
        simd_float4x4(columns: (SIMD4<Float>(m.columns.0), SIMD4<Float>(m.columns.1),
                                SIMD4<Float>(m.columns.2), SIMD4<Float>(m.columns.3)))
    }
}

// MARK: - Primvar reading

/// One authored primvar-shaped attribute, its interpolation resolved and its
/// optional `:indices` dereferenced: `element(at:)` answers the tuple for a
/// point, corner, or face slot. Interpolation comes from the authored
/// metadata (`varying` reads as `vertex` on a polygonal mesh), falling back
/// to the declared default or, failing that, to what the element count
/// matches. A spec whose element count fits no interpolation is nil, so a
/// mis-sized set drops whole rather than mis-mapping.
struct USDPrimvarSpec {
    enum Interpolation { case constant, uniform, vertex, faceVarying }

    var interpolation: Interpolation
    private var components: [Double]
    private var arity: Int
    private var indices: [Int]?

    init?(_ attr: USDAttribute?, indices indicesAttr: USDAttribute?, arity: Int,
          defaultInterpolation: Interpolation?, pointCount: Int, cornerCount: Int,
          faceCount: Int) {
        guard let attr, let flat = attr.authoredValue?.usdFlatTuples(arity: arity),
              !flat.isEmpty else { return nil }
        var indexList: [Int]?
        if case .intArray(let raw)? = indicesAttr?.authoredValue {
            let tupleCount = flat.count / arity
            guard raw.allSatisfy({ $0 >= 0 && $0 < tupleCount }) else { return nil }
            indexList = raw.map(Int.init)
        }
        let elementCount = indexList?.count ?? flat.count / arity

        let interpolation: Interpolation?
        switch attr.metadata["interpolation"]?.usdToken {
        case "constant": interpolation = .constant
        case "uniform": interpolation = .uniform
        case "vertex", "varying": interpolation = .vertex
        case "faceVarying": interpolation = .faceVarying
        default:
            // Unauthored: the declared default when its size fits, else the
            // interpolation the element count singles out.
            if let d = defaultInterpolation,
               elementCount == Self.expectedCount(d, pointCount, cornerCount, faceCount) {
                interpolation = d
            } else if elementCount == pointCount {
                interpolation = .vertex
            } else if elementCount == cornerCount {
                interpolation = .faceVarying
            } else if elementCount == 1 {
                interpolation = .constant
            } else if elementCount == faceCount {
                interpolation = .uniform
            } else {
                interpolation = nil
            }
        }
        guard let interpolation,
              elementCount == Self.expectedCount(interpolation, pointCount, cornerCount,
                                                 faceCount)
        else { return nil }
        self.interpolation = interpolation
        self.components = flat
        self.arity = arity
        self.indices = indexList
    }

    private static func expectedCount(_ i: Interpolation, _ points: Int, _ corners: Int,
                                      _ faces: Int) -> Int {
        switch i {
        case .constant: 1
        case .uniform: faces
        case .vertex: points
        case .faceVarying: corners
        }
    }

    /// Whether this set needs one vertex per face corner to land exactly.
    var needsExpansion: Bool {
        interpolation == .faceVarying || interpolation == .uniform
    }

    /// The tuple at element slot `i` (a point, corner, or face index per the
    /// interpolation), through the indices when authored.
    func element(at i: Int) -> [Double]? {
        guard i >= 0 else { return nil }
        var slot = i
        if let indices {
            guard i < indices.count else { return nil }
            slot = indices[i]
        }
        let start = slot * arity
        guard start + arity <= components.count else { return nil }
        return Array(components[start..<(start + arity)])
    }
}

// MARK: - Asset resolution

/// Resolves authored asset paths (texture files) against where the layer
/// actually lives: entries of the `.usdz` package, or the folder of a loose
/// layer on disk.
struct USDAssetStore {
    private let archive: USDZipArchive?
    private let layerDirectory: String
    private let baseURL: URL
    /// Decoded images by authored path, so two inputs naming one file share
    /// one `Image` instance: identity is what tells an already-packed
    /// metallic-roughness texture from channels that need repacking, and what
    /// the writer's texture dedupe keys on for the round trip.
    private final class ImageCache { var images: [String: Image] = [:] }
    private let cache = ImageCache()

    init(fileURL: URL, opened: USDStage.Opened) {
        archive = opened.archive
        layerDirectory = (opened.defaultLayerName as NSString?)?
            .deletingLastPathComponent ?? ""
        baseURL = fileURL.deletingLastPathComponent()
    }

    /// The decoded image at an authored asset path, resolved relative to the
    /// default layer. Remote URLs and absolute paths are not resolved (the
    /// envelope is self-contained files). In a package, a path that misses
    /// falls back to the sole entry sharing its file name, which forgives the
    /// exporters that flatten directory layouts.
    func image(atAssetPath path: String) -> Image? {
        if let cached = cache.images[path] { return cached }
        guard let decoded = decodeImage(atAssetPath: path) else { return nil }
        cache.images[path] = decoded
        return decoded
    }

    private func decodeImage(atAssetPath path: String) -> Image? {
        var relative = path
        if relative.hasPrefix("./") { relative.removeFirst(2) }
        guard !relative.isEmpty, !relative.contains("://"), !relative.hasPrefix("/")
        else { return nil }

        if let archive {
            let joined = layerDirectory.isEmpty ? relative : layerDirectory + "/" + relative
            if let data = archive.data(named: Self.normalize(joined)) {
                return try? Image(textureData: data)
            }
            let leaf = (relative as NSString).lastPathComponent
            let hits = archive.entryNames.filter { ($0 as NSString).lastPathComponent == leaf }
            if hits.count == 1, let data = archive.data(named: hits[0]) {
                return try? Image(textureData: data)
            }
            return nil
        }
        guard let data = NamedFile.data(at: baseURL.appendingPathComponent(relative))
        else { return nil }
        return try? Image(textureData: data)
    }

    /// `a/./b/../c` to `a/c`: archive entry names are stored normalized.
    private static func normalize(_ path: String) -> String {
        var parts: [Substring] = []
        for part in path.split(separator: "/") {
            if part == "." { continue }
            if part == "..", !parts.isEmpty, parts.last != ".." {
                parts.removeLast()
            } else {
                parts.append(part)
            }
        }
        return parts.joined(separator: "/")
    }
}

// MARK: - Raw-value normalization

// The raw tree keeps each file's own shape, so the same field can arrive
// `.token` from crate and `.string` from text, or `.tokenArray` against
// `.stringArray`; scalars widen but keep their numeric case. These accessors
// are where the consumer tier normalizes, shared by the walk and the light /
// animation / skinning legs.

extension USDValue {

    /// A token-shaped value from either container.
    var usdToken: String? {
        switch self {
        case .token(let t): t
        case .string(let s): s
        default: nil
        }
    }

    /// A token-array-shaped value from either container.
    var usdTokenArray: [String]? {
        switch self {
        case .tokenArray(let t): t
        case .stringArray(let s): s
        default: nil
        }
    }

    /// A numeric scalar widened to `Double`.
    var usdScalar: Double? {
        switch self {
        case .double(let d): d
        case .int(let i): Double(i)
        case .uint(let u): Double(u)
        default: nil
        }
    }

    /// A numeric scalar as `Int`.
    var usdInt: Int? {
        switch self {
        case .int(let i): Int(i)
        case .uint(let u): Int(u)
        default: nil
        }
    }

    /// A fixed-arity tuple's components (a single vector, color, or quat),
    /// when the count matches.
    func usdComponents(count: Int) -> [Double]? {
        guard case .tuple(let c) = self, c.count == count else { return nil }
        return c
    }

    /// A float-typed array widened to `Float` elements.
    var usdFloats: [Float]? {
        switch self {
        case .floatArray(let f): f
        case .doubleArray(let d): d.map(Float.init)
        default: nil
        }
    }

    /// A tuple array's flat components widened to `Double`, when the arity
    /// matches.
    func usdFlatTuples(arity: Int) -> [Double]? {
        switch self {
        case .floatTupleArray(let a, let f) where a == arity: f.map(Double.init)
        case .doubleTupleArray(let a, let d) where a == arity: d
        default: nil
        }
    }

    /// A single matrix4d as a column-vector matrix (rows load as columns, the
    /// row-vector convention).
    var usdMatrix: simd_double4x4? {
        guard case .tuple(let m) = self, m.count == 16 else { return nil }
        return simd_double4x4(columns: (SIMD4(m[0], m[1], m[2], m[3]),
                                        SIMD4(m[4], m[5], m[6], m[7]),
                                        SIMD4(m[8], m[9], m[10], m[11]),
                                        SIMD4(m[12], m[13], m[14], m[15])))
    }

    /// A matrix4d array as column-vector matrices, requiring exactly `count`.
    func usdMatrixArray(count: Int) -> [simd_double4x4]? {
        guard let flat = usdFlatTuples(arity: 16), flat.count == count * 16 else { return nil }
        return (0..<count).map { i in
            let m = Array(flat[i * 16..<(i + 1) * 16])
            return simd_double4x4(columns: (SIMD4(m[0], m[1], m[2], m[3]),
                                            SIMD4(m[4], m[5], m[6], m[7]),
                                            SIMD4(m[8], m[9], m[10], m[11]),
                                            SIMD4(m[12], m[13], m[14], m[15])))
        }
    }
}

extension USDPrim {
    /// Whether this Mesh prim deforms (a skin binding or blend-shape targets),
    /// which is what forces its rebuild to keep the authored points indexed.
    var isSkelDeforming: Bool {
        relationship("skel:skeleton") != nil || relationship("skel:blendShapeTargets") != nil
    }

    /// The authored point count, the layout every skel primvar and
    /// blend-shape offset aligns with.
    var authoredPointCount: Int {
        (attribute("points")?.authoredValue?.usdFlatTuples(arity: 3)?.count ?? 0) / 3
    }
}
