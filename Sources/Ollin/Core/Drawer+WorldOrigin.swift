import Foundation
import simd
import COllinShaders

// Where a frame's 3D is measured from on its way to the GPU.
//
// The GPU reads single-precision numbers, which hold about seven digits. A scene
// a million units from the world's center spends six of them saying where it is,
// and what is left moves in steps of a sixteenth of a unit: corners jump from
// frame to frame and flat faces come apart. So a frame's places are worked out in
// doubles and handed over measured from a point near the camera, `worldOrigin`.
// The numbers the GPU sees stay small wherever the scene stands.
//
// The sketch never sees the point. What it sets and what it asks (`camera`,
// `activeCamera`, `project`, `cameraRay`) is in its own world; what the renderer
// reads (`camera3D`, `modelMatrix`, the lights through `resolvedLights`, every
// baked vertex) is measured from the point.

extension Drawer {

    /// The point a frame seen through `camera` is measured from: the camera's
    /// place rounded to a step that goes by how closely the camera frames.
    ///
    /// The step is a power of two between 512 and 1,024 of the frame's own scale
    /// (how far the target stands from the eye, or how tall a flat camera's frame
    /// is), so what is left over is at most 512 of them, and a single-precision
    /// number that size is right to a few hundredths of a pixel. A power of two
    /// moves every place by an amount both kinds of number hold exactly. A camera
    /// within half a step of the center gives the center, where nothing moves.
    ///
    /// A pure function of the camera, with nothing carried from the frame before,
    /// so a frame drawn alone and the same frame played through are one picture.
    static func worldOrigin(for camera: Camera3D) -> Vector3 {
        let scale: Double
        let place: Vector3
        if case .orthographic(let height) = camera.projection {
            // A flat camera shows as much detail near as far, and may stand any
            // distance back. When the world's center is in its frame, the point of
            // its line of sight nearest the center is where a scene drawn around
            // the center is looked at from afar; otherwise it is the target, the
            // place the camera was aimed at, held between its near and far planes.
            scale = height
            let sight = camera.target - camera.eye
            let reach = sight.length
            if reach > 0 {
                let ahead = sight / reach
                let depth = -camera.eye.dot(ahead)
                let aside = (-camera.eye - ahead * depth).length
                if depth >= camera.near, depth <= camera.far, aside <= height * 2 {
                    place = camera.eye + ahead * depth
                } else {
                    place = camera.eye + ahead * min(max(reach, camera.near), camera.far)
                }
            } else {
                place = camera.eye
            }
        } else {
            // A pixel covers more the farther out it looks, as a number's own
            // step grows with its size, so the eye is the best place there is.
            // A camera aimed at its own place frames as closely as its near plane.
            let reach = camera.eye.distance(to: camera.target)
            scale = reach > 0 ? reach : camera.near
            place = camera.eye
        }
        guard scale > 0, scale.isFinite else { return .zero }
        let step = exp2((log2(scale) + 9).rounded(.up))
        guard step > 0, step.isFinite else { return .zero }
        func snapped(_ v: Double) -> Double {
            let s = (v / step).rounded() * step
            return s.isFinite ? s + 0 : 0
        }
        return Vector3(snapped(place.x), snapped(place.y), snapped(place.z))
    }

    /// The 3D transform in force as a place a vertex can be baked through, ready
    /// for a loop over a mesh's corners.
    struct Placement {
        /// The transform measured from the frame's origin, as the GPU reads it.
        let matrix: simd_float4x4
        /// The same in doubles, for a corner that is far away itself.
        private let precise: simd_double4x4
        /// Whether nothing moves: no transform, and an origin at the center.
        let isIdentity: Bool
        private let isFar: Bool

        init(world: simd_double4x4, isIdentity: Bool, origin: Vector3) {
            isFar = origin != .zero
            precise = isFar ? world.measured(from: origin) : world
            matrix = simd_float4x4(precise)
            self.isIdentity = isIdentity && !isFar
        }

        /// Where the point `p` stands, with 1 in `w`.
        @inline(__always)
        func callAsFunction(_ p: Vector3) -> SIMD4<Float> {
            if isIdentity { return SIMD4<Float>(Float(p.x), Float(p.y), Float(p.z), 1) }
            if isFar {
                let w = precise * SIMD4<Double>(p.x, p.y, p.z, 1)
                return SIMD4<Float>(Float(w.x), Float(w.y), Float(w.z), 1)
            }
            let w = matrix * SIMD4<Float>(Float(p.x), Float(p.y), Float(p.z), 1)
            return SIMD4<Float>(w.x, w.y, w.z, 1)
        }

        /// The same in doubles.
        func precisely(_ p: Vector3) -> SIMD3<Double> {
            if isIdentity { return SIMD3<Double>(p.x, p.y, p.z) }
            let w = precise * SIMD4<Double>(p.x, p.y, p.z, 1)
            return SIMD3<Double>(w.x, w.y, w.z)
        }

        /// A box around what `box` holds, where it stands.
        func bounds(of box: Box3) -> Box3 {
            var lo = Vector3(.infinity, .infinity, .infinity), hi = -lo
            for i in 0 ..< 8 {
                let p = self(Vector3(i & 1 == 0 ? box.min.x : box.max.x,
                                     i & 2 == 0 ? box.min.y : box.max.y,
                                     i & 4 == 0 ? box.min.z : box.max.z))
                lo = Vector3(Swift.min(lo.x, Double(p.x)), Swift.min(lo.y, Double(p.y)),
                             Swift.min(lo.z, Double(p.z)))
                hi = Vector3(Swift.max(hi.x, Double(p.x)), Swift.max(hi.y, Double(p.y)),
                             Swift.max(hi.z, Double(p.z)))
            }
            return Box3(min: lo, max: hi)
        }
    }

    /// The transform in force as a `Placement`. A recording made for later
    /// (`makeBatch`) holds places measured from a point of its own
    /// (`anchor(near:)`), since the frame that draws it has an origin of its own.
    var placement: Placement {
        Placement(world: worldModel, isIdentity: worldIsIdentity,
                  origin: isRecordingBatch ? recordingAnchor ?? .zero : worldOrigin)
    }

    /// Where a copy stands under the transform in force, as the GPU reads it,
    /// for a mesh whose own points are kept measured from `anchor`
    /// (`anchor(of:)`).
    func placed(_ copy: MeshInstance, anchoredAt anchor: Vector3 = .zero) -> simd_float4x4 {
        guard worldOrigin != .zero || anchor != .zero else {
            return modelIsIdentity ? copy.matrix : modelMatrix * copy.matrix
        }
        var world = worldIsIdentity ? copy.worldMatrix : worldModel * copy.worldMatrix
        if anchor != .zero { world = world * Drawer.translation3(anchor) }
        return simd_float4x4(world.measured(from: worldOrigin))
    }

    /// The transform in force as the GPU reads it, for a mesh whose own points
    /// are kept measured from `anchor`.
    func model(anchoredAt anchor: Vector3) -> simd_float4x4 {
        guard anchor != .zero else { return modelMatrix }
        let world = worldIsIdentity ? Drawer.translation3(anchor) : worldModel * Drawer.translation3(anchor)
        return simd_float4x4(world.measured(from: worldOrigin))
    }

    /// Where a mesh's own points are kept from when the GPU holds them once and
    /// places them by a matrix (copies, and the edges drawn over them), so a mesh
    /// whose points stand far out (one moved there, or one read from a file in a
    /// map's coordinates) keeps its detail. Along each axis it is the center for a
    /// mesh within 2,048 units of it, which changes nothing; farther out it is the
    /// first point a face uses, rounded to a power of two at least the mesh's own
    /// size along that axis (4,096 at most), so what is left is about as small as
    /// the mesh.
    static func anchor(of mesh: Mesh) -> Vector3 {
        let used = mesh.indices.first.map(Int.init).flatMap { mesh.positions.indices.contains($0) ? $0 : nil }
        guard let first = used.map({ mesh.positions[$0] }) ?? mesh.positions.first else { return .zero }
        func isFar(_ v: Double) -> Bool { v.isFinite && abs(v) >= 2048 }
        // A mesh near the center never pays for the walk over its points.
        guard isFar(first.x) || isFar(first.y) || isFar(first.z) else { return .zero }
        let size = mesh.bounds.size
        func snapped(_ v: Double, _ span: Double) -> Double {
            guard isFar(v) else { return 0 }
            let step = span.isFinite && span < 4096 ? exp2(max(log2(max(span, 1e-9)).rounded(.up), -30)) : 4096
            return (v / step).rounded() * step + 0
        }
        return Vector3(snapped(first.x, size.x), snapped(first.y, size.y), snapped(first.z, size.z))
    }

    /// How closely `camera` frames, as the finishes and the lights are sized by:
    /// how far its target stands from its eye, at least 1. Worked out in doubles,
    /// so it is the same number wherever the frame is measured from.
    static func framingScale(of camera: Camera3D?) -> Float {
        Float(max(camera.map { ($0.eye - $0.target).length } ?? 1, 1))
    }

    /// `finish` with the patterns it lays in the world counted from this frame's
    /// origin, in doubles: the flakes' cells, the soap film's drift, and where a
    /// projected picture's repeat stands (`ollin_wrapped_cell` in Shader3D). The
    /// cell sizes go by the framing of `camera`, the one the finish's surface is
    /// drawn through, and the shader divides by the very number worked out here.
    func inWorld(_ finish: OllinMaterial, seenThrough camera: Camera3D?) -> OllinMaterial {
        let flakes = finish.sparkleColor.w > 0, film = finish.iridescenceFlow > 0, picture = finish.triplanar > 0
        guard flakes || film || picture else { return finish }
        var finish = finish
        let scale = Drawer.framingScale(of: camera)
        if flakes {
            let cell = max(scale, 1e-4) * 0.0022 * finish.sparkleSize
            let count = Drawer.cells(of: worldOrigin, size: Double(cell), startingOverEvery: 1_048_576)
            finish.sparkleCells = SIMD4<Float>(count.whole, cell)
            finish.sparklePart = SIMD4<Float>(count.part, 0)
        }
        if film {
            let cell = max(scale, 1e-4) * 0.35 * finish.iridescenceFlowSize
            let count = Drawer.cells(of: worldOrigin, size: Double(cell), startingOverEvery: 1280)
            finish.flowDrift = SIMD4<Float>(count.whole + count.part, cell)
        }
        if picture {
            let count = Drawer.cells(of: worldOrigin, size: 1 / Double(finish.triplanar), startingOverEvery: 1)
            finish.triplanarPhase = SIMD4<Float>(count.part, 0)
        }
        return finish
    }

    /// `origin` counted in cells of `size` along each axis: the whole cells, started
    /// over every `period` of them (a remainder from 0, so two origins name a cell
    /// alike), and the part of one left over.
    static func cells(of origin: Vector3, size: Double, startingOverEvery period: Double)
        -> (whole: SIMD3<Float>, part: SIMD3<Float>) {
        func axis(_ v: Double) -> (Float, Float) {
            let c = v / size
            guard c.isFinite else { return (0, 0) }
            let whole = c.rounded(.down)
            return (Float(whole - period * (whole / period).rounded(.down)), Float(c - whole))
        }
        let x = axis(origin.x), y = axis(origin.y), z = axis(origin.z)
        return (SIMD3<Float>(x.0, y.0, z.0), SIMD3<Float>(x.1, y.1, z.1))
    }

    /// Where a recording (`makeBatch`) measures its places from: its first place
    /// rounded to 4,096 units, a number a single-precision one holds exactly, so
    /// what it keeps stays small wherever it was made. The center for one made
    /// within 2,048 units of it, which keeps every byte it kept before.
    static func anchor(near p: Vector3) -> Vector3 {
        func snapped(_ v: Double) -> Double {
            let s = (v / 4096).rounded() * 4096
            return s.isFinite ? s + 0 : 0
        }
        return Vector3(snapped(p.x), snapped(p.y), snapped(p.z))
    }

    /// `worldOrigin` as a shader takes it off a place the GPU already holds: a
    /// copy a kernel placed, a point cloud in a buffer, a recorded batch.
    var originOnGPU: SIMD4<Float> { SIMD4<Float>(worldOrigin.simd3, 0) }

    static func translation3(_ t: Vector3) -> simd_double4x4 {
        simd_double4x4(columns: (SIMD4<Double>(1, 0, 0, 0), SIMD4<Double>(0, 1, 0, 0),
                                 SIMD4<Double>(0, 0, 1, 0), SIMD4<Double>(t.x, t.y, t.z, 1)))
    }
    static func rotation3(_ angle: Double, axis: Vector3) -> simd_double4x4 {
        simd_double4x4(simd_quatd(angle: angle, axis: SIMD3<Double>(axis.x, axis.y, axis.z)))
    }
}

extension simd_double4x4 {
    /// This placement moved by `t` along its own axes: the product with a translation,
    /// which changes only the last column.
    func translated(by t: Vector3) -> simd_double4x4 {
        var m = self
        m.columns.3 = columns.0 * t.x + columns.1 * t.y + columns.2 * t.z + columns.3
        return m
    }

    /// This placement turned by `angle` (right-handed) about its own x (0), y (1), or
    /// z (2) axis: the product with that rotation, which changes only the other two
    /// columns.
    func turned(_ angle: Double, about axis: Int) -> simd_double4x4 {
        let c = cos(angle), s = sin(angle)
        var m = self
        switch axis {
        case 0:
            m.columns.1 = columns.1 * c + columns.2 * s
            m.columns.2 = columns.2 * c - columns.1 * s
        case 1:
            m.columns.0 = columns.0 * c - columns.2 * s
            m.columns.2 = columns.0 * s + columns.2 * c
        default:
            m.columns.0 = columns.0 * c + columns.1 * s
            m.columns.1 = columns.1 * c - columns.0 * s
        }
        return m
    }

    /// This placement scaled along its own axes: the product with a diagonal.
    func scaled(_ x: Double, _ y: Double, _ z: Double) -> simd_double4x4 {
        var m = self
        m.columns.0 *= x
        m.columns.1 *= y
        m.columns.2 *= z
        return m
    }

    /// This placement with every place it gives measured from `origin`.
    func measured(from origin: Vector3) -> simd_double4x4 {
        let o = SIMD4<Double>(origin.x, origin.y, origin.z, 0)
        return simd_double4x4(columns: (columns.0 - o * columns.0.w, columns.1 - o * columns.1.w,
                                        columns.2 - o * columns.2.w, columns.3 - o * columns.3.w))
    }

    /// Transform a point (`w = 1`, so translation applies) and drop back to `Vector3`.
    func transforming(_ p: Vector3) -> Vector3 {
        let v = self * SIMD4<Double>(p.x, p.y, p.z, 1)
        return Vector3(v.x, v.y, v.z)
    }
}

extension simd_float4x4 {
    /// A double-precision matrix, narrowed entry for entry.
    init(_ m: simd_double4x4) {
        self.init(columns: (SIMD4<Float>(m.columns.0), SIMD4<Float>(m.columns.1),
                            SIMD4<Float>(m.columns.2), SIMD4<Float>(m.columns.3)))
    }

    /// A view-projection of places measured from one origin, taking places
    /// measured from another that stands `offset` beyond it.
    func taking(placesFrom offset: Vector3) -> simd_float4x4 {
        var moved = self
        let d = offset.simd3
        moved.columns.3 += columns.0 * d.x + columns.1 * d.y + columns.2 * d.z
        return moved
    }
}

extension Camera3D {
    /// This camera with its place and its target measured from `origin`.
    func measured(from origin: Vector3) -> Camera3D {
        guard origin != .zero else { return self }
        var camera = self
        camera.eye = eye - origin
        camera.target = target - origin
        return camera
    }
}

extension Light {
    /// This light with its place measured from `origin`.
    func measured(from origin: Vector3) -> Light {
        var light = self
        light.position = position - origin
        return light
    }
}
