import COllinShaders
import Foundation
import simd
import Testing
@testable import Ollin

/// The surfaces a solid, a sweep, a loft, and a lathe come out with, judged by
/// geometry rather than by a picture: every face on the side its normals are
/// on, whichever way an outline was drawn and whatever sign a size has; a
/// section as wide after a corner as before it; edges that close; and a
/// surface as smooth, or as sharp, as the shape it was made from. GPU-free.
struct MeshShapeTests {

    // MARK: - Helpers

    private func corners(_ mesh: Mesh, _ body: (Vector3, Vector3, Vector3, [Int]) -> Void) {
        for t in stride(from: 0, to: mesh.indices.count - 2, by: 3) {
            let v = [Int(mesh.indices[t]), Int(mesh.indices[t + 1]), Int(mesh.indices[t + 2])]
            body(mesh.positions[v[0]], mesh.positions[v[1]], mesh.positions[v[2]], v)
        }
    }

    /// Six times what the mesh encloses, over six: positive when it faces out.
    private func volume(_ mesh: Mesh) -> Double {
        var six = 0.0
        corners(mesh) { a, b, c, _ in six += a.dot(b.cross(c)) }
        return six / 6
    }

    /// Triangles whose winding and normals face opposite ways, out of those
    /// with any area, and one for a mesh that has none.
    private func disagreeing(_ mesh: Mesh) -> Int {
        var size = 0.0
        for p in mesh.positions { size = max(size, p.length) }
        var count = 0, read = 0
        corners(mesh) { a, b, c, v in
            let face = (b - a).cross(c - a)
            guard face.length > 1e-9 * size * size else { return }
            read += 1
            if face.dot(mesh.normals[v[0]] + mesh.normals[v[1]] + mesh.normals[v[2]]) <= 0 { count += 1 }
        }
        return read == 0 ? 1 : count
    }

    private func area(_ mesh: Mesh) -> Double {
        var twice = 0.0
        corners(mesh) { a, b, c, _ in twice += (b - a).cross(c - a).length }
        return twice / 2
    }

    /// Edges that are not walked exactly once each way, by position, and one
    /// for a mesh with no edges at all, which closes nothing. Parts of one solid
    /// that meet along an edge (`touching`) walk it as often one way as the other.
    private func openEdges(_ mesh: Mesh, grain: Double = 1e-8, touching: Bool = false) -> Int {
        struct Key: Hashable { let x: Int, y: Int, z: Int }
        struct Edge: Hashable { let a: Key, b: Key }
        func key(_ p: Vector3) -> Key {
            Key(x: Int((p.x / grain).rounded()), y: Int((p.y / grain).rounded()), z: Int((p.z / grain).rounded()))
        }
        var edges: [Edge: Int] = [:]
        corners(mesh) { a, b, c, _ in
            let k = [key(a), key(b), key(c)]
            guard k[0] != k[1], k[1] != k[2], k[2] != k[0] else { return }
            for e in 0..<3 { edges[Edge(a: k[e], b: k[(e + 1) % 3]), default: 0] += 1 }
        }
        if edges.isEmpty { return 1 }
        return edges.filter { edges[Edge(a: $0.key.b, b: $0.key.a)] != $0.value || ($0.value != 1 && !touching) }.count
    }

    private func close(_ a: Vector3, _ b: Vector3, _ tolerance: Double = 1e-9) -> Bool { (a - b).length < tolerance }

    private func angle(_ a: Vector3, _ b: Vector3) -> Double {
        acos(min(max(a.normalized.dot(b.normalized), -1), 1)) * 180 / .pi
    }

    private func circle(_ radius: Double, _ segments: Int = 32) -> [Vector2] {
        Profile.ellipse(radiusX: radius, radiusY: radius, segments: segments)
    }

    // MARK: - Sizes

    @Test func aNegativeSizeNeverTurnsASolidInsideOut() {
        let solids: [(String, (Double) -> Mesh)] = [
            ("box", { .box(width: $0, height: 1, depth: 1) }),
            ("sphere", { .sphere(radius: $0) }),
            ("cylinder radius", { .cylinder(radius: $0) }),
            ("cylinder height", { .cylinder(height: $0) }),
            ("torus", { .torus(radius: 2, tube: $0) }),
            ("cone radius", { .cone(radius: $0) }),
            ("cone height", { .cone(height: $0) }),
            ("pyramid width", { .pyramid(width: $0) }),
            ("pyramid height", { .pyramid(height: $0) }),
            ("helix tube", { .helix(radius: 4, tube: $0, height: 9) }),
            ("icosahedron", { .icosahedron(radius: $0) }),
            ("dodecahedron", { .dodecahedron(radius: $0) }),
            ("tetrahedron", { .tetrahedron(radius: $0) }),
            ("octahedron", { .octahedron(radius: $0) }),
            ("torus knot", { .torusKnot(radius: 3, tube: $0) }),
            ("capsule", { .capsule(radius: $0) }),
            ("rounded box", { .roundedBox(width: $0, height: 1, depth: 1) }),
            ("icosphere", { .icosphere(radius: $0) }),
            ("superellipsoid", { .superellipsoid(radius: $0, e1: 0.5, e2: 0.5) }),
            ("extrude", { .extrude(Profile.star(points: 5, outerRadius: 1, innerRadius: 0.5), depth: $0) }),
            ("normalized", { Mesh.box(size: 3).normalized(scale: $0) }),
        ]
        for (name, make) in solids {
            let plain = make(0.6), negative = make(-0.6)
            #expect(disagreeing(negative) == 0, "\(name)")
            #expect(abs(volume(negative) - volume(plain)) < 1e-9, "\(name): \(volume(negative)) against \(volume(plain))")
        }
    }

    @Test func aNegativeHeightPointsAConeDown() {
        for mesh in [Mesh.cone(radius: 1, height: -2), .pyramid(width: 2, depth: 2, height: -2)] {
            let lowest = mesh.positions.filter { $0.y < -1 + 1e-12 }
            #expect(!lowest.isEmpty && lowest.allSatisfy { close($0, Vector3(0, -1, 0)) })
            #expect(volume(mesh) > 0)
        }
    }

    @Test func aSolidOfNoSizeStillFaces() {
        for mesh in [Mesh.icosahedron(radius: 0), .dodecahedron(radius: 0), .pyramid(width: 0, depth: 0, height: 0),
                     .cone(radius: 0, height: 0), .superellipsoid(radius: 0, e1: 1, e2: 1), .roundedBox(size: 0)] {
            #expect(mesh.normals.allSatisfy { abs($0.length - 1) < 1e-9 })
        }
    }

    @Test func aMeshKeepsItsNormalsAtAnySize() throws {
        let plain = Mesh.sphere(radius: 1, segments: 24, rings: 12).generatingSmoothNormals()
        for size in [1e-7, 1e-4, 1e5] {
            let mesh = Mesh.sphere(radius: size, segments: 24, rings: 12).generatingSmoothNormals()
            #expect(zip(mesh.normals, plain.normals).allSatisfy { close($0, $1, 1e-6) }, "radius \(size)")
        }
        // And displaced, which works them out again: dark on one side and light
        // on the other, so the old normals are the wrong ones.
        let ramp = try Image(width: 4, height: 1, straightRGBA: [0, 64, 160, 255].flatMap { [$0, $0, $0, 255] })
        func relief(_ radius: Double) -> Mesh {
            Mesh.sphere(radius: radius, segments: 24, rings: 12).displaced(by: ramp, scale: radius * 0.5)
        }
        let large = relief(1), small = relief(1e-5)
        #expect(zip(small.normals, large.normals).allSatisfy { close($0, $1, 1e-6) })
        #expect(zip(large.normals, Mesh.sphere(segments: 24, rings: 12).normals).contains { !close($0, $1, 0.05) })
    }

    @Test func aSliverFacesTheSameFromEveryCorner() {
        let p = [Vector3(0, 0, 0), Vector3(1e6, 0, 0), Vector3(1e6, 1e-4, 0)]
        for k in 0..<3 {
            let mesh = Mesh(positions: p, indices: [0, 1, 2].map { UInt32(($0 + k) % 3) }).generatingSmoothNormals()
            #expect(mesh.normals.allSatisfy { close($0, .unitZ) }, "\(k)")
        }
    }

    // MARK: - Mirrored and flattened copies

    @Test func everyWayToMoveAMeshTurnsAMirroredOneOver() {
        let part = Mesh.extrude(Profile.star(points: 5, outerRadius: 1, innerRadius: 0.5), depth: 0.5)
        let placement = MeshInstance(position: Vector3(0.3, 0, 0), rotation: .aboutZ(0.4), scale: Vector3(-1, 2, 1))
        let placed = part.placed(placement)
        for copy in [part.transformed(by: placement), part.transformed(by: placement.matrix)] {
            #expect(disagreeing(copy) == 0)
            #expect(volume(copy) > 0)
            // A single-precision matrix moves the points in floats, a placement in doubles.
            #expect(zip(copy.positions, placed.positions).allSatisfy { close($0, $1, 1e-6) })
            #expect(copy.normals == placed.normals && copy.indices == placed.indices)
        }
        #expect(part.transformed(by: placement).positions == placed.positions)
        // A turned copy's tangents turn with it.
        let ball = Mesh.sphere(segments: 12, rings: 8).generatingTangents()
        let turned = ball.transformed(by: MeshInstance(rotation: .aboutY(.pi / 2)))
        #expect(turned.tangents.count == ball.tangents.count)
        for (a, b) in zip(ball.tangents, turned.tangents) {
            #expect(close(Vector3(a.direction.z, a.direction.y, -a.direction.x), b.direction, 1e-5))
        }
    }

    @Test func aMirroredCopyFacesOut() {
        let part = Mesh.extrude(Profile.star(points: 5, outerRadius: 1, innerRadius: 0.5), depth: 0.5)
        for scale in [Vector3(-1, 1, 1), Vector3(1, -2, 1), Vector3(-1, -1, -1), Vector3(-1, -1, 1)] {
            let copy = part.placed(MeshInstance(position: Vector3(0.3, 0, 0), scale: scale))
            #expect(disagreeing(copy) == 0, "\(scale)")
            #expect(abs(volume(copy) - volume(part) * abs(scale.x * scale.y * scale.z)) < 1e-5, "\(scale)")
        }
    }

    @Test func aMirroredMoverCarriesEachCornerFromItsOwnPlace() {
        let mesh = Mesh.cone(radius: 1, height: 2, segments: 12)
        // Every vertex was somewhere of its own a frame ago.
        let was = mesh.positions.enumerated().map { $1 + Vector3(0.01 * Double($0), 0.5, -0.25) }
        let drawer = Drawer()
        drawer.beginFrame()
        drawer.camera(Camera3D(eye: Vector3(0, 0, 6), target: .zero))
        drawer.scale(-1, 1, 1)
        drawer.withMotion(source: "cone") { drawer.drawMesh(mesh, previous: was) }
        #expect(drawer.moverPreviousPositions.count == mesh.indices.count)
        #expect(drawer.meshVertices.count == mesh.indices.count)
        for (now, then) in zip(drawer.meshVertices, drawer.moverPreviousPositions) {
            func at(_ p: SIMD3<Float>, _ q: Vector3) -> Bool { simd_distance(p, SIMD3(Float(-q.x), Float(q.y), Float(q.z))) < 1e-5 }
            let here = SIMD3(now.position.x, now.position.y, now.position.z), there = SIMD3(then.x, then.y, then.z)
            #expect(mesh.positions.indices.contains { at(here, mesh.positions[$0]) && at(there, was[$0]) })
        }
    }

    @Test func aMirroredDrawFacesOut() {
        let drawer = Drawer()
        drawer.beginFrame()
        drawer.camera(Camera3D(eye: Vector3(0, 0, 6), target: .zero))
        drawer.scale(-1, 1, 1)
        drawer.drawMesh(.cone(radius: 1, height: 2, segments: 12))
        let baked = drawer.meshVertices
        #expect(!baked.isEmpty)
        for t in stride(from: 0, to: baked.count - 2, by: 3) {
            func p(_ i: Int) -> SIMD3<Float> { SIMD3(baked[t + i].position.x, baked[t + i].position.y, baked[t + i].position.z) }
            let n = baked[t].normal + baked[t + 1].normal + baked[t + 2].normal
            let face = simd_cross(p(1) - p(0), p(2) - p(0))
            guard simd_length(face) > 1e-6 else { continue }
            #expect(simd_dot(face, SIMD3(n.x, n.y, n.z)) > 0)
        }
    }

    @Test func aMirroredCopyTurnsItsTangentsHandednessOver() {
        let plain = Mesh.sphere(segments: 12, rings: 8).generatingTangents()
        let copy = plain.placed(MeshInstance(scale: Vector3(-1, 1, 1)))
        #expect(!plain.tangents.isEmpty && copy.tangents.count == plain.tangents.count)
        for (a, b) in zip(plain.tangents, copy.tangents) { #expect(a.handedness == -b.handedness) }
    }

    @Test func aFlattenedSolidFacesUpAndDown() {
        let disk = Mesh.sphere(radius: 1, segments: 24, rings: 12)
            .placed(MeshInstance(scale: Vector3(1, 0, 1)))
        #expect(disk.normals.allSatisfy { abs(abs($0.y) - 1) < 1e-6 })
        // The upper half faces up and the lower half down.
        for (n, p) in zip(disk.normals, Mesh.sphere(radius: 1, segments: 24, rings: 12).positions) where abs(p.y) > 1e-9 {
            #expect(n.y * p.y > 0)
        }
    }

    // MARK: - Tangents

    @Test func aTangentIsNeverTheNormal() {
        // Uvs that cover no area: nothing to read a direction from.
        var mesh = Mesh.sphere(radius: 1, segments: 12, rings: 8)
        mesh.uvs = [Vector2](repeating: Vector2(0.5, 0.5), count: mesh.positions.count)
        let made = mesh.generatingTangents()
        #expect(made.tangents.count == made.positions.count)
        for (t, n) in zip(made.tangents, made.normals) {
            #expect(abs(t.direction.length - 1) < 1e-5)
            #expect(abs(t.direction.dot(n)) < 0.99)
        }
    }

    @Test func freshNormalsBringFreshTangents() {
        var mesh = Mesh.sphere(radius: 1, segments: 12, rings: 8).generatingTangents()
        mesh.positions = mesh.positions.map { Vector3($0.x, $0.y * 0.3, $0.z) }
        let made = mesh.generatingSmoothNormals()
        #expect(made.tangents.count == made.positions.count)
        #expect(zip(made.tangents, mesh.tangents).contains { !close($0.direction, $1.direction, 1e-3) })
    }

    // MARK: - Solids

    @Test func aSquareSuperellipsoidClosesAtItsPoles() {
        for e in [0.0, 0.05, 0.3, 1] {
            let mesh = Mesh.superellipsoid(radius: 1, e1: e, e2: e, segments: 32, rings: 16)
            #expect(openEdges(mesh) == 0, "e \(e)")
            #expect(disagreeing(mesh) == 0, "e \(e)")
            #expect(mesh.normals.allSatisfy { abs($0.length - 1) < 1e-9 })
        }
        // Toward 0 it is the box.
        #expect(abs(volume(.superellipsoid(radius: 1, e1: 0.02, e2: 0.02, segments: 64, rings: 64)) - 8) < 0.4)
    }

    @Test func aMobiusBandFacesTheWayItIsWoundAllTheWayRound() {
        for mesh in [Mesh.mobius(radius: 1, width: 0.4, segments: 60, sides: 6), .klein(scale: 0.3, segments: 60, sides: 96)] {
            #expect(disagreeing(mesh) == 0)
            // Neighbors along the band agree too, up to the join.
            var sharpest = 1.0
            corners(mesh) { _, _, _, v in
                sharpest = min(sharpest, mesh.normals[v[0]].dot(mesh.normals[v[1]]), mesh.normals[v[1]].dot(mesh.normals[v[2]]))
            }
            #expect(sharpest > 0.5, "\(sharpest)")
            // The last row lies on the first, turned over: the same places,
            // facing the other way.
            let row = mesh.positions.count / 61, end = mesh.positions.count - row
            #expect(mesh.positions.count == row * 61)
            for j in 0..<row {
                let met = (0..<row).filter { close(mesh.positions[$0], mesh.positions[end + j], 1e-6) }
                // The bottle passes through itself there, so one place may hold two.
                #expect(met.contains { mesh.normals[$0].dot(mesh.normals[end + j]) < -0.999 })
            }
        }
    }

    @Test func aLongBoxRoundsAsSmoothlyAsACube() {
        let mesh = Mesh.roundedBox(width: 10, height: 1, depth: 1, radius: 0.1, segments: 20)
        #expect(openEdges(mesh) == 0)
        #expect(disagreeing(mesh) == 0)
        var widest = 0.0
        corners(mesh) { _, _, _, v in
            for e in 0..<3 { widest = max(widest, angle(mesh.normals[v[e]], mesh.normals[v[(e + 1) % 3]])) }
        }
        // Five steps or more to each eighth of a turn, and a diagonal across two.
        #expect(widest < 14, "\(widest)")
        // The rounding lies on its own radius: an edge's middle is r away from
        // the core's edge.
        for p in mesh.positions {
            let core = Vector3(min(max(p.x, -4.9), 4.9), min(max(p.y, -0.4), 0.4), min(max(p.z, -0.4), 0.4))
            #expect(abs((p - core).length - 0.1) < 1e-9)
        }
    }

    @Test func aBoxPastEverySizeIsStillCounted() {
        #expect(!Mesh.roundedBox(width: 1e308, height: 1e308, depth: 1e308, radius: 4e307, segments: 20).indices.isEmpty)
        #expect(!Mesh.roundedBox(width: .infinity, height: .infinity, depth: .infinity, radius: .infinity).indices.isEmpty)
        #expect(!Mesh.roundedBox(width: .nan, height: 1, depth: 1, radius: .nan).indices.isEmpty)
    }

    @Test func aBoxRoundedByNothingIsTheBox() {
        for segments in [1, 2, 3, 20] {
            let mesh = Mesh.roundedBox(width: 2, height: 1, depth: 3, radius: 0, segments: segments)
            #expect(abs(volume(mesh) - 6) < 1e-9)
            #expect(mesh.normals.allSatisfy { abs(abs($0.x) + abs($0.y) + abs($0.z) - 1) < 1e-12 })
            #expect(openEdges(mesh) == 0)
        }
        // And rounded all the way it is the ball.
        let ball = Mesh.roundedBox(size: 2, radius: 1, segments: 12)
        for (p, n) in zip(ball.positions, ball.normals) {
            #expect(abs(p.length - 1) < 1e-9)
            #expect(close(p, n))
        }
    }

    @Test func aFatTorusIsItsOutside() {
        let mesh = Mesh.torus(radius: 0.5, tube: 0.8, segments: 64, sides: 32)
        #expect(openEdges(mesh) == 0)
        #expect(disagreeing(mesh) == 0)
        // Nothing of it lies inside the solid the ring sweeps.
        for p in mesh.positions {
            let ring = Vector2((p.x * p.x + p.z * p.z).squareRoot() - 0.5, p.y)
            #expect(ring.length > 0.8 - 1e-9)
        }
    }

    @Test func aKnotWithACommonFactorIsLaidOnce() {
        let once = Mesh.torusKnot(p: 1, q: 2, segments: 96), twice = Mesh.torusKnot(p: 2, q: 4, segments: 96)
        #expect(zip(once.positions, twice.positions).allSatisfy { close($0, $1) })
        #expect(abs(volume(once) - volume(twice)) < 1e-9)
    }

    @Test func aHelixEndsSquareToItsCoil() {
        let radius = 0.5, height = 1.0, turns = 2.0
        let mesh = Mesh.helix(radius: radius, tube: 0.1, turns: turns, height: height, segments: 24, sides: 12)
        let run = Vector3(0, height, radius * turns * 2 * .pi).normalized
        let first = mesh.positions[0..<13], center = first.dropLast().reduce(Vector3.zero, +) / 12
        for p in first { #expect(abs((p - center).dot(run)) < 1e-9) }
    }

    // MARK: - The ends of a tube

    @Test func anOpenTubeClosesItsEnds() {
        let bent = Curve3D(curveThrough: [Vector3(0, 0, 0), Vector3(1, 0.4, 0), Vector3(1.6, 0, 1)]).points
        let elbow = [Vector3(0, 0, 0), Vector3(2, 0, 0), Vector3(2, 2, 0)]
        for (name, capped, open) in [
            ("bent", Mesh.tube(along: bent, radius: 0.2), Mesh.tube(along: bent, radius: 0.2, capped: false)),
            ("elbow", Mesh.tube(along: elbow, radius: 0.2), Mesh.tube(along: elbow, radius: 0.2, capped: false)),
            ("two points", Mesh.tube(along: [elbow[0], elbow[1]], radius: 0.2),
             Mesh.tube(along: [elbow[0], elbow[1]], radius: 0.2, capped: false)),
            ("helix", Mesh.helix(), Mesh.helix(capped: false)),
        ] {
            #expect(capped.isClosed == true && open.isClosed == false, "\(name)")
            #expect(openEdges(capped) == 0, "\(name): \(openEdges(capped)) open edges")
            #expect(openEdges(open) == 24, "\(name): \(openEdges(open)) open edges at two ends of 12")
            #expect(disagreeing(capped) == 0, "\(name)")
            #expect(capped.printCheck().isPrintable, "\(name)")
            // Two fans of 12 past the wall, and nothing of the wall moved.
            #expect(capped.triangleCount == open.triangleCount + 24)
            #expect(Array(capped.positions.prefix(open.positions.count)) == open.positions)
            #expect(Array(capped.indices.prefix(open.indices.count)) == open.indices)
            // The disks lie on the two ends and face away from each other.
            let ends = capped.positions.indices.dropFirst(open.positions.count)
            #expect(ends.count == 26)
            for k in ends.prefix(13) { #expect((capped.positions[k] - capped.positions[ends.first!]).length < 0.2 + 1e-9) }
        }
        let straight = Mesh.tube(along: [Vector3(0, 0, -1), Vector3(0, 0, 1)], radius: 0.5, sides: 24)
        #expect(abs(volume(straight) - 12 * 0.25 * sin(2 * .pi / 24) * 2) < 1e-9)
    }

    /// A tube's ends show a picture as a capped sweep's do, upright from outside.
    @Test func aTubesEndsCarryThePictureASweepsDo() {
        let path = [Vector3(0, 0, -1), Vector3(0, 0, 1)], radius = 0.5
        let tube = Mesh.tube(along: path, radius: radius, sides: 24)
        var read = 0
        for k in tube.positions.indices where abs(tube.normals[k].z) > 0.999 {
            let p = tube.positions[k], facing = tube.normals[k].z
            #expect(p.z == facing)
            let expected = Vector2(0.5 + p.x * facing / (2 * radius), 0.5 - p.y / (2 * radius))
            #expect((tube.uvs[k] - expected).length < 1e-9, "at \(p): \(tube.uvs[k]), not \(expected)")
            read += 1
        }
        #expect(read == 50)
        // And on any path, whichever side its rings start on: the picture's right
        // and top are the ones the sweep's own frames name.
        let bent = Curve3D(curveThrough: [Vector3(0, 0, 0), Vector3(1, 0.4, 0), Vector3(1.6, 0, 1)])
        for path in [Curve3D([.zero, .unitY]), Curve3D([.unitY, .zero]), Curve3D([.zero, Vector3(1, 2, -1)]), bent] {
            let wall = Mesh.tube(along: path.points, radius: 0.2, capped: false).positions.count
            let tube = Mesh.tube(along: path.points, radius: 0.2)
            let sweep = Mesh.sweep(Profile.ellipse(radiusX: 0.2, radiusY: 0.2, segments: 12), along: path)
            for (mesh, from) in [(tube, wall), (sweep, (path.points.count) * 13)] {
                #expect(mesh.positions.count > from + 12)
                for k in from..<mesh.positions.count {
                    let onward = (mesh.positions[k] - path.points[0]).length > path.length / 2
                    let frame = onward ? path.frames[path.frames.count - 1] : path.frames[0], side = onward ? 1.0 : -1.0
                    let p = mesh.positions[k] - frame.position
                    let expected = Vector2(0.5 + side * p.dot(frame.normal) / 0.4, 0.5 - p.dot(frame.binormal) / 0.4)
                    #expect((mesh.uvs[k] - expected).length < 1e-6, "\(mesh.uvs[k]), not \(expected)")
                }
            }
        }
    }

    @Test func aTubeWithNoEndsHasNoDisks() {
        let ring = (0..<24).map { k in Vector3(cos(Double(k) / 12 * .pi), 0, sin(Double(k) / 12 * .pi)) }
        let closed = Mesh.tube(along: ring, radius: 0.1, closed: true)
        #expect(closed.triangleCount == 24 * 12 * 2)
        #expect(openEdges(closed) == 0)
        #expect(closed.isClosed == true)
        // A tube of no width is a line, and has nothing to close.
        let thin = Mesh.tube(along: ring, radius: 0)
        #expect(thin.triangleCount == 23 * 12 * 2)
        // A path that goes nowhere is a disk with two sides, and one that is no
        // path at all is nothing.
        let nowhere = Mesh.tube(along: [.zero, .zero], radius: 1)
        #expect(nowhere.positions.allSatisfy { $0.x.isFinite && $0.y.isFinite && $0.z.isFinite })
        #expect(nowhere.positions.suffix(26).map(\.length).reduce(0, +) > 23.99, "two disks of 12 about one center")
        #expect((nowhere.normals.last! + nowhere.normals[nowhere.normals.count - 14]).length < 1e-12)
        // However short, a tube that goes somewhere has two ends.
        let coin = Mesh.tube(along: [.zero, Vector3(0, 0, 1e-10)], radius: 1)
        #expect(coin.triangleCount == 48)
        #expect(Mesh.tube(along: [.zero, Vector3(0, 0, 1e-10)], radius: 1, capped: false).isClosed == false)
        #expect(Mesh.tube(along: [.zero], radius: 1).isEmpty)
        // A coil with no rise comes back to its start the way it left, and is a
        // ring: a disk there would stand inside it.
        for capped in [true, false] {
            let flat = Mesh.helix(radius: 1, tube: 0.2, turns: 1, height: 0, segments: 48, capped: capped)
            #expect(flat.triangleCount == 48 * 12 * 2)
            #expect(openEdges(flat) == 0)
            #expect(flat.isClosed == true && flat.printCheck().isPrintable)
        }
        #expect(Mesh.helix(radius: 1, tube: 1e-8, turns: 1, height: 0, segments: 48).triangleCount == 48 * 12 * 2)
        #expect(Mesh.helix(turns: 0.75, height: 0, segments: 48).triangleCount == (48 * 2 + 2) * 12)
        // So is a path that comes back a quarter turn round, whose rings meet three
        // sides further on.
        var at = Vector3.zero, steps = [at]
        for step in [Vector3(1, 0, 0), Vector3(0, 1, 0), Vector3(0, 0, 1), Vector3(1, 0, 0), Vector3(0, -1, 0),
                     Vector3(-3, 0, 0), Vector3(0, 0, -1), Vector3(1, 0, 0)] {
            at += step
            steps.append(at)
        }
        let turned = Mesh.tube(along: steps, radius: 0.1), open = Mesh.tube(along: steps, radius: 0.1, capped: false)
        #expect(turned.triangleCount == open.triangleCount)
        #expect(turned.isClosed == true && openEdges(turned) == 0)
    }

    // MARK: - Extrusions

    @Test func wallsFaceOutOfAnExtrusionHoweverItWasDrawn() {
        let square = Profile.rectangle(width: 2, height: 2), hole = Profile.rectangle(width: 1, height: 1)
        for outer in [square, square.reversed()] {
            for inner in [hole, hole.reversed()] {
                let mesh = Mesh.extrude(Shape(outer: Array(outer), holes: [Array(inner)]), depth: 1)
                #expect(disagreeing(mesh) == 0)
                #expect(openEdges(mesh) == 0)
                #expect(abs(volume(mesh) - 3) < 1e-9)
            }
        }
    }

    @Test func outlinesThatCrossOrRepeatStillMakeASolid() {
        let square = Profile.rectangle(width: 2, height: 2)
        func contour(_ points: [Vector2], _ shift: Double = 0) -> Contour {
            Contour(points.map { $0 + Vector2(shift, 0) }, closed: true)
        }
        // A square inside another, both counted in: the inner one bounds nothing.
        let nested = Shape(contours: [contour(square), contour(Profile.rectangle(width: 1, height: 1))], winding: .nonZero)
        #expect(abs(volume(.extrude(nested, depth: 1)) - 4) < 1e-9)
        #expect(openEdges(.extrude(nested, depth: 1)) == 0)
        // Two that stand side by side share an edge, which is inside the solid.
        let beside = Mesh.extrude(Shape(contours: [contour(square), contour(square, 2)]), depth: 1)
        #expect(abs(volume(beside) - 8) < 1e-5)
        #expect(openEdges(beside, grain: 1e-5) == 0)
        // And when only one of them has a point part way along it.
        let left = [Vector2(0, 0), Vector2(1, 0), Vector2(1, 1), Vector2(0, 1)]
        let split = [Vector2(1, 0), Vector2(2, 0), Vector2(2, 1), Vector2(1, 1), Vector2(1, 0.5)]
        for pair in [[left, split], [split, left]] {
            let joined = Mesh.extrude(Shape(contours: pair.map { contour($0) }), depth: 1)
            #expect(abs(volume(joined) - 2) < 1e-5)
            #expect(abs(area(joined) - 10) < 1e-5, "\(area(joined))")
        }
        // So is a slit cut to reach a hole.
        let keyhole = [Vector2(-1, -1), Vector2(1, -1), Vector2(1, 0), Vector2(0.5, 0), Vector2(0.5, -0.5), Vector2(-0.5, -0.5),
                       Vector2(-0.5, 0.5), Vector2(0.5, 0.5), Vector2(0.5, 0), Vector2(1, 0), Vector2(1, 1), Vector2(-1, 1)]
        let framed = Mesh.extrude(Shape(contours: [contour(keyhole)]), depth: 1)
        #expect(abs(volume(framed) - 3) < 1e-5)
        #expect(openEdges(framed, grain: 1e-5) == 0)
        // Two the same cancel under even-odd, and are one under nonzero.
        #expect(Mesh.extrude(Shape(contours: [contour(square), contour(square)], winding: .evenOdd), depth: 1).indices.isEmpty)
        #expect(abs(volume(.extrude(Shape(contours: [contour(square), contour(square)], winding: .nonZero), depth: 1)) - 4) < 1e-5)
        let pointed = [square[0], (square[0] + square[1]) * 0.5] + square.dropFirst()
        #expect(Mesh.extrude(Shape(contours: [contour(square), contour(pointed)], winding: .evenOdd), depth: 1).indices.isEmpty)
        // Two that overlap, and a star drawn in one crossing stroke.
        let overlapping = Shape(contours: [contour(square), contour(square, 1)], winding: .nonZero)
        let joined = Mesh.extrude(overlapping, depth: 1)
        #expect(abs(volume(joined) - 6) < 1e-5)
        #expect(openEdges(joined, grain: 1e-5) == 0)
        #expect(disagreeing(joined) == 0)
        let points = (0..<5).map { i in Vector2(cos(Double(i) * 0.8 * .pi), sin(Double(i) * 0.8 * .pi)) }
        for winding in [FillWinding.nonZero, .evenOdd] {
            let star = Mesh.extrude(Shape(contours: [contour(points)], winding: winding), depth: 1)
            #expect(openEdges(star, grain: 1e-5, touching: true) == 0)
            #expect(disagreeing(star) == 0)
        }
    }

    @Test func aRoundWallIsSmoothAndASquareOneSharp() {
        let round = Mesh.extrude(circle(1, 48), depth: 1), square = Mesh.extrude(Profile.rectangle(width: 2, height: 2), depth: 1)
        for (p, n) in zip(round.positions, round.normals) where abs(n.z) < 0.5 {
            #expect(close(n, Vector3(p.x, p.y, 0).normalized, 1e-9))
        }
        #expect(square.normals.allSatisfy { abs(abs($0.x) + abs($0.y) + abs($0.z) - 1) < 1e-12 })
    }

    // MARK: - Turning a profile

    @Test func aLatheFacesOutListedUpOrDown() {
        let vase = [Vector2(0, -1), Vector2(0.6, -1), Vector2(0.8, 0), Vector2(0.3, 0.6), Vector2(0.5, 1), Vector2(0, 1)]
        let up = Mesh.lathe(vase), down = Mesh.lathe(vase.reversed())
        for mesh in [up, down] {
            #expect(disagreeing(mesh) == 0)
            #expect(openEdges(mesh) == 0)
            #expect(volume(mesh) > 0)
        }
        #expect(abs(volume(up) - volume(down)) < 1e-9)
    }

    @Test func aTurnedDrumHasAFlatLidAndATurnedBallIsRound() {
        let drum = Mesh.lathe([Vector2(0, -1), Vector2(1, -1), Vector2(1, 1), Vector2(0, 1)])
        #expect(drum.normals.allSatisfy { abs($0.y) < 1e-12 || abs(abs($0.y) - 1) < 1e-12 })
        let ball = Mesh.lathe((0...32).map { i in
            let a = (Double(i) / 32 - 0.5) * .pi
            return Vector2(cos(a), sin(a))
        }, segments: 64)
        for (p, n) in zip(ball.positions, ball.normals) { #expect(angle(p, n) < 0.01) }
    }

    @Test func aProfileThatComesBackToItsStartTurnsIntoARing() {
        let ring = circle(0.3, 24).map { $0 + Vector2(1, 0) }
        let mesh = Mesh.lathe(ring + [ring[0]])
        #expect(openEdges(mesh) == 0)
        #expect(disagreeing(mesh) == 0)
        #expect(mesh.isClosed == true)
        // Smooth across the place the profile starts, too.
        let center = Vector3(1, 0, 0)
        for (p, n) in zip(mesh.positions, mesh.normals) where abs(p.z) < 1e-12 && p.x > 0 {
            #expect(angle(p - center, n) < 0.01)
        }
    }

    // MARK: - A path that turns a corner

    /// A rail with one square corner.
    private let elbow = Curve3D([Vector3(0, 0, 0), Vector3(0, 0, 2), Vector3(2, 0, 2)])

    @Test func aSweptSquareKeepsItsWidthRoundACorner() {
        let mesh = Mesh.sweep(Profile.rectangle(width: 0.4, height: 0.4), along: elbow)
        #expect(openEdges(mesh) == 0)
        #expect(disagreeing(mesh) == 0)
        // Two legs mitered: the cross-section times the length of the middle.
        #expect(abs(volume(mesh) - 0.16 * 4) < 1e-9)
        // Every wall faces straight across its own leg.
        #expect(mesh.normals.allSatisfy { max(abs($0.x), abs($0.y), abs($0.z)) > 1 - 1e-9 })
    }

    @Test func aTubeKeepsItsWidthRoundACorner() {
        let mesh = Mesh.tube(along: elbow.points, radius: 0.2, sides: 24, capped: false)
        for p in mesh.positions {
            let first = Vector2(p.x, p.y).length, second = Vector2(p.y, p.z - 2).length
            #expect(abs(first - 0.2) < 1e-9 || abs(second - 0.2) < 1e-9)
        }
        #expect(disagreeing(mesh) == 0)
    }

    @Test func aPictureFrameClosesWithFourMiters() {
        let rail = Curve3D([Vector3(-2, -1, 0), Vector3(2, -1, 0), Vector3(2, 1, 0), Vector3(-2, 1, 0)], closed: true)
        let mesh = Mesh.sweep(Profile.rectangle(width: 0.2, height: 0.2), along: rail)
        #expect(openEdges(mesh) == 0)
        #expect(disagreeing(mesh) == 0)
        #expect(abs(volume(mesh) - 0.04 * 12) < 1e-9)
    }

    /// A loop whose size or turn ends elsewhere than it began has a step in it,
    /// and one turned by as much as its shape looks the same after has none.
    @Test func aLoopThatDoesNotComeBackIsOpen() {
        let loop = Curve3D((0..<24).map { let a = Double($0) / 24 * .tau; return Vector3(cos(a) * 3, 0, sin(a) * 3) }, closed: true)
        let square = Profile.rectangle(width: 0.4, height: 0.4)
        #expect(Mesh.sweep(square, along: loop).isClosed == true)
        #expect(Mesh.sweep(square, along: loop, twist: { $0 * .pi / 2 }).isClosed == true)
        #expect(Mesh.sweep(square, along: loop, twist: { $0 * .tau }).isClosed == true)
        #expect(Mesh.sweep(square, along: loop, twist: { $0 }).isClosed == false)
        #expect(Mesh.sweep(square, along: loop, scale: { 1 + $0 }).isClosed == false)
        // The same corners, joined in another order, are another shape.
        let notched = [Vector2(-1, -1), Vector2(0, 0), Vector2(1, -1), Vector2(1, 1), Vector2(-1, 1)].map { $0 * 0.2 }
        #expect(Mesh.sweep(notched, along: loop, twist: { $0 * .pi }).isClosed == false)
        #expect(Mesh.sweep(notched, along: loop, twist: { $0 * .tau }).isClosed == true)
        #expect(Mesh.sweep(circle(0.2, 2048), along: loop, twist: { $0 * .pi / 2 }).isClosed == true)
    }

    /// Two strands that change places after half a turn are one closed solid.
    @Test func twoStrandsThatChangePlacesClose() {
        let loop = Curve3D((0..<48).map { let a = Double($0) / 48 * .tau; return Vector3(cos(a) * 3, 0, sin(a) * 3) }, closed: true)
        func pair(_ height: Double) -> Shape {
            Shape(contours: [(-0.5, 0.2), (0.5, height)].map { x, size in
                Contour([Vector2(-0.1, -size / 2), Vector2(0.1, -size / 2), Vector2(0.1, size / 2), Vector2(-0.1, size / 2)].map { $0 + Vector2(x, 0) }, closed: true)
            })
        }
        let mesh = Mesh.sweep(pair(0.2), along: loop, twist: { $0 * .pi })
        #expect(mesh.isClosed == true)
        #expect(openEdges(mesh) == 0)
        let starts = mesh.positions.indices.filter { mesh.uvs[$0].y == 0 }, ends = mesh.positions.indices.filter { mesh.uvs[$0].y == 1 }
        #expect(starts.count >= 16 && starts.count == ends.count)
        for s in starts {
            #expect(ends.contains { close(mesh.positions[s], mesh.positions[$0]) && close(mesh.normals[s], mesh.normals[$0], 1e-6) })
        }
        // Two of different heights do not meet there.
        #expect(Mesh.sweep(pair(0.3), along: loop, twist: { $0 * .pi }).isClosed == false)
    }

    /// The light runs over the join of a loop that comes back a quarter turned
    /// as it does everywhere else.
    @Test func aQuarterTurnedLoopHasNoSeamInItsLight() {
        let loop = Curve3D((0..<24).map { let a = Double($0) / 24 * .tau; return Vector3(cos(a) * 3, 0, sin(a) * 3) }, closed: true)
        let mesh = Mesh.sweep(Profile.rectangle(width: 0.6, height: 0.6), along: loop, twist: { $0 * .pi / 2 })
        let starts = mesh.positions.indices.filter { mesh.uvs[$0].y == 0 }, ends = mesh.positions.indices.filter { mesh.uvs[$0].y == 1 }
        #expect(starts.count >= 8 && starts.count == ends.count)
        for s in starts {
            #expect(ends.contains { close(mesh.positions[s], mesh.positions[$0]) && close(mesh.normals[s], mesh.normals[$0], 1e-6) })
        }
    }

    /// Straight legs of a square keep exactly the square's area times the length
    /// of the path, so a leg that twists between two corners shows as less.
    @Test func aLegBetweenTwoCornersDoesNotTwist() {
        let square = Profile.rectangle(width: 0.4, height: 0.4)
        for points in [[Vector3(0, 0, 0), Vector3(0, 0, 2), Vector3(2, 0, 2), Vector3(2, 2, 2)],
                       [Vector3(0, 0, 0), Vector3(0, 0, 2), Vector3(2, 0, 2), Vector3(2, 2, 2), Vector3(0, 2, 2), Vector3(0, 2, 0)]] {
            let path = Curve3D(points), mesh = Mesh.sweep(square, along: path)
            #expect(openEdges(mesh) == 0)
            #expect(abs(volume(mesh) - 0.16 * path.length) < 1e-9, "\(volume(mesh)) for \(path.length)")
        }
    }

    /// Nothing laid before a corner stands past the plane the corner is cut in,
    /// and nothing laid after it stands short of it.
    @Test func nothingFoldsBackAtACorner() {
        let elbow = [Vector3(0, 0, 0), Vector3(0, 0, 2), Vector3(2, 0, 2)]
        let fine = Curve3D((0...20).map { Vector3(0, 0, Double($0) / 10) } + (1...20).map { Vector3(Double($0) / 10, 0, 2) })
        let square = Profile.rectangle(width: 1, height: 1)
        let meshes = [Mesh.loft([1, 1.2, 1].map { Profile.rectangle(width: $0, height: $0) }, along: Curve3D(elbow)),
                      Mesh.sweep(square, along: fine),
                      Mesh.sweep(square, along: fine, scale: { 1 - $0 * 0.5 }),
                      Mesh.tube(along: fine.points, radius: 0.5, sides: 24)]
        for (m, mesh) in meshes.enumerated() {
            #expect(!mesh.indices.isEmpty)
            #expect(disagreeing(mesh) == 0, "\(m)")
            corners(mesh) { a, b, c, _ in
                // How far past the cut each corner of the triangle stands.
                let past = [a, b, c].map { ($0.x + $0.z - 2) / 2.0.squareRoot() }
                #expect(past.allSatisfy { $0 < 1e-9 } || past.allSatisfy { $0 > -1e-9 }, "\(m): \(past)")
            }
        }
        #expect(openEdges(meshes[0]) == 0)
        #expect(abs(volume(meshes[1]) - 4) < 1e-9)
    }

    /// Between two cuts every side of a straight leg is as long as the leg on
    /// average, so a solid that folds nowhere has walls of exactly its outline's
    /// length times the path's.
    @Test func aLegWithLittleRoomKeepsItsRingsInOrder() {
        // The loop starts a tenth before a corner.
        let loop = Curve3D([Vector3(0, 0, 1.9), Vector3(0, 0, 2), Vector3(2, 0, 2), Vector3(2, 0, 0), Vector3(0, 0, 0)], closed: true)
        let frame = Mesh.sweep(Profile.rectangle(width: 1, height: 1), along: loop)
        #expect(openEdges(frame) == 0)
        #expect(abs(area(frame) - 32) < 1e-9, "\(area(frame))")
        #expect(abs(volume(frame) - 8) < 1e-9, "\(volume(frame))")
        // Two cuts with a quarter left between them, and a ring standing there.
        let path = Curve3D([Vector3(1, 0, 0.75), Vector3(0, 0, 0), Vector3(0, 0, 1), Vector3(0, 0, 1.75), Vector3(1.25, 0, 1.75)])
        let tube = Mesh.tube(along: path.points, radius: 0.5, sides: 24, capped: false), round = 24 * sin(Double.pi / 24)
        #expect(abs(area(tube) - round * path.length) < 1e-9, "\(area(tube)) for \(round * path.length)")
        // A shape that is small only at the corner.
        let pinched = Mesh.sweep(Profile.rectangle(width: 1, height: 1),
                                 along: Curve3D([Vector3(0, 0, 0), Vector3(0, 0, 1.75), Vector3(0, 0, 2), Vector3(2, 0, 2)]),
                                 scale: { abs($0 - 0.5) < 1e-9 ? 0.1 : 1 })
        #expect(!pinched.indices.isEmpty)
        corners(pinched) { a, b, c, _ in
            let past = [a, b, c].map { $0.x + $0.z - 2 }
            #expect(past.allSatisfy { $0 < 1e-9 } || past.allSatisfy { $0 > -1e-9 }, "\(past)")
        }
    }

    @Test func aHairpinIsCutOffInsteadOfRunningAway() {
        let rail = Curve3D([Vector3(0, 0, 0), Vector3(0, 0, 2), Vector3(0.1, 0, 0)])
        let mesh = Mesh.sweep(Profile.rectangle(width: 0.2, height: 0.2), along: rail)
        #expect(mesh.positions.allSatisfy { $0.z < 2.2 })
        #expect(openEdges(mesh) == 0)
        #expect(mesh.positions.allSatisfy { $0.x.isFinite && $0.y.isFinite && $0.z.isFinite })
    }

    @Test func aPointGivenTwiceChangesNothing() {
        let plain = [Vector3(0, 0, 0), Vector3(0, 0, 1), Vector3(0.2, 0, 2), Vector3(0.6, 0, 3)]
        let doubled = [plain[0], plain[0], plain[1], plain[1], plain[1], plain[2], plain[3], plain[3]]
        let square = Profile.rectangle(width: 0.4, height: 0.4)
        let a = Mesh.sweep(square, along: Curve3D(plain)), b = Mesh.sweep(square, along: Curve3D(doubled))
        #expect(a.positions.count == b.positions.count)
        #expect(zip(a.positions, b.positions).allSatisfy { close($0, $1) })
        #expect(zip(a.normals, b.normals).allSatisfy { close($0, $1) })
        #expect(Curve3D(doubled).frames.allSatisfy { abs($0.tangent.length - 1) < 1e-12 })
        // Nor does one that is off by a hair, to the side.
        let near = Mesh.sweep(square, along: Curve3D([Vector3(0, 0, 0), Vector3(0, 0, 1), Vector3(1e-10, 0, 1), Vector3(0, 0, 2)]))
        let straight = Mesh.sweep(square, along: Curve3D([Vector3(0, 0, 0), Vector3(0, 0, 1), Vector3(0, 0, 2)]))
        #expect(near.positions.count == straight.positions.count)
        #expect(zip(near.positions, straight.positions).allSatisfy { close($0, $1, 1e-8) })
        // Nor where the path turns straight back.
        let back = Curve3D([Vector3(0, 0, 0), Vector3(0, 0, 1), Vector3(0, 0, 0.99999)])
        let doubledBack = Curve3D([Vector3(0, 0, 0), Vector3(0, 0, 1), Vector3(0, 1e-10, 1), Vector3(0, 0, 0.99999)])
        #expect(close(back.frames[2].normal, doubledBack.frames[3].normal, 1e-4))
    }

    @Test func aPathOutAndBackHasAWayItRuns() {
        let there = Curve3D([Vector3(0, 0, 0), Vector3(3, 0, 0)], closed: true)
        #expect(there.frames.allSatisfy { abs($0.tangent.length - 1) < 1e-9 && abs($0.normal.length - 1) < 1e-9 })
        // Out and straight back: each leg runs its own way, and neither crosses
        // itself on the way.
        let square = Profile.rectangle(width: 0.4, height: 0.4)
        let back = Mesh.sweep(square, along: Curve3D([Vector3(0, 0, 0), Vector3(0, 0, 2), Vector3(0, 0, 1)]))
        #expect(openEdges(back, touching: true) == 0)
        #expect(abs(volume(back) - 0.16 * 3) < 1e-9, "\(volume(back))")
    }

    @Test func aSweepThatEndsInAPointKeepsItsNormals() {
        let cone = Mesh.sweep(circle(0.5, 48), along: Curve3D([Vector3(0, 0, 0), Vector3(0, 0, 1)]), scale: { 1 - $0 })
        #expect(openEdges(cone) == 0)
        #expect(disagreeing(cone) == 0)
        let lean = Vector3(1, 0, 0.5).normalized.z
        for (p, n) in zip(cone.positions, cone.normals) where p.z > 1 - 1e-12 { #expect(abs(n.z - lean) < 1e-3, "\(n)") }
        // Turned half round by a size below zero, it ends the same way.
        let turned = Mesh.sweep(circle(0.5, 48), along: Curve3D([Vector3(0, 0, 0), Vector3(0, 0, 1)]), scale: { $0 - 1 })
        corners(turned) { a, b, c, v in
            let face = (b - a).cross(c - a)
            guard face.length > 1e-9 else { return }
            for i in v { #expect(face.dot(turned.normals[i]) > 0) }
        }
    }

    // MARK: - Lofts

    /// A size that passes through 0 makes two cones tip to tip, each facing its
    /// own way right up to the point, wherever the path's own points fall.
    @Test func aSizeThatPassesThroughNothingMakesTwoCones() {
        for (points, size) in [([0.0, 1, 2], { 2 * $0 - 1 }), ([0.0, 2], { 1 - 2 * $0 }), ([0.0, 0.7, 1.5, 2], { 2 * $0 - 1 })] as [([Double], (Double) -> Double)] {
            let mesh = Mesh.sweep(circle(0.5, 48), along: Curve3D(points.map { Vector3(0, 0, $0) }), scale: size)
            let full = 48 * 0.125 * sin(2 * Double.pi / 48) * 2 / 3
            #expect(abs(volume(mesh) - full) < 1e-9, "\(volume(mesh)) for \(full)")
            corners(mesh) { a, b, c, v in
                let face = (b - a).cross(c - a)
                guard face.length > 1e-9 else { return }
                for i in v { #expect(face.normalized.dot(mesh.normals[i]) > 0.9) }
            }
        }
    }

    @Test func aLoftLeavesASectionTheWayItArrived() {
        // Widths 1, 2, 2.2 at places as uneven as they come.
        let step = 1e-4
        let path = Curve3D([0, 0.125 - step, 0.125, 0.125 + step, 1].map { Vector3(0, 0, $0) })
        let mesh = Mesh.loft([1.0, 2.0, 2.2].map { Profile.rectangle(width: $0, height: $0) }, along: path,
                             at: [0, 0.125, 1], capped: false)
        func width(_ z: Double) -> Double {
            mesh.positions.filter { abs($0.z - z) < 1e-9 }.map { abs($0.x) }.max() ?? .nan
        }
        let arriving = (width(0.125) - width(0.125 - step)) / step, leaving = (width(0.125 + step) - width(0.125)) / step
        #expect(abs(arriving - leaving) < 0.1 * abs(arriving), "\(arriving) then \(leaving)")
    }

    @Test func aLoftOnTwoPointsStillCurves() {
        let sections = [1.0, 0.4, 1.2].map { circle($0, 24) }
        let coarse = Mesh.loft(sections, along: Curve3D([Vector3(0, 0, 0), Vector3(0, 0, 1)]))
        let fine = Mesh.loft(sections, along: Curve3D((0...32).map { Vector3(0, 0, Double($0) / 32) }))
        #expect(coarse.positions.count == fine.positions.count)
        #expect(zip(coarse.positions, fine.positions).allSatisfy { close($0, $1, 1e-9) })
        // A straight blend needs no more than it was given.
        let straight = Mesh.loft(sections, along: Curve3D([Vector3(0, 0, 0), Vector3(0, 0, 1)]), smoothed: false, capped: false)
        #expect(Set(straight.positions.map { ($0.z * 1e6).rounded() }).count == 3)
    }

    /// A section that turns a little at a time carries its seam with it, with no
    /// jump from one of the starts tried to the next.
    @Test func aTurningSectionCarriesItsSeamSmoothly() throws {
        func egg(_ turn: Double) -> [Vector2] {
            (0..<200).map { i in
                let a = Double(i) / 200 * 2 * .pi
                let r = 1 + 0.2 * cos(a)
                return Vector2(r * cos(a + turn), r * sin(a + turn))
            }
        }
        let path = Curve3D([Vector3(0, 0, 0), Vector3(0, 0, 1)]), step = 0.0005
        func seam(_ turn: Double) throws -> Vector3 {
            let mesh = Mesh.loft([egg(0), egg(turn)], along: path, capped: false)
            return try #require(mesh.positions.first { $0.z == 1 })
        }
        var last = try seam(0), furthest = 0.0
        for k in 1...80 {
            let next = try seam(Double(k) * step)
            furthest = max(furthest, (next - last).length)
            last = next
        }
        #expect(furthest < step * 3, "\(furthest)")
    }

    /// Sections that share no points ask for a column of each one's on all of
    /// the others, which is counted before it is laid out.
    @Test func aLoftTooLargeToHoldLaysNothing() {
        let sections = (0..<3000).map { k in
            Shape(contours: [Contour([Vector2(0, 0), Vector2(Double(k + 1) / 3001, 0), Vector2(1, 0)], closed: false)])
        }
        let line = Curve3D([Vector3(0, 0, 0), Vector3(0, 0, 1)])
        #expect(Mesh.loft(sections, along: line).indices.isEmpty)
        // Fewer of them fit, but not with the rows a surface that curves asks for.
        let waves = (0..<1100).map { k in
            let y = Double(k % 2)
            return Shape(contours: [Contour([Vector2(0, y), Vector2(Double(k + 1) / 1101, y), Vector2(1, y)], closed: false)])
        }
        #expect(Mesh.loft(waves, along: line).indices.isEmpty)
    }
}
