import Foundation
import simd

/// A solid 3D mesh: triangles in world-aware space, drawn through a `Camera3D`
/// with depth testing (see `Sketch.drawMesh`). It's the typed core the bare
/// primitive calls (`drawBox`, `drawSphere`, …) build on — each of those makes a
/// unit `Mesh` from a generator and draws it, positioned by the 3D transform
/// stack.
///
/// A mesh is plain geometry: `positions`, matching per-vertex `normals`, and a
/// triangle-list `indices` array (three indices per triangle). Build one with a
/// generator (`.box`, `.sphere`, `.cylinder`, `.plane`, `.torus`) or from your own
/// arrays. Generated primitives are centered at the origin and sized in world
/// units, so you place and orient them with `translate`/`rotate`/`scale` before
/// `drawMesh`.
///
/// Positions live in the camera's right-handed, y-up world space (*not* the 2D
/// canvas), so a mesh follows the camera and the 3D transform stack, not the 2D
/// affine. A primitive is cheap to rebuild each frame; for a dense generated
/// sphere you can also build the `Mesh` once and `drawMesh` it every frame.
public struct Mesh: Sendable {

    /// Vertex positions, world-aware (model units). Paired with `normals` by index.
    public var positions: [Vector3]
    /// Per-vertex outward normals, paired with `positions` by index: the side the
    /// surface is lit from, and how the light rolls across it.
    public var normals: [Vector3]
    /// Triangle list: three indices into `positions`/`normals` per triangle.
    public var indices: [UInt32]
    /// Per-vertex texture coordinates (0,0 … 1,1), paired with `positions` by index.
    /// Empty (the default) leaves the mesh untextured; a textured `material` needs
    /// these to map (a count matching `positions`), else the surface draws flat in
    /// its base color. Every built-in solid but `icosphere` lays them, and a loaded
    /// model brings its own.
    public var uvs: [Vector2]
    /// Per-vertex surface colors, paired with `positions` by index. Empty (the
    /// default) leaves the surface in the current `fill` alone; a full, aligned
    /// set *multiplies* the fill per vertex (the texture contract), so with the
    /// default white fill the mesh shows its own colors untouched, and `fill`
    /// stays a whole-mesh tint. Set them directly, with `colored(by:)`, or with
    /// `colored(from:)` (a reconstructed cloud keeps its colors this way); a
    /// count that doesn't match `positions` is ignored. Lighting shades a vertex
    /// color exactly as it shades the fill; a wireframe (edges in the stroke
    /// color) ignores them.
    public var colors: [Color]
    /// The surface look — base color and optional texture — or `nil` for a plain
    /// surface drawn in the current `fill`. Set with `textured(_:)` or read from a
    /// model file. The texture maps through `uvs`.
    public var material: MeshMaterial?
    /// Per-vertex tangents, paired with `positions` by index: the surface's +u
    /// direction plus a bitangent handedness, the basis a normal map perturbs
    /// against. Empty (the default) for every mesh that doesn't need them; a
    /// normal-mapped material needs a full aligned set (the `uvs` rule) or the
    /// map is skipped with a note. `normalMapped(_:scale:)` and the model loaders
    /// fill them in (generated with MikkTSpace when the file authors none), or
    /// call `generatingTangents()` after a rebuild that dropped them.
    public var tangents: [MeshTangent]
    /// Whether the mesh is a closed surface (every edge shared by two triangles,
    /// an inside and an outside), when the generator that made it knows: `false`
    /// for a plane, a strip, an open tube, and for a surface with one side only;
    /// `nil` where nothing says (a loaded or hand-built mesh), which the
    /// renderer reads as closed. A copy that moves the vertices or joins meshes
    /// carries it along. The canvas depth of
    /// field's hidden layer keeps a closed shape's inside out of the layer by
    /// turning away its back faces, and keeps an open surface's back face in.
    var isClosed: Bool? = nil

    /// A mesh from explicit arrays. `normals` should match `positions` by index:
    /// a vertex without one is lit as though it faced +z, so a mesh built
    /// without them wants `generatingSmoothNormals()`. `indices` are a triangle
    /// list, three to a triangle; a triangle that names a vertex the mesh does
    /// not have is left out wherever the mesh is read, and so are one or two
    /// indices left over at the end. `uvs` and `colors`, when present, match
    /// `positions` by index.
    public init(positions: [Vector3], normals: [Vector3] = [], indices: [UInt32],
                uvs: [Vector2] = [], colors: [Color] = [], material: MeshMaterial? = nil,
                tangents: [MeshTangent] = []) {
        self.positions = positions
        self.normals = normals
        self.indices = indices
        self.uvs = uvs
        self.colors = colors
        self.material = material
        self.tangents = tangents
    }

    /// Number of triangles (index count ÷ 3).
    public var triangleCount: Int { indices.count / 3 }
    /// Whether the mesh has any triangles to draw.
    public var isEmpty: Bool { indices.count < 3 || positions.isEmpty }

    /// The triangle list as everything that walks it should read it: a triangle
    /// with a corner past the last vertex left out whole, and so one or two
    /// indices at the end. Leaving out the corner alone would move every corner
    /// after it into another triangle's place. A list with nothing wrong in it,
    /// which is nearly every list, comes back as it is.
    package var wholeIndices: [UInt32] {
        let count = UInt32(clamping: positions.count)
        let whole = indices.count - indices.count % 3
        let last = indices.withUnsafeBufferPointer { corners in
            var last: UInt32 = 0
            for corner in corners { last = max(last, corner) }
            return last
        }
        if whole == indices.count, last < count { return indices }
        var kept: [UInt32] = []
        kept.reserveCapacity(whole)
        for t in stride(from: 0, to: whole, by: 3)
        where indices[t] < count && indices[t + 1] < count && indices[t + 2] < count {
            kept.append(indices[t]); kept.append(indices[t + 1]); kept.append(indices[t + 2])
        }
        return kept
    }
}

// MARK: - Bounds & fit

public extension Mesh {

    /// The axis-aligned bounding box: the `min` and `max` corners over all
    /// `positions`. Returns `.zero` for an empty mesh. The generators are
    /// origin-centered, but a mesh loaded from a file arrives wherever its author
    /// placed it and at whatever scale: `bounds`, `center`, `size`, and
    /// `normalized(scale:)` are how you fit one to the canvas.
    var bounds: Box3 { Box3(containing: positions) ?? .zero }

    /// The center of the axis-aligned bounds (the midpoint of `bounds`).
    var center: Vector3 { bounds.center }

    /// The full extent of the axis-aligned bounds: its width (x), height (y), and
    /// depth (z) as a `Vector3`.
    var size: Vector3 { bounds.size }

    /// A copy recentered on the origin and uniformly scaled so its longest dimension
    /// spans `scale` world units. Turns an arbitrarily-placed, arbitrarily-sized
    /// loaded model into a drop-in unit mesh you position with the transform stack,
    /// the way the built-in generators already are. Normals are unchanged, a
    /// uniform scale preserves their direction.
    func normalized(scale: Double = 1) -> Mesh {
        let b = bounds
        let c = b.center
        let longest = b.longestSide
        let factor = longest > 0 ? abs(scale) / longest : 1
        var copy = self
        copy.positions = positions.map { ($0 - c) * factor }
        return copy
    }

    /// A copy with `image` as its texture (tinted by `baseColor`, default white).
    /// The texture maps through the mesh's `uvs`, so use it on a mesh that carries
    /// them — a generator like `.sphere`/`.plane` or a loaded model — else the
    /// surface draws flat in `baseColor`. Mirrors `normalized(scale:)`: a value
    /// transform returning a new mesh.
    ///
    /// `wrap` decides what the image does where the mesh's uvs leave the 0…1
    /// square: `.clamp` (the default) holds the edge pixel, `.tile` repeats, and
    /// `.mirror` repeats flipped. It covers the material's whole map set.
    ///
    /// ```swift
    /// drawMesh(.sphere(radius: 200).textured(earthImage))
    /// ```
    func textured(_ image: Image, baseColor: Color = .white,
                  wrap: TextureWrap = .clamp) -> Mesh {
        var copy = self
        // Keep an already-attached normal map: `textured` sets the color side of
        // the material, so `.normalMapped(bumps).textured(wood)` composes.
        var m = copy.material ?? MeshMaterial()
        m.baseColor = baseColor
        m.texture = image
        m.wrap = wrap
        copy.material = m
        return copy
    }

    /// A copy with the rest of the standard surface-map set: a
    /// metallic-roughness map (roughness in green, metallic in blue, the
    /// standard packing), an ambient-occlusion map (red channel), and an
    /// emissive map or constant emissive color. Only the maps you pass change;
    /// the others keep whatever the material already carried, so this composes
    /// with `textured(_:)` and `normalMapped(_:scale:)` in any order.
    ///
    /// The metallic-roughness samples *multiply* the drawing-state finish, so
    /// draw under `material(.physicallyBased(metallic: 1, roughness: 1))` to
    /// show the maps as authored (attaching one here sets the mesh material's
    /// own factors to 1 for the same reason). An emissive map with no
    /// `emissiveColor` emits at full strength (white); pass a color to tint or
    /// dim it, or alone to emit a constant glow. The maps use the mesh's
    /// `uvs`, like a texture.
    ///
    /// ```swift
    /// drawMesh(.sphere(radius: 200).textured(paint).surfaceMapped(metallicRoughness: wear))
    /// ```
    func surfaceMapped(metallicRoughness: Image? = nil,
                       occlusion: Image? = nil, occlusionStrength: Double = 1,
                       emissive: Image? = nil, emissiveColor: Color? = nil) -> Mesh {
        var copy = self
        var m = copy.material ?? MeshMaterial()
        if let metallicRoughness {
            m.metallicRoughnessTexture = metallicRoughness
            // The map's factors: 1 shows the sampled channels as authored (the
            // carried defaults, 0 and 0.5, would kill or halve the map).
            m.metallic = 1
            m.roughness = 1
        }
        if let occlusion {
            m.occlusionTexture = occlusion
            m.occlusionStrength = occlusionStrength
        }
        if let emissive {
            m.emissiveTexture = emissive
            m.emissiveColor = emissiveColor ?? .white
        } else if let emissiveColor {
            m.emissiveColor = emissiveColor
        }
        copy.material = m
        return copy
    }

    /// A copy that glows in its **own** color: the surface's color as drawn
    /// (the `fill`, the material's `baseColor`, the mesh's vertex `colors`, and
    /// its `texture`) added `intensity` times over as light of its own, so a
    /// vertex-colored ribbon glows in each vertex's hue where an
    /// `emissiveColor` would tint the whole mesh one color. 1 adds the color
    /// once; more is brighter, and 0 turns it off. Sets
    /// `MeshMaterial.emissiveIntensity`, keeping everything else the material
    /// carries, so it composes with `textured(_:)` and `surfaceMapped(...)` in
    /// any order. It works with no lights at all, and a `bloom` filter turns
    /// the glow into a halo.
    ///
    /// ```swift
    /// drawMesh(ribbon.glowing(1.5))
    /// ```
    func glowing(_ intensity: Double = 1) -> Mesh {
        var copy = self
        var m = copy.material ?? MeshMaterial()
        m.emissiveIntensity = intensity
        copy.material = m
        return copy
    }

    /// A copy with `image` projected onto the surface from the three world
    /// axes (triplanar projection), for a mesh with **no uvs at all**: a
    /// marched isosurface or metaball skin, a grown or reconstructed shell, a
    /// subdivision result. Each axis projects the picture flat and the surface
    /// blends the three by how squarely it faces each, so any shape is covered
    /// with no unwrap and no seam line. `scale` is the size of one texture
    /// tile in world units. An optional `normal` map uses the same projection
    /// (no tangent basis needed), its relief bent per projection plane and
    /// blended the same way; `normalScale` is its strength, like
    /// `normalMapped(_:scale:)`'s.
    ///
    /// The projection is anchored to the *world*: two abutting meshes continue
    /// each other's pattern seamlessly, and a mesh animated through the
    /// transform stack slides through the pattern, so give a moving mesh uvs
    /// and `textured(_:)` instead. The rest of the surface-map set
    /// (metallic-roughness, occlusion, emissive, height) stays uv-mapped.
    ///
    /// ```swift
    /// drawMesh(blob.mesh(resolution: 56).triplanarTextured(rock, normal: rockBumps, scale: 90))
    /// ```
    func triplanarTextured(_ image: Image, normal: Image? = nil, scale: Double = 100,
                           normalScale: Double = 1, baseColor: Color = .white) -> Mesh {
        var copy = self
        var m = copy.material ?? MeshMaterial()
        m.baseColor = baseColor
        m.texture = image
        if let normal {
            m.normalTexture = normal
            m.normalScale = normalScale
        }
        m.triplanarScale = scale
        copy.material = m
        return copy
    }

    /// A copy with area-weighted smooth normals computed from the positions and
    /// triangle indices, replacing whatever normals it had. For a mesh built from raw
    /// geometry with no normals (a deforming face mesh, a marching-cubes surface) so it
    /// lights correctly.
    func generatingSmoothNormals() -> Mesh {
        var sums = NormalSums(count: positions.count)
        sums.add(wholeIndices, of: positions)
        var copy = self
        copy.normals = positions.indices.map { sums.normal($0) ?? .unitY }
        // A carried tangent basis stood square to the old normals.
        if tangents.count == positions.count, !tangents.isEmpty {
            copy.tangents = []
            copy = copy.generatingTangents()
        }
        return copy
    }
}

/// The normals of the triangles round each vertex, summed as they come: a
/// triangle's cross product is twice its area along its normal, so the sum is
/// weighted by area.
struct NormalSums {
    private var sums: [Vector3]
    /// What each sum could have come to with every edge square to the next:
    /// the size a sum is judged against, so a vertex whose triangles have no
    /// area is told from one whose triangles are only small.
    private var reach: [Double]

    init(count: Int) {
        sums = [Vector3](repeating: .zero, count: count)
        reach = [Double](repeating: 0, count: count)
    }

    mutating func add(_ a: Int, _ b: Int, _ c: Int, of positions: [Vector3]) {
        let ab = positions[b] - positions[a], ac = positions[c] - positions[a]
        let face = ab.cross(ac)
        // The two longest edges, so it is the same from whichever corner.
        let lengths = (ab.length, ac.length, (ac - ab).length)
        let most = lengths.0 * lengths.1 * lengths.2 / max(min(lengths.0, lengths.1, lengths.2), .leastNormalMagnitude)
        sums[a] = sums[a] + face; sums[b] = sums[b] + face; sums[c] = sums[c] + face
        reach[a] += most; reach[b] += most; reach[c] += most
    }

    mutating func add(_ indices: [UInt32], of positions: [Vector3]) {
        for t in stride(from: 0, to: indices.count - indices.count % 3, by: 3) {
            add(Int(indices[t]), Int(indices[t + 1]), Int(indices[t + 2]), of: positions)
        }
    }

    /// The vertex's normal, or `nil` where nothing round it has a side to face.
    func normal(_ vertex: Int) -> Vector3? {
        let length = sums[vertex].length
        return length > reach[vertex] * 1e-12 && length.isFinite ? sums[vertex] / length : nil
    }
}

extension Vector3 {
    /// This direction at unit length, or `fallback` when it has none. However
    /// short it is it has one, so a mesh measured in millimeters keeps its
    /// normals.
    func direction(or fallback: Vector3) -> Vector3 {
        let length = length
        if length > 1e-150, length.isFinite { return self / length }
        // A square that ran out of range at either end: measured again at a size
        // that holds.
        let largest = max(abs(x), abs(y), abs(z))
        guard largest > 0, x.isFinite, y.isFinite, z.isFinite else { return fallback }
        let scaled = self / largest
        return scaled / scaled.length
    }
}

// MARK: - Primitive generators
//
// Every size is a magnitude: a negative one builds the solid its mirror image
// is, which for a box or a ball is the same solid, and for a cone or a pyramid
// the one that points down. So a size driven through zero by an animation
// never turns a solid inside out.

public extension Mesh {

    /// An axis-aligned box centered at the origin, `width` (x) × `height` (y) ×
    /// `depth` (z) world units, with one flat normal per face.
    ///
    /// A picture on it is whole on each face and upright on the four sides. On
    /// the top its upper edge is at the back (-z), as on a `plane`, and on the
    /// bottom at the front.
    static func box(width: Double, height: Double, depth: Double) -> Mesh {
        let hx = abs(width) / 2, hy = abs(height) / 2, hz = abs(depth) / 2
        // The eight corners, indexed by the sign of (x, y, z).
        let c: [Vector3] = [
            Vector3(-hx, -hy, -hz), Vector3(hx, -hy, -hz), Vector3(hx, hy, -hz), Vector3(-hx, hy, -hz),
            Vector3(-hx, -hy, hz), Vector3(hx, -hy, hz), Vector3(hx, hy, hz), Vector3(-hx, hy, hz),
        ]
        var b = Builder()
        // Each face: four corners listed counter-clockwise as seen from outside,
        // from the one under the lower left of its picture, and the face's
        // outward normal.
        b.quad(c[4], c[5], c[6], c[7], normal: .unitZ)        // +z front
        b.quad(c[1], c[0], c[3], c[2], normal: -.unitZ)       // -z back
        b.quad(c[5], c[1], c[2], c[6], normal: .unitX)        // +x right
        b.quad(c[0], c[4], c[7], c[3], normal: -.unitX)       // -x left
        b.quad(c[7], c[6], c[2], c[3], normal: .unitY)        // +y top
        b.quad(c[0], c[1], c[5], c[4], normal: -.unitY)       // -y bottom
        return b.mesh(closed: true)
    }

    /// A cube centered at the origin, `size` world units on each edge.
    static func box(size: Double = 1) -> Mesh { box(width: size, height: size, depth: size) }

    /// A UV sphere centered at the origin: `segments` divisions around the equator
    /// (longitude) and `rings` from pole to pole (latitude). Normals point radially
    /// outward.
    ///
    /// A picture on it reads the right way round from outside, with its middle
    /// on the front: `u` runs left to right as a viewer on +z sees it, 0.5 on
    /// +z, 0.25 on -x, 0.75 on +x, and the picture's two side edges meeting on
    /// -z, at the back. `v` runs from the +y pole (0) down to the -y pole (1).
    /// The point a uv stands for is
    /// `(-sin(2πu) · sin(πv), cos(πv), -cos(2πu) · sin(πv))` times the radius,
    /// which is what a map written for the ball needs to know.
    static func sphere(radius: Double = 0.5, segments: Int = 32, rings: Int = 16) -> Mesh {
        let (segs, rng) = Mesh.held(segments, atLeast: 3, by: rings, atLeast: 2, of: "a sphere")
        let radius = abs(radius)
        var b = Builder(vertices: (segs + 1) * (rng + 1), quads: segs * rng)
        // A (rng+1) × (segs+1) grid of vertices, θ down from the +y pole. The
        // columns start at the back and go round by -x, the front, and +x, which
        // is left to right for a viewer in front, so `u` reads as the image does.
        // The first and last columns stand in one place and carry the picture's
        // two side edges.
        for i in 0...rng {
            let theta = Double(i) / Double(rng) * .pi
            let st = sin(theta), ct = cos(theta)
            for j in 0...segs {
                let turn = Double(j) / Double(segs) * 2 * .pi
                let n = Vector3(-st * sin(turn), ct, -st * cos(turn))
                // u wraps around (longitude), v runs pole to pole (latitude).
                let uv = Vector2(Double(j) / Double(segs), Double(i) / Double(rng))
                b.vertex(n * radius, normal: n, uv: uv)
            }
        }
        let stride = segs + 1
        // Each band's quads are listed from +x round by the front and then the
        // back, whatever column the join sits on. Nothing culls back faces, so
        // a see-through ball blends its faces in listed order, and that order
        // is part of its picture: it stays this one.
        let first = 3 * segs / 4 - 1
        for i in 0..<rng {
            for step in 0..<segs {
                let j = ((first - step) % segs + segs) % segs
                let a = UInt32(i * stride + j)
                let bIdx = UInt32((i + 1) * stride + j)
                b.gridQuad(a + 1, a, bIdx, bIdx + 1)
            }
        }
        return b.mesh(closed: true)
    }

    /// A cylinder centered at the origin, its axis along y, running from `-height/2`
    /// to `+height/2`. `segments` divisions around; `caps` closes the two ends with
    /// flat disks (on by default). Side normals point radially outward; cap normals
    /// point along ±y.
    ///
    /// A picture goes once round the wall as it goes round a `sphere`: its middle
    /// on the front (+z), its two side edges meeting at the back, its top at the
    /// top. Those edges stand on the column nearest the back, so with a count of
    /// `segments` that four does not divide the middle is up to half a segment
    /// off the front. Each cap shows the picture whole, cut to the disk, with its
    /// upper edge where a `box` has it.
    static func cylinder(radius: Double = 0.5, height: Double = 1,
                         segments: Int = 32, caps: Bool = true) -> Mesh {
        let segs = Mesh.held(segments, atLeast: 3, layers: 4, of: "a cylinder")
        let radius = abs(radius), hy = abs(height) / 2
        var b = Builder(vertices: (segs + 1) * (caps ? 4 : 2) + 2, quads: segs * 2)
        // Side wall: a tube of quads, normals radial.
        let round = Columns(segs)
        for k in 0...segs {
            let phi = round.angle(k), n = Vector3(cos(phi), 0, sin(phi))
            b.vertex(Vector3(n.x * radius, hy, n.z * radius), normal: n, uv: round.uv(k, down: 0))
            b.vertex(Vector3(n.x * radius, -hy, n.z * radius), normal: n, uv: round.uv(k, down: 1))
        }
        for k in round.inOrder {
            let top = UInt32(k * 2), bot = top + 1
            let topNext = top + 2, botNext = top + 3
            b.gridQuad(top, topNext, botNext, bot)
        }
        if caps {
            b.disk(y: hy, radius: radius, segments: segs, facingUp: true)
            b.disk(y: -hy, radius: radius, segments: segs, facingUp: false)
        }
        return b.mesh(closed: caps)
    }

    /// A flat plane centered at the origin in the x–z ground plane, `width` (x) ×
    /// `depth` (z) world units, its normal pointing up (+y). `segments` subdivides
    /// each axis (1 = a single quad). Drawn double-sided (no back-face culling), so
    /// it reads from above and below.
    static func plane(width: Double = 1, depth: Double = 1, segments: Int = 1) -> Mesh {
        let (segs, _) = Mesh.held(segments, atLeast: 1, by: segments, atLeast: 1, of: "a plane")
        let width = abs(width), depth = abs(depth)
        var b = Builder(vertices: (segs + 1) * (segs + 1), quads: segs * segs)
        for i in 0...segs {
            let v = Double(i) / Double(segs)
            let z = (v - 0.5) * depth
            for j in 0...segs {
                let u = Double(j) / Double(segs)
                let x = (u - 0.5) * width
                b.vertex(Vector3(x, 0, z), normal: .unitY, uv: Vector2(u, v))
            }
        }
        let stride = segs + 1
        for i in 0..<segs {
            for j in 0..<segs {
                let a = UInt32(i * stride + j)
                let down = UInt32((i + 1) * stride + j)
                // Counter-clockwise seen from +y, the side the normal names: with
                // z growing down the rows, that walk goes down the left edge first.
                // A quad listed the other way round faces -y while its normal says
                // +y, which nothing culls and so nothing shows, except in a pass
                // that reads the winding: the ink line's hull draws such a floor
                // as a solid slab of ink.
                b.gridQuad(a, down, down + 1, a + 1)
            }
        }
        return b.mesh(closed: false)
    }

    /// A torus (ring/doughnut) centered at the origin, lying in the x–z plane:
    /// `radius` from the center to the tube's center, `tube` the tube's own radius.
    /// `segments` divisions around the ring, `sides` around the tube. A tube
    /// thicker than the ring's radius closes the hole, and the surface is then
    /// the outside alone, dimpled where it meets the axis.
    ///
    /// A picture goes once round the ring, its middle on the front (+z) and its
    /// side edges meeting at the back, and once round the tube, its middle on the
    /// outer side, its top half above, its upper and lower edges meeting on the
    /// side that faces the hole.
    static func torus(radius: Double = 0.5, tube: Double = 0.2,
                      segments: Int = 48, sides: Int = 24) -> Mesh {
        let (segs, sds) = Mesh.held(segments, atLeast: 3, by: sides, atLeast: 3, of: "a torus")
        let radius = abs(radius), tube = abs(tube)
        // How far round the tube runs before it meets the axis, each way from
        // its outer side; the whole way where it never does. Past the axis it
        // would come out of the far side of the ring, inside the solid.
        let shut = tube > radius
        let reach = shut ? acos(-radius / tube) : .pi
        var b = Builder(vertices: (segs + 1) * (sds + 1), quads: segs * sds)
        // The places round the tube run from its inner side under and out and
        // over, and back to it; `t` is counted from the outer side.
        let round = Columns(segs), inner = shut ? 0 : (sds + 1) / 2
        for k in 0...segs {
            let a = round.angle(k), ca = cos(a), sa = sin(a)
            for m in 0...sds {
                let j = (inner + m) % sds
                let t = shut ? (Double(m) / Double(sds) * 2 - 1) * reach : Double(j) / Double(sds) * 2 * .pi
                let ct = cos(t), stt = sin(t)
                let n = Vector3(ct * ca, stt, ct * sa)
                let out = shut && (m == 0 || m == sds) ? 0 : radius + tube * ct
                b.vertex(Vector3(out * ca, tube * stt, out * sa), normal: n,
                         uv: round.uv(k, down: 1 - Double(m) / Double(sds)))
            }
        }
        let stride = sds + 1
        for k in round.inOrder {
            for j in 0..<sds {
                let m = (j - inner + sds) % sds
                let a = UInt32(k * stride + m)
                let next = UInt32((k + 1) * stride + m)
                b.gridQuad(a, a + 1, next + 1, next)
            }
        }
        return b.mesh(closed: true)
    }

    /// A cone centered at the origin, its axis along y, the base disk at `-height/2`
    /// tapering to an apex at `+height/2`. `segments` divisions around; side normals
    /// follow the slanted wall, the base cap points down (−y). A negative `height`
    /// points the cone down.
    ///
    /// A picture lies on it as on a `cylinder`, drawn together toward the point.
    static func cone(radius: Double = 0.5, height: Double = 1, segments: Int = 32) -> Mesh {
        let segs = Mesh.held(segments, atLeast: 3, layers: 4, of: "a cone")
        let radius = abs(radius), pointsDown = height < 0, height = abs(height), hy = height / 2
        var b = Builder(vertices: segs * 4 + 2, quads: segs)
        // The slanted-wall normal at longitude φ: radial, tilted up by the slope.
        func sideNormal(_ phi: Double) -> Vector3 {
            Vector3(height * cos(phi), radius, height * sin(phi)).direction(or: Vector3(cos(phi), 0, sin(phi)))
        }
        let round = Columns(segs, upsideDown: pointsDown)
        for k in round.inOrder {
            let p0 = round.angle(k), p1 = Double(round.place(k) + 1) / Double(segs) * 2 * .pi
            let i = b.nextIndex
            b.vertex(Vector3(cos(p0) * radius, -hy, sin(p0) * radius), normal: sideNormal(p0),
                     uv: round.uv(k, down: 1))
            b.vertex(Vector3(cos(p1) * radius, -hy, sin(p1) * radius), normal: sideNormal(p1),
                     uv: round.uv(k + 1, down: 1))
            b.vertex(Vector3(0, hy, 0), normal: sideNormal((p0 + p1) / 2),
                     uv: (round.uv(k, down: 0) + round.uv(k + 1, down: 0)) / 2)
            // Wound out of the solid, matching the normals the sides already
            // carry, so the cone has a consistent inside for anything reading
            // its triangles rather than its normals.
            b.triangle(i, i + 2, i + 1)
        }
        b.disk(y: -hy, radius: radius, segments: segs, facingUp: false)
        if pointsDown { b.turnOver() }
        return b.mesh(closed: true)
    }

    /// A cone with its point cut off: a wall of quads between a `bottomRadius`
    /// ring at `-height/2` and a `topRadius` ring at `+height/2`, capped flat
    /// where a ring has any width. The general form the cylinder (equal radii)
    /// and cone (one radius zero) are special cases of; the tapered physics
    /// colliders draw through it.
    package static func frustum(topRadius: Double, bottomRadius: Double,
                                height: Double, segments: Int = 32) -> Mesh {
        let segs = Mesh.held(segments, atLeast: 3, layers: 4, of: "a cylinder")
        let topRadius = abs(topRadius), bottomRadius = abs(bottomRadius)
        let pointsDown = height < 0, height = abs(height), hy = height / 2
        var b = Builder(vertices: (segs + 1) * 4 + 2, quads: segs * 2)
        // The slanted-wall normal: radial, tilted by the slope between the rings.
        func sideNormal(_ phi: Double) -> Vector3 {
            Vector3(height * cos(phi), bottomRadius - topRadius, height * sin(phi))
                .direction(or: Vector3(cos(phi), 0, sin(phi)))
        }
        let round = Columns(segs, upsideDown: pointsDown)
        for k in 0...segs {
            let phi = round.angle(k), n = sideNormal(phi)
            b.vertex(Vector3(cos(phi) * topRadius, hy, sin(phi) * topRadius), normal: n, uv: round.uv(k, down: 0))
            b.vertex(Vector3(cos(phi) * bottomRadius, -hy, sin(phi) * bottomRadius), normal: n, uv: round.uv(k, down: 1))
        }
        for k in round.inOrder {
            let top = UInt32(k * 2), bot = top + 1
            // A ring of no width is a point, and the half of the quad along it
            // has no area.
            if topRadius > 0 { b.triangle(top, top + 2, top + 3) }
            if bottomRadius > 0 { b.triangle(top, top + 3, bot) }
        }
        // Caps only where a ring has width.
        if topRadius > 0 { b.disk(y: hy, radius: topRadius, segments: segs, facingUp: true) }
        if bottomRadius > 0 { b.disk(y: -hy, radius: bottomRadius, segments: segs, facingUp: false) }
        if pointsDown { b.turnOver() }
        return b.mesh(closed: true)
    }

    /// A square-base pyramid centered at the origin, `width` (x) × `depth` (z) base
    /// at `-height/2` rising to an apex at `+height/2`. Faceted: four flat triangular
    /// sides plus a flat base. A negative `height` points the pyramid down.
    ///
    /// Each side shows the triangle a picture leaves between its lower corners
    /// and the middle of its upper edge, and the base shows it whole.
    static func pyramid(width: Double = 1, depth: Double = 1, height: Double = 1) -> Mesh {
        let hx = abs(width) / 2, hz = abs(depth) / 2, hy = abs(height) / 2
        let apex = Vector3(0, hy, 0)
        let c0 = Vector3(-hx, -hy, -hz), c1 = Vector3(hx, -hy, -hz)
        let c2 = Vector3(hx, -hy, hz),  c3 = Vector3(-hx, -hy, hz)
        // Each slope's normal from its own pitch, which it keeps when the side
        // it stands on has no width.
        let overX = Vector3(hy * 2, hx, 0).direction(or: .unitX)
        let overZ = Vector3(0, hz, hy * 2).direction(or: .unitZ)
        var b = Builder()
        // Each side from the corner under the left of its picture, which stands
        // the other way up on a pyramid that will be turned over.
        let cut = height < 0 ? [Vector2(1, 0), Vector2(0, 0), Vector2(0.5, 1)]
                             : [Vector2(0, 1), Vector2(1, 1), Vector2(0.5, 0)]
        b.triangle(c1, c0, apex, normal: Vector3(0, overZ.y, -overZ.z), uvs: cut)
        b.triangle(c2, c1, apex, normal: overX, uvs: cut)
        b.triangle(c3, c2, apex, normal: overZ, uvs: cut)
        b.triangle(c0, c3, apex, normal: Vector3(-overX.x, overX.y, 0), uvs: cut)
        b.quad(c0, c1, c2, c3, normal: -.unitY)
        if height < 0 { b.turnOver() }
        return b.mesh(closed: true)
    }

    /// A helix (coiled tube, like a spring), its axis along y. `turns` full coils
    /// over `height` world units; `radius` is the coil radius and `tube` the tube's
    /// own radius. `segments` samples the path, `sides` the tube cross-section.
    /// Its two ends are closed with flat disks; `capped: false` leaves them open,
    /// the coil of a pipe. A picture lies on it as on any `tube(along:)`.
    static func helix(radius: Double = 0.5, tube: Double = 0.12, turns: Double = 3,
                      height: Double = 1, segments: Int = 240, sides: Int = 12,
                      capped: Bool = true) -> Mesh {
        let n = Mesh.held(segments, atLeast: 8, layers: 5, of: "a helix")
        let total = turns * 2 * .pi
        var path: [Vector3] = []
        path.reserveCapacity(n + 1)
        for i in 0...n {
            let f = Double(i) / Double(n)
            let a = f * total
            path.append(Vector3(cos(a) * radius, (f - 0.5) * height, sin(a) * radius))
        }
        // Whole turns with no rise end where they began, to the last bit.
        if height == 0, turns != 0, turns == turns.rounded() { path[n] = path[0] }
        // The way the coil runs at its two ends, from the curve itself: read
        // from the first step it would lean half a step's turn inward, and the
        // end rings with it.
        func runs(_ a: Double) -> Vector3 { Vector3(-sin(a) * radius * total, height, cos(a) * radius * total) }
        return Mesh.tube(along: path, radius: tube, sides: sides, closed: false, capped: capped,
                         ends: (runs(0), runs(total)))
    }

    /// A regular icosahedron (20 triangular faces) centered at the origin, its
    /// vertices on a sphere of `radius`. Faceted (one flat normal per face).
    static func icosahedron(radius: Double = 0.5) -> Mesh {
        let v = Mesh.icosahedronVertices
        var b = Builder()
        for f in Mesh.icosahedronFaces {
            b.polygonFlat([v[f.0], v[f.1], v[f.2]], scale: abs(radius))
        }
        return b.mesh(closed: true)
    }

    /// A regular dodecahedron (12 pentagonal faces) centered at the origin, its
    /// vertices on a sphere of `radius`. Built as the dual of the icosahedron — its
    /// vertices are that solid's face centroids, its faces ring each of its vertices
    /// — so the connectivity is derived, not a hand-typed (error-prone) table.
    /// Faceted (one flat normal per pentagon).
    static func dodecahedron(radius: Double = 0.5) -> Mesh {
        let ico = Mesh.icosahedronVertices
        let faces = Mesh.icosahedronFaces
        // One dodecahedron vertex per icosahedron face: its (radial) centroid.
        let dodeca = faces.map { f -> Vector3 in
            ((ico[f.0] + ico[f.1] + ico[f.2]) / 3).normalized
        }
        var b = Builder()
        // One dodecahedron face per icosahedron vertex: the ring of face-centroids
        // around it, ordered by angle in the plane perpendicular to the vertex.
        for vi in 0..<ico.count {
            var incident: [Int] = []
            for (fi, f) in faces.enumerated() where f.0 == vi || f.1 == vi || f.2 == vi {
                incident.append(fi)
            }
            guard incident.count >= 3 else { continue }
            let axis = ico[vi].normalized
            func projected(_ p: Vector3) -> Vector3 { p - axis * p.dot(axis) }
            let ref = projected(dodeca[incident[0]]).normalized
            let side = axis.cross(ref)
            let ordered = incident.sorted { a, c in
                let pa = projected(dodeca[a]), pc = projected(dodeca[c])
                return atan2(pa.dot(side), pa.dot(ref)) < atan2(pc.dot(side), pc.dot(ref))
            }
            b.polygonFlat(ordered.map { dodeca[$0] }, scale: abs(radius))
        }
        return b.mesh(closed: true)
    }

    /// A (p, q) torus knot centered at the origin: a tube swept along the knot curve
    /// that winds `p` times around the axis and `q` times around the hole (coprime p,
    /// q give a true knot; two with a common factor wind the simpler loop, traced
    /// once). `radius` sizes the knot, `tube` the tube's own radius.
    static func torusKnot(p: Int = 2, q: Int = 3, radius: Double = 0.5, tube: Double = 0.16,
                          segments: Int = 240, sides: Int = 14) -> Mesh {
        let n = Mesh.held(segments, atLeast: 16, layers: 4, of: "a torus knot")
        // A shared factor is a loop gone round that many times over, one tube
        // laid on another.
        var factor = p.magnitude, rest = q.magnitude
        while rest != 0 { (factor, rest) = (rest, factor % rest) }
        let common = Double(max(factor, 1))
        var path: [Vector3] = []
        path.reserveCapacity(n)
        for i in 0..<n {     // closed loop — don't duplicate the last point
            let t = Double(i) / Double(n) * 2 * .pi
            let pt = Double(p) / common * t, qt = Double(q) / common * t
            let r = 2 + cos(qt)
            // Standard torus-knot curve, remapped so the winding axis is y (upright).
            path.append(Vector3(r * cos(pt), sin(qt), r * sin(pt)) * (radius / 3))
        }
        return Mesh.tube(along: path, radius: tube, sides: sides, closed: true)
    }

    /// A regular tetrahedron (4 triangular faces) centered at the origin, vertices
    /// on a sphere of `radius`. Faceted.
    static func tetrahedron(radius: Double = 0.5) -> Mesh {
        let v = [Vector3(1, 1, 1), Vector3(1, -1, -1), Vector3(-1, 1, -1), Vector3(-1, -1, 1)]
            .map { $0.normalized }
        var b = Builder()
        for f in [(0, 1, 2), (0, 3, 1), (0, 2, 3), (1, 3, 2)] {
            b.polygonFlat([v[f.0], v[f.1], v[f.2]], scale: abs(radius))
        }
        return b.mesh(closed: true)
    }

    /// A regular octahedron (8 triangular faces) centered at the origin, vertices on
    /// a sphere of `radius`. Faceted.
    static func octahedron(radius: Double = 0.5) -> Mesh {
        let v = [Vector3(1, 0, 0), Vector3(-1, 0, 0), Vector3(0, 1, 0),
                 Vector3(0, -1, 0), Vector3(0, 0, 1), Vector3(0, 0, -1)]
        var b = Builder()
        for f in [(0, 2, 4), (2, 1, 4), (1, 3, 4), (3, 0, 4),
                  (2, 0, 5), (1, 2, 5), (3, 1, 5), (0, 3, 5)] {
            b.polygonFlat([v[f.0], v[f.1], v[f.2]], scale: abs(radius))
        }
        return b.mesh(closed: true)
    }

    /// A capsule (a cylinder with hemispherical caps) centered at the origin, its
    /// axis along y. `height` is the length of the straight cylindrical section
    /// (total height is `height + 2·radius`). `segments` divisions around, `rings`
    /// latitude bands per hemisphere. Normals are radial from the nearer cap center.
    ///
    /// A picture goes round it as round a `sphere` and runs from the top to the
    /// bottom by the distance walked over the surface, so the straight part and
    /// the two ends show it at one scale.
    static func capsule(radius: Double = 0.4, height: Double = 0.8,
                        segments: Int = 32, rings: Int = 8) -> Mesh {
        let radius = abs(radius), hy = abs(height) / 2
        let (segs, rng) = Mesh.held(segments, atLeast: 3, by: rings, atLeast: 1, copies: 2, of: "a capsule")
        var b = Builder(vertices: (segs + 1) * (rng + 1) * 2, quads: segs * (rng * 2 + 1))
        // Ring list: top hemisphere (offset +hy) then bottom (offset −hy). The two
        // equator rings (one per hemisphere) bound the cylinder wall between them.
        var rowOffsets: [(theta: Double, yOffset: Double)] = []
        for i in 0...rng { rowOffsets.append((Double(i) / Double(rng) * .pi / 2, hy)) }
        for i in 0...rng { rowOffsets.append((.pi / 2 + Double(i) / Double(rng) * .pi / 2, -hy)) }
        let round = Columns(segs), overall = .pi * radius + hy * 2
        for (i, row) in rowOffsets.enumerated() {
            let st = sin(row.theta), ct = cos(row.theta)
            let walked = row.theta * radius + (hy - row.yOffset)
            let down = overall > 0 ? walked / overall : Double(i) / Double(rowOffsets.count - 1)
            for k in 0...segs {
                let phi = round.angle(k), n = Vector3(st * cos(phi), ct, st * sin(phi))
                b.vertex(Vector3(n.x * radius, n.y * radius + row.yOffset, n.z * radius), normal: n,
                         uv: round.uv(k, down: down))
            }
        }
        let stride = segs + 1, order = round.inOrder
        for i in 0..<(rowOffsets.count - 1) {
            for k in order {
                let a = UInt32(i * stride + k)
                let down = UInt32((i + 1) * stride + k)
                b.gridQuad(a, a + 1, down + 1, down)
            }
        }
        return b.mesh(closed: true)
    }

    /// A box with rounded edges and corners centered at the origin, `width` (x) ×
    /// `height` (y) × `depth` (z), the edges filleted by `radius`. `segments` is the
    /// per-face grid resolution (higher = smoother rounding). Each face's grid gives
    /// the rounding along its two edges a quarter of its lines or more, at even
    /// turns, and the flat between them the rest, so a long box with a small radius
    /// rounds as smoothly as a cube.
    ///
    /// A picture sits on each face the way it sits on a `box`, measured over the
    /// surface along the middle of the face, so it runs on round each edge at the
    /// same scale and meets the next face's halfway. Toward a corner, where the
    /// surface closes in both ways, it draws together.
    static func roundedBox(width: Double = 1, height: Double = 1, depth: Double = 1,
                           radius: Double = 0.15, segments: Int = 20) -> Mesh {
        let hx = abs(width) / 2, hy = abs(height) / 2, hz = abs(depth) / 2
        let r = max(min(radius, min(hx, min(hy, hz))), 0)
        let (segs, _) = Mesh.held(segments, atLeast: 1, by: segments, atLeast: 1, copies: 6, of: "a rounded box")

        /// A grid line across a face: the place on the inset core it stands
        /// over, and how far the surface leans there toward the face's edge,
        /// as a slope (0 on the flat, 1 at the edge, where the next face leans
        /// back as far to meet it).
        struct Line {
            let core: Double, lean: Double
            /// How far along the face the line stands, 0 to 1 by the length walked
            /// along the middle of it.
            var across = 0.5
        }
        func lines(_ half: Double) -> [Line] {
            let flat = half - r
            guard r > 0 else {
                return (0...segs).map { Line(core: (Double($0) / Double(segs) * 2 - 1) * half, lean: 0) }
            }
            // An edge's share of the lines: what an even grid would give it, and
            // at least a quarter. With no flat the two edges meet, and the lines
            // are shared between them.
            let even = (Double(segs) * (r / half / 2)).int(rounded: .toNearestOrAwayFromZero) ?? 0
            let round = min(max((segs + 1) / 4, even), (segs - 1) / 2)
            return (0...segs).map { i in
                if flat <= half * 1e-9 {
                    return Line(core: 0, lean: tan((Double(i) / Double(segs) * 2 - 1) * .pi / 4))
                }
                if round == 0, i == 0 || i == segs { return Line(core: i == 0 ? -flat : flat, lean: i == 0 ? -1 : 1) }
                if i < round { return Line(core: -flat, lean: -tan(Double(round - i) / Double(round) * .pi / 4)) }
                if i > segs - round { return Line(core: flat, lean: tan(Double(i - segs + round) / Double(round) * .pi / 4)) }
                let span = segs - round * 2
                return Line(core: (Double(i - round) / Double(span) * 2 - 1) * flat, lean: 0)
            }
        }
        func measured(_ half: Double) -> [Line] {
            let reach = half - r + r * .pi / 4
            return lines(half).enumerated().map { i, line in
                let walked = line.core + r * atan(line.lean)
                let even = Double(i) / Double(segs), share = (walked / reach + 1) / 2
                return Line(core: line.core, lean: line.lean, across: share.isFinite ? share : even)
            }
        }
        let alongX = measured(hx), alongY = measured(hy), alongZ = measured(hz)
        var b = Builder(vertices: 6 * (segs + 1) * (segs + 1), quads: 6 * segs * segs)
        // Each face: a (segs+1)² grid over the two tangent axes, pushed out from the
        // inset core. `axis` is the face's outward unit, `uAxis`/`vAxis` span it.
        // The two span axes are listed so that `uAxis × vAxis` is the face's own
        // outward direction, which is what makes every quad below come out wound
        // the same way round the solid; listed the other way, half the faces
        // wind inward and the box has no consistent inside. `picture` is the uv
        // at a place `u` and `v` along those two axes: right and up on the side
        // it shows from outside.
        typealias Face = (axis: Vector3, uAxis: Vector3, vAxis: Vector3, out: Double, u: [Line], v: [Line],
                          picture: (Double, Double) -> Vector2)
        let faces: [Face] = [
            (.unitX, .unitY, .unitZ, hx, alongY, alongZ, { y, z in Vector2(1 - z, 1 - y) }),
            (-.unitX, .unitZ, .unitY, hx, alongZ, alongY, { z, y in Vector2(z, 1 - y) }),
            (.unitY, .unitZ, .unitX, hy, alongZ, alongX, { z, x in Vector2(x, z) }),
            (-.unitY, .unitX, .unitZ, hy, alongX, alongZ, { x, z in Vector2(x, 1 - z) }),
            (.unitZ, .unitX, .unitY, hz, alongX, alongY, { x, y in Vector2(x, 1 - y) }),
            (-.unitZ, .unitY, .unitX, hz, alongY, alongX, { y, x in Vector2(1 - x, 1 - y) }),
        ]
        for face in faces {
            let base = b.nextIndex
            let center = face.axis * (face.out - r)
            for v in face.v {
                for u in face.u {
                    let n = (face.axis + face.uAxis * u.lean + face.vAxis * v.lean).normalized
                    b.vertex(center + face.uAxis * u.core + face.vAxis * v.core + n * r, normal: n,
                             uv: face.picture(u.across, v.across))
                }
            }
            let stride = segs + 1
            for iv in 0..<segs {
                for iu in 0..<segs {
                    let a = base + UInt32(iv * stride + iu)
                    let down = base + UInt32((iv + 1) * stride + iu)
                    b.gridQuad(a, a + 1, down + 1, down)
                }
            }
        }
        return b.mesh(closed: true)
    }

    /// A rounded cube `size` on each edge, edges filleted by `radius`.
    static func roundedBox(size: Double, radius: Double = 0.15, segments: Int = 20) -> Mesh {
        roundedBox(width: size, height: size, depth: size, radius: radius, segments: segments)
    }

    /// A geodesic sphere built by subdividing an icosahedron `subdivisions` times and
    /// projecting onto a sphere of `radius` — evenly sized triangles with no pole
    /// pinching (unlike the UV `sphere`). Smooth (radial) normals. It is the one
    /// solid that carries no texture coordinates, since its triangles have no
    /// rows for a picture to lie along: put a picture on a `sphere`, or use
    /// `triplanarTextured(_:)`. Each
    /// subdivision is four times the triangles, so the count is held at 8, which
    /// is over a million of them.
    static func icosphere(radius: Double = 0.5, subdivisions: Int = 2) -> Mesh {
        var tris: [(Vector3, Vector3, Vector3)] = Mesh.icosahedronFaces.map {
            (Mesh.icosahedronVertices[$0.0], Mesh.icosahedronVertices[$0.1], Mesh.icosahedronVertices[$0.2])
        }
        for _ in 0..<min(max(subdivisions, 0), 8) {
            var next: [(Vector3, Vector3, Vector3)] = []
            next.reserveCapacity(tris.count * 4)
            for t in tris {
                let ab = ((t.0 + t.1) * 0.5).normalized
                let bc = ((t.1 + t.2) * 0.5).normalized
                let ca = ((t.2 + t.0) * 0.5).normalized
                next.append((t.0, ab, ca))
                next.append((ab, t.1, bc))
                next.append((ca, bc, t.2))
                next.append((ab, bc, ca))
            }
            tris = next
        }
        let radius = abs(radius)
        var b = Builder(vertices: tris.count * 3, quads: tris.count / 2, pictured: false)
        for t in tris {
            let i = b.nextIndex
            b.vertex(t.0 * radius, normal: t.0)
            b.vertex(t.1 * radius, normal: t.1)
            b.vertex(t.2 * radius, normal: t.2)
            b.triangle(i, i + 1, i + 2)
        }
        return b.mesh(closed: true)
    }

    /// A Möbius strip — a band with a half-twist, the classic one-sided surface.
    /// `radius` is the loop radius, `width` the band's width. `segments` around the
    /// loop, `sides` across the band. A picture runs once round the loop, its
    /// height across the band, and meets itself turned over, as the band does.
    static func mobius(radius: Double = 0.5, width: Double = 0.3,
                       segments: Int = 140, sides: Int = 12) -> Mesh {
        Mesh.twistedSurface(uSteps: segments, vSteps: sides, vClosed: false) { uu, vv in
            let phi = uu * 2 * .pi
            let t = (vv - 0.5) * width
            let r = radius + t * cos(phi / 2)
            return Vector3(r * cos(phi), t * sin(phi / 2), r * sin(phi))
        }
    }

    /// A Klein bottle (the figure-8 immersion) centered at the origin — a closed,
    /// one-sided surface. `scale` sizes it; `segments`/`sides` set the grid density.
    /// A picture runs once round the loop and once round the tube.
    static func klein(scale: Double = 0.22, segments: Int = 100, sides: Int = 40) -> Mesh {
        Mesh.twistedSurface(uSteps: segments, vSteps: sides, vClosed: true) { uu, vv in
            let u = uu * 2 * .pi, v = vv * 2 * .pi, half = uu * .pi
            let common = 2 + cos(half) * sin(v) - sin(half) * sin(2 * v)
            let x = common * cos(u)
            let y = common * sin(u)
            let z = sin(half) * sin(v) + cos(half) * sin(2 * v)
            return Vector3(x, z, y) * scale   // remap so the bottle stands upright (y up)
        }
    }

    /// A superellipsoid centered at the origin: a sphere (`e1 = e2 = 1`) that morphs
    /// toward a box (`e → 0`) or an octahedron (`e → 2`) as the exponents change.
    /// `e1` shapes it pole-to-pole, `e2` around the equator. A generative-art toy.
    /// A picture wraps it as it wraps a `sphere`.
    static func superellipsoid(radius: Double = 0.5, e1: Double = 0.5, e2: Double = 0.5,
                               segments: Int = 64, rings: Int = 32) -> Mesh {
        func sp(_ base: Double, _ e: Double) -> Double {
            (base < 0 ? -1.0 : 1.0) * pow(abs(base), max(e, 0))
        }
        return Mesh.sphericalProduct(radius: radius, segments: segments, rings: rings) { omega in
            Vector2(sp(cos(omega), e2), sp(sin(omega), e2))
        } upright: { eta in
            Vector2(sp(cos(eta), e1), sp(sin(eta), e1))
        }
    }

    /// A 3D supershape (Gielis superformula) centered at the origin — a handful of
    /// parameters sweep through an enormous range of organic, star, and flower-like
    /// forms. `m` sets the symmetry (lobe count); `n1`/`n2`/`n3` shape the lobes.
    /// `m = 0, n* = 1` is a sphere. The same superformula shapes both latitude and
    /// longitude. Great driven by `time` or a `@Param`. A picture wraps it as it
    /// wraps a `sphere`.
    static func supershape(radius: Double = 0.5, m: Double = 7, n1: Double = 0.2,
                           n2: Double = 1.7, n3: Double = 1.7,
                           segments: Int = 120, rings: Int = 60) -> Mesh {
        func sf(_ angle: Double) -> Double {
            let t = m * angle / 4
            let denom = pow(abs(cos(t)), n2) + pow(abs(sin(t)), n3)
            guard denom > 1e-9, abs(n1) > 1e-9 else { return 0 }
            let r = pow(denom, -1 / n1)
            return r.isFinite ? min(r, 4) : 0
        }
        return Mesh.sphericalProduct(radius: radius, segments: segments, rings: rings) { phi in
            Vector2(cos(phi), sin(phi)) * sf(phi)
        } upright: { theta in
            Vector2(cos(theta), sin(theta)) * sf(theta)
        }
    }

    /// Extrude a closed 2D outline (in the x–y plane) into a solid `depth` deep
    /// along z, centered on z = 0 — a flat shape pushed into 3D. The front and back
    /// faces come from triangulating the outline (so any shape works, including the
    /// `Profile` helpers); the side walls connect the two. See the `Shape` overload
    /// for holed shapes.
    static func extrude(_ outline: [Vector2], depth: Double = 0.5) -> Mesh {
        extrude(Shape(outline, closed: true), depth: depth)
    }

    /// Extrude a 2D `Shape` (in the x–y plane) into a solid `depth` deep along z,
    /// centered on z = 0. Honors the shape's fill rule and holes — the caps come
    /// from `Shape.triangulatedFill()`, and a wall is raised along every closed
    /// contour (outer boundary and holes alike), facing out of the solid
    /// whichever way the contour was drawn. A corner sharper than 30° keeps a
    /// hard edge and a gentler one is smoothed, the sweep's own rule, so a
    /// square stays square and a disk's side reads round. The bridge from
    /// Ollin's 2D vector geometry (`Path`, the shape booleans, the `Profile`
    /// helpers) into 3D.
    ///
    /// A picture lies on it as on a `sweep` along z. Each face shows it stretched
    /// to the shape's bounds, the right way round from outside, with the shape's
    /// +y at the picture's top. The walls carry it once round each outline by
    /// walked length, its upper edge at the back.
    static func extrude(_ shape: Shape, depth: Double = 0.5) -> Mesh {
        extrude(shape, depth: depth, picture: nil)
    }

    /// The extrusion with its two faces' picture laid over the bounds `picture`
    /// rather than the shape's own, for a shape that is one part of a larger one.
    internal static func extrude(_ shape: Shape, depth: Double, picture: CapMap?) -> Mesh {
        let hz = abs(depth) / 2
        var b = Builder()
        let (walls, tris) = shape.walls()
        let box = picture ?? CapMap(tris)
        // Front (+z) and back (−z) caps from the triangulated fill.
        var k = 0
        while k + 2 < tris.count {
            let a = tris[k], bb = tris[k + 1], c = tris[k + 2]
            b.triangleFlatZ(a, bb, c, z: hz, normal: .unitZ, picture: box)
            b.triangleFlatZ(a, c, bb, z: -hz, normal: -.unitZ, picture: box)
            k += 3
        }
        // Side walls along each closed contour, which runs with the fill on its
        // left, so out of the solid is to its right.
        for points in walls {
            let m = points.count
            let edges = points.indices.map { (points[($0 + 1) % m] - points[$0]).normalized }
            func outward(_ d: Vector2) -> Vector3 { Vector3(d.y, -d.x, 0) }
            /// The wall's normal at a point both its edges share, or `nil`
            /// where they keep their own.
            func shared(_ i: Int) -> Vector3? {
                guard !Shape.turnsSharply(edges[(i - 1 + m) % m], edges[i]) else { return nil }
                return outward((points[(i + 1) % m] - points[(i - 1 + m) % m]).normalized)
            }
            let around = points.indices.reduce(0) { $0 + (points[($1 + 1) % m] - points[$1]).length }
            var walked = 0.0
            for e in 0..<m {
                let p0 = points[e], p1 = points[(e + 1) % m], n = outward(edges[e])
                let n0 = shared(e) ?? n, n1 = shared((e + 1) % m) ?? n
                let u0 = 1 - walked / around
                walked += (p1 - p0).length
                let u1 = e == m - 1 ? 0 : 1 - walked / around
                let i = b.nextIndex
                b.vertex(Vector3(p0.x, p0.y, hz), normal: n0, uv: Vector2(u0, 1))
                b.vertex(Vector3(p1.x, p1.y, hz), normal: n1, uv: Vector2(u1, 1))
                b.vertex(Vector3(p1.x, p1.y, -hz), normal: n1, uv: Vector2(u1, 0))
                b.vertex(Vector3(p0.x, p0.y, -hz), normal: n0, uv: Vector2(u0, 0))
                b.gridQuad(i, i + 3, i + 2, i + 1)
            }
        }
        // An outline too small to fill leaves the walls alone.
        return b.mesh(closed: !tris.isEmpty)
    }

    /// Revolve a 2D `silhouette` around the y-axis to build a surface of revolution
    /// — a vase, bowl, goblet, or lamp from its side profile. Each point's `x` is its
    /// distance from the axis (≥ 0) and `y` its height; `segments` is the number of
    /// divisions around.
    ///
    /// List the profile up or down: the surface faces out of the solid it
    /// encloses either way. A corner of the profile sharper than 30° keeps a hard
    /// edge all the way round and a gentler one is smoothed, so a drum's lid is
    /// flat and a ball is round; a point listed twice keeps its edge hard however
    /// gentle the turn. Where the profile ends on the axis the surface closes
    /// there, and a profile that ends where it began closes into a ring.
    ///
    /// A picture goes round it as round a `cylinder`, and along the profile by
    /// walked length, from the end that is the top of the outside.
    static func lathe(_ silhouette: [Vector2], segments: Int = 48) -> Mesh {
        var points = silhouette.filter { $0.x.isFinite && $0.y.isFinite }
        guard points.count >= 2 else { return Mesh(positions: [], indices: []) }
        if points.allSatisfy({ $0.x <= 0 }) { points = points.map { Vector2(-$0.x, $0.y) } }
        let last = points.count - 1
        // Judged against the profile's own size, wherever up the axis it stands.
        let near = points.reduce(0) { max($0, abs($1.x), abs($1.y - points[0].y)) } * 1e-9
        let ring = last >= 3 && (points[0] - points[last]).length <= near
        let edges = (0..<last).map { (points[$0 + 1] - points[$0]).normalized }

        // The profile as rows: a point, the side it faces, and whether the
        // surface runs on from it to the next row. A hard corner is two rows.
        var rows: [(point: Vector2, normal: Vector2, runsOn: Bool, walked: Double)] = []
        var walked = 0.0
        func facing(_ d: Vector2) -> Vector2 { d.lengthSquared > 0 ? Vector2(d.y, -d.x) : Vector2(1, 0) }
        for j in 0...last {
            let before = j > 0 ? edges[j - 1] : (ring ? edges[last - 1] : .zero)
            let after = j < last ? edges[j] : (ring ? edges[0] : .zero)
            let p = points[j]
            if j > 0 { walked += (p - points[j - 1]).length }
            if before == .zero || after == .zero {
                let d = after == .zero ? before : after
                // On the axis the surface meets its own other side. Where the two
                // meet flatter than a hard corner it is round there, and faces
                // along the axis.
                let onAxis = abs(p.x) <= near && (j == 0 || j == last)
                let round = onAxis && d.x != 0 && !Shape.turnsSharply(d, Vector2(d.x, -d.y))
                rows.append((p, round ? Vector2(0, d.x > 0 ? -1 : 1) : facing(d), j < last && edges[j] != .zero, walked))
            } else if Shape.turnsSharply(before, after) {
                if j > 0 { rows.append((p, facing(before), false, walked)) }
                if j < last { rows.append((p, facing(after), true, walked)) }
            } else {
                let next = points[j < last ? j + 1 : 1], previous = points[j > 0 ? j - 1 : last - 1]
                rows.append((p, facing((next - previous).normalized), j < last, walked))
            }
        }
        // Listed upward the surface faces away from the axis. What the profile
        // encloses says which way it was listed: the volume round the axis under
        // each step, which runs negative for a profile listed down.
        var volume = 0.0, scale = 0.0
        for j in 0..<last {
            let a = points[j], c = points[j + 1]
            let step = (a.x * a.x + a.x * c.x + c.x * c.x) * (c.y - a.y)
            volume += step
            scale += abs(step)
        }
        let turned = volume < -1e-9 * scale

        let count = rows.count
        let segs = Mesh.held(segments, atLeast: 3, layers: count, of: "a lathe")
        var b = Builder(vertices: (segs + 1) * count, quads: segs * (count - 1))
        let round = Columns(segs)
        for k in 0...segs {
            let phi = round.angle(k), c = cos(phi), s = sin(phi)
            for row in rows {
                let p = row.point, n = turned ? -row.normal : row.normal
                let along = walked > 0 ? row.walked / walked : 0
                b.vertex(Vector3(p.x * c, p.y, p.x * s), normal: Vector3(n.x * c, n.y, n.x * s),
                         uv: round.uv(k, down: turned ? along : 1 - along))
            }
        }
        for k in round.inOrder {
            for j in 0..<(count - 1) where rows[j].runsOn {
                let a = UInt32(k * count + j), down = UInt32((k + 1) * count + j)
                if turned {
                    b.gridQuad(a, down, down + 1, a + 1)
                } else {
                    b.gridQuad(a, a + 1, down + 1, down)
                }
            }
        }
        // Closed when the silhouette's two ends meet the axis, or each other.
        return b.mesh(closed: (abs(points[0].x) <= near && abs(points[last].x) <= near) || ring)
    }
}

/// Closed 2D outlines for `Mesh.extrude` / `drawExtrude` — the same flat shapes a
/// 2D tool offers (rectangle, ellipse, triangle, polygon, star), centered at the
/// origin in the x–y plane and wound counter-clockwise. Each returns a point list,
/// so you can also feed your own.
public enum Profile {
    /// An axis-aligned rectangle, `width` × `height`.
    public static func rectangle(width: Double = 1, height: Double = 1) -> [Vector2] {
        let hx = width / 2, hy = height / 2
        return [Vector2(-hx, -hy), Vector2(hx, -hy), Vector2(hx, hy), Vector2(-hx, hy)]
    }

    /// An ellipse with the given radii, sampled into `segments` points.
    public static func ellipse(radiusX: Double = 0.5, radiusY: Double = 0.5, segments: Int = 48) -> [Vector2] {
        let n = min(max(segments, 3), Curve3D.mostPoints)
        return (0..<n).map {
            let a = Double($0) / Double(n) * 2 * .pi
            return Vector2(cos(a) * radiusX, sin(a) * radiusY)
        }
    }

    /// An upward-pointing isosceles triangle, `width` wide and `height` tall.
    public static func triangle(width: Double = 1, height: Double = 1) -> [Vector2] {
        let hx = width / 2, hy = height / 2
        return [Vector2(-hx, -hy), Vector2(hx, -hy), Vector2(0, hy)]
    }

    /// A regular polygon with `sides` sides on a circle of `radius`.
    public static func polygon(sides: Int = 6, radius: Double = 0.5) -> [Vector2] {
        let n = min(max(sides, 3), Curve3D.mostPoints)
        return (0..<n).map {
            let a = Double($0) / Double(n) * 2 * .pi + .pi / 2
            return Vector2(cos(a) * radius, sin(a) * radius)
        }
    }

    /// A star with `points` points alternating between `outerRadius` and `innerRadius`.
    public static func star(points: Int = 5, outerRadius: Double = 0.5, innerRadius: Double = 0.22) -> [Vector2] {
        let p = min(max(points, 2), Curve3D.mostPoints)
        return (0..<(p * 2)).map {
            let a = Double($0) / Double(p * 2) * 2 * .pi + .pi / 2
            let r = $0 % 2 == 0 ? outerRadius : innerRadius
            return Vector2(cos(a) * r, sin(a) * r)
        }
    }
}

// MARK: - Swept tube + polyhedron data (shared by the generators above)

extension Mesh {

    /// Sweep a circular tube of `radius` along a polyline `path`, with `sides`
    /// around the cross-section — the basis for `helix` and `torusKnot`, and a
    /// general way to thicken any 3D curve (a `PointCloud`-style path, a sampled
    /// `Path`) into a solid. Its rings ride the same frames as a `Curve3D`
    /// (rotation-minimizing, by double reflection), so the tube doesn't twist
    /// along the curve; `closed` joins the last ring back to the first and
    /// unwinds the loop's leftover turn so there's no seam. Where the path turns
    /// a corner sharper than 30° the two legs meet in a miter and keep their
    /// width and their edge. An open path's two ends are closed with flat disks;
    /// `capped: false` leaves them open, for a pipe to look into. For any other
    /// cross-section, or one that turns or tapers on the way, see
    /// `sweep(_:along:scale:twist:capped:)`.
    ///
    /// A picture goes once round the tube, and once along the path from its start,
    /// at the picture's top, to its end. Each flat end shows it whole, cut to the
    /// disk, the way up a capped sweep shows it.
    public static func tube(along path: [Vector3], radius: Double = 0.1,
                            sides: Int = 12, closed: Bool = false, capped: Bool = true) -> Mesh {
        tube(along: path, radius: radius, sides: sides, closed: closed, capped: capped, ends: nil)
    }

    /// The tube, with the way the path runs at its two `ends` when the caller
    /// knows it better than the points say.
    static func tube(along path: [Vector3], radius: Double, sides: Int, closed: Bool, capped: Bool,
                     ends: (Vector3, Vector3)?) -> Mesh {
        let radius = abs(radius)
        guard path.count >= 2 else { return Mesh(positions: [], indices: []) }

        // The first ring starts off the tangent crossed with world up (or with
        // x when the path starts straight up or down).
        let curve = Curve3D(path, closed: closed, ends: ends, startNormal: { tangent in
            let up = abs(tangent.dot(.unitY)) > 0.99 ? Vector3.unitX : .unitY
            return tangent.cross(up).normalized
        })
        // A closed tube's last ring lies on its first, so a picture's lower edge
        // can meet its upper one.
        var rings = curve.rings()
        rings = curve.leaned(rings, reach: [Double](repeating: radius, count: rings.count))
        // A tube of no width has no ends to close.
        let ends = !closed && capped && radius > 0 ? 2 : 0
        let sds = Mesh.held(sides, atLeast: 3, layers: rings.count + ends, of: "a tube")

        var b = Builder(vertices: (rings.count + ends) * (sds + 1), quads: rings.count * sds)
        let stride = sds + 1
        let around = (0...sds).map { j -> Vector2 in
            let phi = Double(j) / Double(sds) * 2 * .pi
            return Vector2(cos(phi), sin(phi))
        }
        for ring in rings {
            for (j, dir) in around.enumerated() {
                b.vertex(ring.place(dir * radius), normal: ring.leg.normal * dir.x + ring.leg.binormal * dir.y,
                         uv: Vector2(1 - Double(j) / Double(sds), ring.fraction))
            }
        }
        for i in 0..<(rings.count - 1) where !rings[i].closes {
            let a0 = i * stride, a1 = (i + 1) * stride
            for j in 0..<sds {
                b.gridQuad(UInt32(a0 + j), UInt32(a0 + j + 1),
                           UInt32(a1 + j + 1), UInt32(a1 + j))
            }
        }
        guard !closed else { return b.mesh(closed: true) }
        // An open path that comes back to its start the way it set out has joined
        // itself, its last ring on its first or some sides further round, and a
        // disk on each side of the join would be a wall across it.
        let first = rings[0], last = rings[rings.count - 1]
        let begins = around.dropLast().map { first.place($0 * radius) }
        let finishes = around.dropLast().map { last.place($0 * radius) }
        let near = min(radius, curve.length) * 1e-9
        let joined = curve.length > 0 && begins.indices.contains { turned in
            finishes.indices.allSatisfy { (begins[($0 + turned) % sds] - finishes[$0]).length <= near }
        }
        guard !joined else { return b.mesh(closed: true) }
        if ends > 0 {
            // The rings start on one side of the path and a sweep's shape on
            // another, so the picture on a disk is turned by the angle between.
            let start = curve.frames[0], upright = Curve3D.uprightNormal(start.tangent)
            let right = Vector2(upright.dot(start.normal), upright.dot(start.binormal))
            b.disk(on: first, radius: radius, around: around.dropLast(), right: right, facingOn: false)
            b.disk(on: last, radius: radius, around: around.dropLast(), right: right, facingOn: true)
        }
        return b.mesh(closed: capped)
    }

    /// Rotate `v` around a unit `axis` by `angle` radians (Rodrigues' formula).
    static func rotate(_ v: Vector3, around axis: Vector3, by angle: Double) -> Vector3 {
        let c = cos(angle), s = sin(angle)
        return v * c + axis.cross(v) * s + axis * (axis.dot(v) * (1 - c))
    }

    /// Build a surface with one side only from a `(u, v) → position` function
    /// over a grid: a band that comes back to its start turned over, so the last
    /// row lies on the first with `v` running the other way (`f(1, v)` is
    /// `f(0, 1 - v)`). `u`/`v` run 0…1; `vClosed` wraps across the band.
    ///
    /// Normals are central differences, read past either end of `u` through the
    /// turn. The last row is its own, not the first one again: the two lie in one
    /// place and face opposite ways, as a surface with one side must somewhere.
    /// Across a closed band the last column is the first one again, where a
    /// picture's upper and lower edges meet.
    static func twistedSurface(uSteps: Int, vSteps: Int, vClosed: Bool,
                               _ f: (Double, Double) -> Vector3) -> Mesh {
        let (uN, vN) = Mesh.held(uSteps, atLeast: 3, by: vSteps, atLeast: 2, of: "a surface")
        let uCount = uN + 1, vCount = vN + 1
        var pos = [Vector3](repeating: .zero, count: uCount * vCount)
        for i in 0..<uCount {
            let u = Double(i) / Double(uN)
            for j in 0..<vCount { pos[i * vCount + j] = f(u, Double(vClosed ? j % vN : j) / Double(vN)) }
        }
        func at(_ i: Int, _ j: Int) -> Vector3 {
            let over = i < 0 || i > uN
            let ii = i < 0 ? i + uN : (i > uN ? i - uN : i)
            let turned = over ? vN - j : j
            let jj = vClosed ? ((turned % vN) + vN) % vN : min(max(turned, 0), vN)
            return pos[ii * vCount + jj]
        }
        var b = Builder(vertices: uCount * vCount, quads: uN * vN)
        for i in 0..<uCount {
            for j in 0..<vCount {
                let du = at(i + 1, j) - at(i - 1, j)
                let dv = at(i, j + 1) - at(i, j - 1)
                // `dv × du`, not the other way round: the quads below are wound
                // along +v and then +u, so this is the direction their own
                // winding faces. Taking the other order shades every surface
                // built here from the side the light is not on.
                b.vertex(pos[i * vCount + j], normal: dv.cross(du).direction(or: .unitY),
                         uv: Vector2(Double(i) / Double(uN), Double(j) / Double(vN)))
            }
        }
        for i in 0..<uN {
            for j in 0..<vN {
                b.gridQuad(UInt32(i * vCount + j), UInt32(i * vCount + j + 1),
                           UInt32((i + 1) * vCount + j + 1), UInt32((i + 1) * vCount + j))
            }
        }
        return b.mesh(closed: false)
    }

    /// Build a closed surface as the product of two curves, the way a ball is
    /// the product of a circle and a half circle: `around` gives the plan's
    /// outline at a longitude (-π to π) and `upright` the profile at a latitude
    /// (-π/2 to π/2), `x` how far the plan reaches there and `y` how high it
    /// stands. Each is read once for every column and every row. The two poles
    /// reach nothing, whatever the profile says there, so the surface closes
    /// however square the profile is, and they face along the axis.
    static func sphericalProduct(radius: Double, segments: Int, rings: Int,
                                 around: (Double) -> Vector2, upright: (Double) -> Vector2) -> Mesh {
        let (segs, rng) = Mesh.held(segments, atLeast: 3, by: rings, atLeast: 2, of: "a surface")
        let radius = abs(radius), rows = rng + 1
        let longitudes = (0..<segs).map { (Double($0) / Double(segs) - 0.5) * 2 * .pi }
        let latitudes = (0...rng).map { (Double($0) / Double(rng) - 0.5) * .pi }
        let plan = longitudes.map { around($0) * radius }
        var profile = latitudes.map(upright)
        for pole in [0, rng] { profile[pole] = Vector2(0, profile[pole].y) }
        func at(_ i: Int, _ j: Int) -> Vector3 {
            Vector3(plan[i].x * profile[j].x, profile[j].y * radius, plan[i].y * profile[j].x)
        }
        var b = Builder(vertices: (segs + 1) * rows, quads: segs * rng)
        // The first longitude looks along -x, half a turn from the other solids'.
        let round = Columns(segs, from: -.pi)
        for k in 0...segs {
            let i = round.place(k), next = (i + 1) % segs, previous = (i - 1 + segs) % segs
            for j in 0..<rows {
                let uv = round.uv(k, down: 1 - Double(j) / Double(rng))
                guard j > 0, j < rng else {
                    b.vertex(at(i, j), normal: j == 0 ? -.unitY : .unitY, uv: uv)
                    continue
                }
                let face = (at(i, j + 1) - at(i, j - 1)).cross(at(next, j) - at(previous, j))
                // Where rows or columns have run together there is no
                // difference to read, and the ball's own direction stands in.
                let ball = Vector3(cos(longitudes[i]) * cos(latitudes[j]), sin(latitudes[j]),
                                   sin(longitudes[i]) * cos(latitudes[j]))
                b.vertex(at(i, j), normal: face.direction(or: ball), uv: uv)
            }
        }
        for k in round.inOrder {
            for j in 0..<rng {
                b.gridQuad(UInt32(k * rows + j), UInt32(k * rows + j + 1),
                           UInt32((k + 1) * rows + j + 1), UInt32((k + 1) * rows + j))
            }
        }
        return b.mesh(closed: true)
    }

    /// The 12 icosahedron vertices (unit-ish, golden-ratio coordinates), normalized
    /// onto the unit sphere. The dodecahedron is built as this solid's dual.
    static let icosahedronVertices: [Vector3] = {
        let t = (1 + 5.0.squareRoot()) / 2   // golden ratio
        return [
            Vector3(-1, t, 0), Vector3(1, t, 0), Vector3(-1, -t, 0), Vector3(1, -t, 0),
            Vector3(0, -1, t), Vector3(0, 1, t), Vector3(0, -1, -t), Vector3(0, 1, -t),
            Vector3(t, 0, -1), Vector3(t, 0, 1), Vector3(-t, 0, -1), Vector3(-t, 0, 1),
        ].map { $0.normalized }
    }()

    /// The 20 icosahedron faces (vertex-index triples). Winding is fixed up by
    /// `polygonFlat` (which orients each face outward), so only the connectivity matters.
    static let icosahedronFaces: [(Int, Int, Int)] = [
        (0, 11, 5), (0, 5, 1), (0, 1, 7), (0, 7, 10), (0, 10, 11),
        (1, 5, 9), (5, 11, 4), (11, 10, 2), (10, 7, 6), (7, 1, 8),
        (3, 9, 4), (3, 4, 2), (3, 2, 6), (3, 6, 8), (3, 8, 9),
        (4, 9, 5), (2, 4, 11), (6, 2, 10), (8, 6, 7), (9, 8, 1),
    ]
}

// MARK: - How large a generator's grid gets

extension Mesh {

    /// The most vertices a generator lays, four million. A drawn mesh costs six
    /// corners for each vertex of a grid, so a grid past this one is gigabytes
    /// a frame: a count that asks for more is a slipped digit or a parameter
    /// run off its end, and it is held here and said once.
    static let mostVertices = 1 << 22

    /// The two counts of a grid, each at least what makes it one, held so that
    /// `copies` of the grid keep within `mostVertices`: both are brought down
    /// together, in proportion, so a fine grid stays a grid.
    static func held(_ a: Int, atLeast leastA: Int, by b: Int, atLeast leastB: Int,
                     copies: Int = 1, of what: String) -> (Int, Int) {
        let most = mostVertices / copies
        var x = max(a, leastA), y = max(b, leastB)
        // Counted in floating point, since the two may be any whole numbers.
        let size = (Double(x) + 1) * (Double(y) + 1)
        guard size > Double(most) else { return (x, y) }
        let down = (Double(most) / size).squareRoot()
        x = max(Int(Double(x) * down), leastA)
        y = max(Int(Double(y) * down), leastB)
        // One of them at its least: the other takes what is left.
        x = min(x, max(most / (y + 1) - 1, leastA))
        y = min(y, max(most / (x + 1) - 1, leastB))
        Image.noteOnce("\(what) of \(a) by \(b) is more than a mesh holds; it was laid as \(x) by \(y).",
                       key: "held grid of \(what)")
        return (x, y)
    }

    /// One count held so that `layers` runs of it keep within `mostVertices`.
    static func held(_ count: Int, atLeast least: Int, layers: Int, of what: String) -> Int {
        let most = max(mostVertices / max(layers, 1) - 1, least)
        if count > most {
            Image.noteOnce("\(what) of \(count) segments is more than a mesh holds; it was laid with \(most).",
                           key: "held count of \(what)")
        }
        return min(max(count, least), most)
    }
}

// MARK: - Builder (internal — accumulates a generator's geometry)

/// The columns of a solid turned about y, in the order a picture goes round it:
/// from the back by +x and the front to -x and the back again, the first and the
/// last of them standing in one place.
///
/// The solid's own columns are counted from `from` (an angle from +x toward +z)
/// whatever the picture does, so a prism of few sides stands the way its count
/// says, and the picture starts on the column nearest the back. A count that is
/// not a multiple of four has no column right at the back, and its picture sits
/// up to half a side round, each side keeping an even share of it.
private struct Columns {
    let count: Int
    let from: Double
    /// Whether the solid is laid upside down, to be turned over about x once it
    /// is built: its back is then +z, and the picture stands the other way up.
    let upsideDown: Bool
    /// The column the picture starts on.
    let first: Int

    init(_ count: Int, from: Double = 0, upsideDown: Bool = false) {
        self.count = count
        self.from = from
        self.upsideDown = upsideDown
        let back = (upsideDown ? 0.5 : 1.5) * .pi - from
        first = Int((back / (2 * .pi) * Double(count)).rounded()) % count
    }

    /// The solid's own column under the picture's `k`th.
    func place(_ k: Int) -> Int { (first + k) % count }

    /// The angle of the picture's `k`th column, from +x toward +z.
    func angle(_ k: Int) -> Double { Double(place(k)) / Double(count) * 2 * .pi + from }

    /// The uv on the picture's `k`th column, `down` of the way from the solid's
    /// upper end to its lower one.
    func uv(_ k: Int, down: Double) -> Vector2 {
        let along = Double(k) / Double(count)
        return upsideDown ? Vector2(along, 1 - down) : Vector2(1 - along, down)
    }

    /// The picture's columns in the solid's own order, which is the order its
    /// faces are listed in. Nothing culls back faces, so a see-through solid
    /// blends its faces in that order, and the picture has no say in it.
    var inOrder: [Int] { (0..<count).map { ($0 - first + count) % count } }
}

private struct Builder {
    var positions: [Vector3] = []
    var normals: [Vector3] = []
    var indices: [UInt32] = []
    /// Texture coordinates, appended only by the `uv:`-taking `vertex`. A generator
    /// that never passes a UV leaves this empty, so `mesh()` ships no `uvs`; one
    /// that passes a UV for *every* vertex ships a full, aligned set.
    var uvs: [Vector2] = []

    init() {}

    /// A builder with room for a grid of known size, so its arrays never move
    /// while they fill. `pictured` is whether its vertices carry uvs.
    init(vertices: Int, quads: Int, pictured: Bool = true) {
        positions.reserveCapacity(vertices)
        normals.reserveCapacity(vertices)
        if pictured { uvs.reserveCapacity(vertices) }
        indices.reserveCapacity(quads * 6)
    }

    /// The index the next appended vertex will take.
    var nextIndex: UInt32 { UInt32(positions.count) }

    mutating func vertex(_ p: Vector3, normal: Vector3) {
        positions.append(p)
        normals.append(normal)
    }

    /// Append a vertex carrying a texture coordinate. Use it for *every* vertex of
    /// a generator that emits UVs, so `uvs` stays aligned with `positions`.
    mutating func vertex(_ p: Vector3, normal: Vector3, uv: Vector2) {
        positions.append(p)
        normals.append(normal)
        uvs.append(uv)
    }

    /// Append a flat disk square to y, a fan round its center that shows a picture
    /// whole, cut to the circle: the upper edge at the back (-z) on a disk facing
    /// up and at the front on one facing down. Each is wound to face out of the
    /// solid, as the wall between them is, since a surface whose parts disagree
    /// has no consistent inside for anything that reads the winding rather than
    /// the normals (a soft body's springs, a subdivision cage).
    mutating func disk(y: Double, radius: Double, segments: Int, facingUp: Bool) {
        let normal: Vector3 = facingUp ? .unitY : -.unitY, center = nextIndex
        vertex(Vector3(0, y, 0), normal: normal, uv: Vector2(0.5, 0.5))
        for j in 0...segments {
            let phi = Double(j) / Double(segments) * 2 * .pi, c = cos(phi), s = sin(phi)
            vertex(Vector3(c * radius, y, s * radius), normal: normal,
                   uv: Vector2(0.5 + c / 2, 0.5 + (facingUp ? s : -s) / 2))
        }
        for j in 1...UInt32(segments) {
            if facingUp { triangle(center, center + j + 1, center + j) } else { triangle(center, center + j, center + j + 1) }
        }
    }

    /// Append the flat disk that closes a tube at `ring`, `around` the directions
    /// its sides stand in. `facingOn` is the end the path arrives at, whose disk
    /// faces on along it and has the picture's right side toward `right`; seen on
    /// the other end, that is its left.
    mutating func disk(on ring: Curve3D.Ring, radius: Double, around: ArraySlice<Vector2>, right: Vector2, facingOn: Bool) {
        let normal = facingOn ? ring.frame.tangent : -ring.frame.tangent, center = nextIndex
        vertex(ring.frame.position, normal: normal, uv: Vector2(0.5, 0.5))
        for dir in around {
            vertex(ring.place(dir * radius), normal: normal,
                   uv: Vector2(0.5 + (facingOn ? 0.5 : -0.5) * dir.dot(right), 0.5 - right.cross(dir) / 2))
        }
        let count = UInt32(around.count)
        for j in 0..<count {
            let here = center + 1 + j, next = center + 1 + (j + 1) % count
            if facingOn { triangle(center, here, next) } else { triangle(center, next, here) }
        }
    }

    mutating func triangle(_ a: UInt32, _ b: UInt32, _ c: UInt32) {
        indices.append(a); indices.append(b); indices.append(c)
    }

    /// Append a triangle from three 2D points placed at depth `z` (the x–y plane),
    /// all sharing `normal` and showing `picture` from that side: for the flat caps
    /// of an extrusion.
    mutating func triangleFlatZ(_ a: Vector2, _ b: Vector2, _ c: Vector2, z: Double, normal: Vector3,
                                picture: CapMap) {
        let i = nextIndex, leftToRight = normal.z > 0
        vertex(Vector3(a.x, a.y, z), normal: normal, uv: picture.map(a, leftToRight: leftToRight))
        vertex(Vector3(b.x, b.y, z), normal: normal, uv: picture.map(b, leftToRight: leftToRight))
        vertex(Vector3(c.x, c.y, z), normal: normal, uv: picture.map(c, leftToRight: leftToRight))
        triangle(i, i + 1, i + 2)
    }

    /// Append a flat-shaded triangle as three new vertices facing `normal`, `uvs`
    /// one for each, for faceted shapes like the pyramid.
    mutating func triangle(_ a: Vector3, _ b: Vector3, _ c: Vector3, normal: Vector3, uvs: [Vector2]) {
        let i = nextIndex
        vertex(a, normal: normal, uv: uvs[0])
        vertex(b, normal: normal, uv: uvs[1])
        vertex(c, normal: normal, uv: uvs[2])
        triangle(i, i + 1, i + 2)
    }

    /// Append a flat-shaded convex polygon as a triangle fan with one face normal,
    /// auto-oriented to face *away from the origin* (so an origin-centered solid's
    /// faces all point outward regardless of the input winding). For the regular
    /// polyhedra, where getting every face's winding right by hand is error-prone.
    /// The normal is read from `pts` as given and the corners are laid `scale`
    /// times as far out, so a solid of no size still has faces that face.
    ///
    /// Each face shows the part of a picture its outline cuts from it, at one scale
    /// both ways: the picture's middle on the face's, its nearer edges just
    /// touching the circle through the corners, and its top toward +y, or toward
    /// the back on a face that looks straight up and the front on one that looks
    /// down.
    mutating func polygonFlat(_ pts: [Vector3], scale: Double) {
        guard pts.count >= 3 else { return }
        var ordered = pts
        var n = (pts[1] - pts[0]).cross(pts[2] - pts[0]).normalized
        let center = pts.reduce(Vector3.zero, +) / Double(pts.count)
        if n.dot(center) < 0 { ordered.reverse(); n = -n }
        let level = abs(n.y) > 1 - 1e-9, above: Vector3 = level ? (n.y > 0 ? -.unitZ : .unitZ) : .unitY
        let up = (above - n * above.dot(n)).normalized, right = up.cross(n)
        let reach = (pts[0] - center).length * 2
        let i = nextIndex
        for p in ordered {
            let off = (p - center) / reach
            vertex(p * scale, normal: n, uv: Vector2(0.5 + off.dot(right), 0.5 - off.dot(up)))
        }
        for k in 1..<(ordered.count - 1) {
            triangle(i, i + UInt32(k), i + UInt32(k) + 1)
        }
    }

    /// Turn everything built so far upside down, half a turn about x, which
    /// keeps every face wound the way it was.
    mutating func turnOver() {
        positions = positions.map { Vector3($0.x, -$0.y, -$0.z) }
        normals = normals.map { Vector3($0.x, -$0.y, -$0.z) }
    }

    /// Two triangles over four existing vertex indices listed counter-clockwise.
    mutating func gridQuad(_ a: UInt32, _ b: UInt32, _ c: UInt32, _ d: UInt32) {
        triangle(a, b, c); triangle(a, c, d)
    }

    /// Append four new vertices (all sharing `normal`) as a quad listed
    /// counter-clockwise from outside, from the corner under the lower left of the
    /// picture it shows whole, for flat-faced shapes like the box.
    mutating func quad(_ a: Vector3, _ b: Vector3, _ c: Vector3, _ d: Vector3, normal: Vector3) {
        let i = nextIndex
        vertex(a, normal: normal, uv: Vector2(0, 1)); vertex(b, normal: normal, uv: Vector2(1, 1))
        vertex(c, normal: normal, uv: Vector2(1, 0)); vertex(d, normal: normal, uv: Vector2(0, 0))
        gridQuad(i, i + 1, i + 2, i + 3)
    }

    /// The mesh built, `closed` saying whether its surface closes (see
    /// `Mesh.isClosed`).
    func mesh(closed: Bool) -> Mesh {
        // Ship UVs only when one was supplied for every vertex; a partial set
        // would mismap, so an unaligned count drops to untextured.
        var mesh = Mesh(positions: positions, normals: normals, indices: indices,
                        uvs: uvs.count == positions.count ? uvs : [])
        mesh.isClosed = closed
        return mesh
    }
}

// MARK: - Matrix helpers (internal — for baking the model transform CPU-side)

extension simd_float4x4 {
    /// The upper-left 3×3 (rotation + scale + shear), dropping translation.
    var upperLeft3x3: simd_float3x3 {
        simd_float3x3(columns: (
            SIMD3<Float>(columns.0.x, columns.0.y, columns.0.z),
            SIMD3<Float>(columns.1.x, columns.1.y, columns.1.z),
            SIMD3<Float>(columns.2.x, columns.2.y, columns.2.z)
        ))
    }

    /// The matrix that transforms normals: the inverse-transpose of the upper-left
    /// 3×3, correct under non-uniform scale (a plain 3×3 would skew normals when x,
    /// y, z scale differently). A matrix that flattens (a scale of 0 along one
    /// axis) has no inverse, and its cofactors stand in: the inverse transpose
    /// without the division, so they point every normal the same way and leave
    /// the two sides of the flattened solid facing apart.
    var normalMatrix: simd_float3x3 {
        let m = upperLeft3x3
        let inverse = m.inverse
        if m.determinant != 0, inverse.columns.0.x.isFinite, inverse.columns.1.y.isFinite,
           inverse.columns.2.z.isFinite { return inverse.transpose }
        let (x, y, z) = m.columns
        return simd_float3x3(columns: (simd_cross(y, z), simd_cross(z, x), simd_cross(x, y)))
    }

    /// Whether this matrix turns a solid into its mirror image. Every triangle
    /// then runs the other way round, so a mesh baked through it lists two of
    /// each triangle's corners in the other order, and a tangent's handedness
    /// changes sign with them.
    var isMirrored: Bool { upperLeft3x3.determinant < 0 }

    /// How far this matrix can stretch a length, whichever way that length
    /// points: a bounding sphere scaled by it still holds what it held, under a
    /// non-uniform scale and under a lean as well.
    ///
    /// The longest column alone is not that. A box scaled along one axis and
    /// then turned under a parent stretches most along a direction between two
    /// columns, and a sphere scaled by the longer of them lets the far corner
    /// out. The stretch is the square root of the largest eigenvalue of `MᵀM`,
    /// and no eigenvalue is larger than the largest sum of sizes along a row.
    /// Where the columns stand square to each other, as a translate, a turn,
    /// and a scale leave them, that sum is the longest column's own square.
    /// The cull kernel works out the same number (`MeshField.visibilitySource`).
    var largestStretch: Float {
        let m = upperLeft3x3
        let (x, y, z) = m.columns
        let xy = abs(simd_dot(x, y)), yz = abs(simd_dot(y, z)), zx = abs(simd_dot(z, x))
        return max(simd_length_squared(x) + xy + zx,
                   max(simd_length_squared(y) + xy + yz, simd_length_squared(z) + yz + zx)).squareRoot()
    }
}

extension simd_float3x3 {
    /// A mesh's normal `n` through this normal matrix, at unit length. A normal
    /// the matrix leaves with no length (the rim of a ball flattened to a disk,
    /// whose normals lay in the plane) takes the side the rest of the solid
    /// was flattened onto.
    func normal(_ n: SIMD3<Float>) -> SIMD3<Float> {
        let turned = self * n
        if simd_length_squared(turned) > 0 { return simd_normalize(turned) }
        guard simd_length_squared(n) > 0 else { return .zero }
        let columns = [columns.0, columns.1, columns.2]
        let side = columns.max { simd_length_squared($0) < simd_length_squared($1) }!
        return simd_length_squared(side) > 0 ? simd_normalize(side) : simd_normalize(n)
    }
}

extension [UInt32] {
    /// A triangle list with each triangle run the other way round, its first
    /// corner kept.
    var turnedOver: [UInt32] {
        var turned = self
        for t in stride(from: 0, to: count - count % 3, by: 3) { turned.swapAt(t + 1, t + 2) }
        return turned
    }

    /// The triangles most of whose corners are marked in `mirrored` (one entry a
    /// vertex) run the other way round, and the rest as they were.
    func turnedOver(where mirrored: [Bool]) -> [UInt32] {
        guard mirrored.contains(true) else { return self }
        var turned = self
        for t in stride(from: 0, to: count - count % 3, by: 3)
        where self[t..<(t + 3)].count(where: { $0 < mirrored.count && mirrored[Int($0)] }) >= 2 {
            turned.swapAt(t + 1, t + 2)
        }
        return turned
    }
}
