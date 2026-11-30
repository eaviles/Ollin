import Foundation

/// Asking a mesh about a place on its own surface: the place a texture
/// coordinate names, and the place a line of sight first meets.
///
/// A texture coordinate is an address that stays with the surface. A mesh that
/// bends from frame to frame (a tracked face, a cloth, a skinned figure) moves
/// its points and keeps its coordinates, so the coordinate of a spot on the
/// skin names that spot on every frame. The two calls here go each way: from a
/// coordinate to where the spot is now, and from a line of sight (a click) to
/// the coordinate under it.
///
/// ```swift
/// if let spot = mesh.textureCoordinate(along: cameraRay(through: mouse)!) {
///     chosen = spot                       // kept: a place on the surface
/// }
/// if let patch = mesh.surface(at: chosen) {
///     withPlane(patch) { drawSphere(radius: 0.004) }      // rides the surface
/// }
/// ```
///
/// Both read every triangle, which suits a mesh of a few thousand. They work in
/// the mesh's own space: a ray handed over has to be in that space too.
public extension Mesh {

    /// The place on the surface a texture coordinate names, as a small flat
    /// surface standing on it: its `origin` is the point, it faces the way the
    /// mesh does there, its `up` runs toward the top of the image the
    /// coordinates map, and its `right` is to the right of someone looking at
    /// the mesh from outside with that up. Draw inside `withPlane(_:)` and a
    /// thing sits on the mesh, turned with it.
    ///
    /// The facing is the mesh's own normals blended across the triangle where
    /// it carries them, so a thing riding a curved surface turns smoothly, and
    /// the triangle's flat facing where it does not.
    ///
    /// Returns `nil` when the mesh has no texture coordinates or no triangle
    /// covers the coordinate. Where two parts of a mesh share a coordinate (a
    /// mirrored unwrap), the first triangle in the mesh's order answers.
    func surface(at textureCoordinate: Vector2) -> Plane3? {
        guard uvs.count == positions.count else { return nil }
        let target = textureCoordinate
        var t = 0
        while t + 2 < indices.count {
            defer { t += 3 }
            let i0 = Int(indices[t]), i1 = Int(indices[t + 1]), i2 = Int(indices[t + 2])
            guard i0 < positions.count, i1 < positions.count, i2 < positions.count else { continue }
            let a = uvs[i0], b = uvs[i1], c = uvs[i2]
            // The coordinate's weights on the triangle's three corners, in the
            // image's own plane.
            let du1 = b.x - a.x, dv1 = b.y - a.y, du2 = c.x - a.x, dv2 = c.y - a.y
            let area = du1 * dv2 - du2 * dv1
            guard abs(area) > 1e-18 else { continue }
            let px = target.x - a.x, py = target.y - a.y
            let w1 = (px * dv2 - du2 * py) / area
            let w2 = (du1 * py - px * dv1) / area
            let w0 = 1 - w1 - w2
            let slack = -1e-9
            guard w0 >= slack, w1 >= slack, w2 >= slack else { continue }

            let p0 = positions[i0], p1 = positions[i1], p2 = positions[i2]
            let e1 = p1 - p0, e2 = p2 - p0
            let point = p0 * w0 + p1 * w1 + p2 * w2
            let flat = e1.cross(e2)
            guard flat.lengthSquared > 1e-30 else { continue }
            var facing = flat.normalized
            if normals.count == positions.count {
                let blended = normals[i0] * w0 + normals[i1] * w1 + normals[i2] * w2
                if blended.lengthSquared > 1e-18 { facing = blended.normalized }
            }
            // How the point moves as the coordinate moves down the image; the
            // surface's up is the other way.
            let down = (e2 * du1 - e1 * du2) / area
            return Plane3(origin: point, normal: facing, up: -down)
        }
        return nil
    }

    /// The texture coordinate of the place where a ray first meets the mesh,
    /// from either side, or `nil` when it misses or the mesh carries no
    /// texture coordinates. The ray is in the mesh's own space.
    ///
    /// Kept, the coordinate names that spot of the surface from then on,
    /// however the mesh bends: hand it to `surface(at:)` on a later frame.
    func textureCoordinate(along ray: Ray3) -> Vector2? {
        guard uvs.count == positions.count, let hit = firstHit(by: ray) else { return nil }
        let i0 = Int(indices[hit.triangle]), i1 = Int(indices[hit.triangle + 1])
        let i2 = Int(indices[hit.triangle + 2])
        return uvs[i0] * (1 - hit.u - hit.v) + uvs[i1] * hit.u + uvs[i2] * hit.v
    }

    /// The nearest triangle a ray meets in front of its origin: the triangle's
    /// first index, the distance, and the hit's weights on the triangle's
    /// second and third corners.
    internal func firstHit(by ray: Ray3) -> (triangle: Int, distance: Double, u: Double, v: Double)? {
        guard ray.direction != .zero else { return nil }
        var best: (triangle: Int, distance: Double, u: Double, v: Double)?
        var t = 0
        while t + 2 < indices.count {
            defer { t += 3 }
            let i0 = Int(indices[t]), i1 = Int(indices[t + 1]), i2 = Int(indices[t + 2])
            guard i0 < positions.count, i1 < positions.count, i2 < positions.count else { continue }
            // The ray against one triangle, both faces counted: the ray's
            // point written as the first corner plus a share of each edge.
            let p0 = positions[i0]
            let e1 = positions[i1] - p0, e2 = positions[i2] - p0
            let h = ray.direction.cross(e2)
            let det = e1.dot(h)
            guard abs(det) > 1e-18 else { continue }      // the ray runs along the triangle
            let s = ray.origin - p0
            let u = s.dot(h) / det
            guard u >= 0, u <= 1 else { continue }
            let q = s.cross(e1)
            let v = ray.direction.dot(q) / det
            guard v >= 0, u + v <= 1 else { continue }
            let distance = e2.dot(q) / det
            guard distance >= 0, distance < (best?.distance ?? .infinity) else { continue }
            best = (t, distance, u, v)
        }
        return best
    }
}

public extension Ray3 {

    /// Where the ray first meets a mesh, from either side, as a distance from
    /// the origin, or `nil` if it misses. The ray and the mesh are in one
    /// space: for a mesh drawn under a transform, carry the ray into the
    /// mesh's own space first. Every triangle is read, which suits a mesh of a
    /// few thousand.
    func hit(_ mesh: Mesh) -> Double? {
        mesh.firstHit(by: self)?.distance
    }
}
