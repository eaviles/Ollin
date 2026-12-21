import Foundation
import simd

/// One mesh from several: parts placed by their transforms and joined into a
/// single `Mesh`, with no boolean. The result is one draw call, one shadow
/// caster, and one file for a printer.
///
/// ```swift
/// let body = Mesh.box(width: 1, height: 0.6, depth: 2)
/// let wheel = Mesh.cylinder(radius: 0.25, height: 0.2)
/// let car = Mesh.joined([
///     body,
///     wheel.placed(MeshInstance(position: Vector3(0.5, -0.3, 0.7), rotation: .aboutZ(.pi / 2))),
///     wheel.placed(MeshInstance(position: Vector3(-0.5, -0.3, 0.7), rotation: .aboutZ(.pi / 2))),
/// ])
/// drawMesh(car)
/// ```
///
/// Joining leaves the parts as they are: where two overlap, both surfaces stay
/// inside the result. That is what drawing them apart shows too, so a joined
/// mesh renders as its parts would, and it costs nothing but the copy. A
/// watertight solid for a printer, with the overlap merged, is `union(_:)`.
public extension Mesh {

    /// A copy with `placement` baked into its vertices: positions moved,
    /// turned and scaled by the placement's matrix, normals by its inverse
    /// transpose (so a non-uniform scale keeps them perpendicular), tangents
    /// by its linear part, and the placement's `color`, when it has one,
    /// multiplied into the vertex colors (a mesh with none gets a full set of
    /// that color). A placement that mirrors (a negative scale) turns every
    /// triangle the other way round as well, so the mirror image faces out and
    /// can be cut, joined, and printed.
    ///
    /// The placement is the one the transform stack composes, worked out in
    /// doubles, so a placed mesh drawn at the origin renders where the original
    /// would under the same `translate`/`rotate`/`scale` calls, and a mesh
    /// placed far from the center keeps its detail.
    func placed(_ placement: MeshInstance) -> Mesh {
        var out = baked(through: placement.worldMatrix)
        if let tint = placement.color {
            if colors.count == positions.count {
                out.colors = colors.map { c in
                    Color(red: c.red * tint.red, green: c.green * tint.green,
                          blue: c.blue * tint.blue, alpha: c.alpha * tint.alpha)
                }
            } else {
                out.colors = [Color](repeating: tint, count: positions.count)
            }
        }
        return out
    }

    /// A copy with the matrix `m` baked into its vertices: positions, normals,
    /// tangents, and which way round each triangle runs. Every call that moves a
    /// whole mesh goes through here.
    /// The same with the points placed in doubles, so a mesh moved far from the
    /// center keeps its digits.
    internal func baked(through m: simd_double4x4) -> Mesh {
        var out = baked(through: simd_float4x4(m))
        out.positions = positions.map { m.transforming($0) }
        return out
    }

    internal func baked(through m: simd_float4x4) -> Mesh {
        let nm = m.normalMatrix
        let lin = simd_float3x3(SIMD3<Float>(m.columns.0.x, m.columns.0.y, m.columns.0.z),
                                SIMD3<Float>(m.columns.1.x, m.columns.1.y, m.columns.1.z),
                                SIMD3<Float>(m.columns.2.x, m.columns.2.y, m.columns.2.z))
        var out = self
        out.positions = positions.map { p in
            let w = m * SIMD4<Float>(Float(p.x), Float(p.y), Float(p.z), 1)
            return Vector3(Double(w.x), Double(w.y), Double(w.z))
        }
        out.normals = normals.map { n in
            let u = nm.normal(SIMD3<Float>(Float(n.x), Float(n.y), Float(n.z)))
            return Vector3(Double(u.x), Double(u.y), Double(u.z))
        }
        let mirrored = m.isMirrored
        if mirrored { out.indices = wholeIndices.turnedOver }
        out.tangents = tangents.map { t in
            let d = lin * SIMD3<Float>(Float(t.direction.x), Float(t.direction.y), Float(t.direction.z))
            let len = simd_length(d)
            let hand = mirrored ? -t.handedness : t.handedness
            guard len > 0 else { return MeshTangent(t.direction, handedness: hand) }
            let u = d / len
            return MeshTangent(Vector3(Double(u.x), Double(u.y), Double(u.z)), handedness: hand)
        }
        return out
    }

    /// The parts as one mesh: their vertices in order, each part's indices
    /// offset to its own vertices, and nothing merged or cut. Place each part
    /// first with `placed(_:)`; the join itself moves nothing.
    ///
    /// What the result carries: normals wherever any part has them (a vertex
    /// with none faces +z, as it does when drawn alone); texture coordinates
    /// and tangents only when *every* part has a full set, since half a set
    /// cannot map; vertex colors when any part has a full set, a part without
    /// them filled in white so it draws in the fill alone as before; and the
    /// first material among the parts, the rule a model merged by `loadMesh`
    /// follows. A part with no triangles, and a triangle that points past its
    /// part's vertices, are left out. Joining nothing gives an empty mesh.
    static func joined(_ parts: [Mesh]) -> Mesh {
        // A part is a part when it has a whole triangle: one stray vertex must not
        // cost the others their texture coordinates, or stretch the bounds.
        let live = parts.compactMap { part -> (mesh: Mesh, corners: [UInt32])? in
            let corners = part.wholeIndices
            return corners.isEmpty ? nil : (part, corners)
        }
        guard !live.isEmpty else { return Mesh(positions: [], indices: []) }
        let anyNormals = live.contains { !$0.mesh.normals.isEmpty }
        let allUVs = live.allSatisfy { $0.mesh.uvs.count == $0.mesh.positions.count }
        let anyColors = live.contains { $0.mesh.colors.count == $0.mesh.positions.count }
        let allTangents = live.allSatisfy { $0.mesh.tangents.count == $0.mesh.positions.count }

        var positions: [Vector3] = []
        var normals: [Vector3] = []
        var indices: [UInt32] = []
        var uvs: [Vector2] = []
        var colors: [Color] = []
        var tangents: [MeshTangent] = []
        positions.reserveCapacity(live.reduce(0) { $0 + $1.mesh.positions.count })
        indices.reserveCapacity(live.reduce(0) { $0 + $1.corners.count })

        for (part, corners) in live {
            let base = UInt32(positions.count)
            positions.append(contentsOf: part.positions)
            if anyNormals {
                for i in 0 ..< part.positions.count {
                    normals.append(i < part.normals.count ? part.normals[i] : .unitZ)
                }
            }
            if allUVs { uvs.append(contentsOf: part.uvs) }
            if anyColors {
                if part.colors.count == part.positions.count {
                    colors.append(contentsOf: part.colors)
                } else {
                    colors.append(contentsOf: repeatElement(.white, count: part.positions.count))
                }
            }
            if allTangents { tangents.append(contentsOf: part.tangents) }
            for corner in corners { indices.append(base + corner) }
        }

        var joined = Mesh(positions: positions, normals: normals, indices: indices,
                          uvs: uvs, colors: colors,
                          material: live.first { $0.mesh.material != nil }?.mesh.material,
                          tangents: tangents)
        // Closed when every part says so, open when one says it is not, and
        // unsaid otherwise.
        if live.contains(where: { $0.mesh.isClosed == false }) {
            joined.isClosed = false
        } else if live.allSatisfy({ $0.mesh.isClosed == true }) {
            joined.isClosed = true
        }
        return joined
    }
}
