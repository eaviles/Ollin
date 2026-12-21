import COllinShaders
import Foundation
import simd
import Testing
@testable import Ollin
import OllinTestSupport

/// What a mesh does with input nobody meant: a corner that points past the
/// vertices, a part with no faces, stations that cross while they move, a
/// count no machine can hold, a piece of a model facing the wrong way. None of
/// it ends the program, and none of it spoils the geometry beside it.
/// GPU-free.
struct MeshSafetyTests {

    // MARK: - Helpers

    /// Two triangles side by side in the xy-plane.
    private var pair: Mesh {
        Mesh(positions: [Vector3(0, 0, 0), Vector3(1, 0, 0), Vector3(1, 1, 0), Vector3(0, 1, 0)],
             normals: [Vector3](repeating: .unitZ, count: 4),
             indices: [0, 1, 2, 0, 2, 3])
    }

    /// The pair with its first triangle reaching past the last vertex.
    private var broken: Mesh {
        var mesh = pair
        mesh.indices = [0, 1, 99, 0, 2, 3]
        return mesh
    }

    private func camera(_ drawer: Drawer) {
        drawer.beginFrame()
        drawer.camera(Camera3D(eye: Vector3(0, 0, 6), target: .zero))
    }

    private func points(_ vertices: [OllinMeshVertex]) -> [SIMD3<Float>] {
        vertices.map { SIMD3($0.position.x, $0.position.y, $0.position.z) }
    }

    private let straight = Curve3D([Vector3(0, 0, 0), Vector3(0, 0, 1)])

    // MARK: - A corner past the vertices

    @Test func aBadCornerDropsItsOwnTriangleAndNothingElse() {
        let whole = Drawer(), cut = Drawer()
        camera(whole); camera(cut)
        var last = pair
        last.indices = [0, 2, 3]
        whole.drawMesh(last)
        whole.drawMesh(.box(size: 1))
        cut.drawMesh(broken)
        cut.drawMesh(.box(size: 1))
        // The box after it stands on the same triangles either way.
        #expect(cut.meshVertices.count == 3 + 36)
        #expect(points(cut.meshVertices) == points(whole.meshVertices))
    }

    @Test func aBadCornerDropsItsTriangleFromEveryCopy() {
        let drawer = Drawer()
        camera(drawer)
        drawer.drawMeshInstanced(broken, instances: [MeshInstance(), MeshInstance(position: .unitX)])
        #expect(drawer.instancedMeshVertices.count == 3)
    }

    @Test func aBadCornerDropsItsTriangleFromAPaintedMesh() {
        let drawer = Drawer()
        camera(drawer)
        drawer.occluding { drawer.drawMesh(broken) }
        #expect(drawer.meshVertices.count == 3)
    }

    @Test func aLeftoverCornerOrTwoIsNoTriangle() {
        for extra in [[UInt32(1)], [1, 2]] {
            var mesh = pair
            mesh.indices += extra
            let drawer = Drawer()
            camera(drawer)
            drawer.drawMesh(mesh)
            #expect(drawer.meshVertices.count == 6)
        }
        #expect(Mesh(positions: [.zero], indices: [0]).isEmpty)
    }

    @Test func smoothingAMeshWithABadCornerSmoothsTheRest() {
        var kept = pair
        kept.indices = [0, 2, 3]
        let cut = broken.subdivided(.loop, levels: 2), whole = kept.subdivided(.loop, levels: 2)
        #expect(cut.triangleCount == whole.triangleCount)
        #expect(cut.triangleCount == 16)
    }

    @Test func aPartWithNoFacesLeavesTheJoinAsItWas() {
        let plane = Mesh.plane(width: 2, depth: 2)
        let lone = Mesh(positions: [Vector3(50, 0, 0)], indices: [0])
        let pointing = Mesh(positions: [Vector3(0, 70, 0)], indices: [5, 6, 7])
        let joined = Mesh.joined([lone, plane, pointing])
        #expect(joined.positions == plane.positions)
        #expect(joined.uvs == plane.uvs)
        #expect(joined.indices == plane.indices)
        #expect(joined.bounds == plane.bounds)
    }

    // MARK: - Sections that move past each other

    private var sections: [Shape] {
        [0.4, 1.0, 0.6, 0.8].map { Shape(Profile.rectangle(width: $0, height: $0)) }
    }

    /// The box round a mesh, and that every number in it is one.
    private func isSound(_ mesh: Mesh) -> Bool {
        !mesh.isEmpty && mesh.positions.allSatisfy { $0.x.isFinite && $0.y.isFinite && $0.z.isFinite }
            && mesh.normals.allSatisfy { abs($0.length - 1) < 1e-9 }
    }

    @Test func stationsThatMeetOrCrossAreHeldInOrder() {
        for at in [[0, 0.5, 0.5, 1], [0, 0.7, 0.3, 1], [0.2, 0.1, 0.9, 0.8], [1, 1, 1, 1], [0, 0, 0, 0],
                   [-3, 0.5, 0.6, 7], [0, .nan, 0.6, 1], [.nan, .nan, .nan, .nan], [-.infinity, 0.1, 0.2, .infinity]] {
            for smoothed in [true, false] {
                let mesh = Mesh.loft(sections, along: straight, at: at, smoothed: smoothed)
                #expect(isSound(mesh), "stations \(at)")
                let low = mesh.bounds.min.z, high = mesh.bounds.max.z
                #expect(low == 0 && high == 1, "stations \(at)")
            }
        }
        let ring = Curve3D((0..<24).map { let a = Double($0) / 24 * .tau; return Vector3(cos(a) * 3, 0, sin(a) * 3) },
                           closed: true)
        for at in [[0, 0.5, 0.5, 1], [0.9, 0.1, 0.5, 0.4], [1, 1, 1, 1]] {
            #expect(isSound(Mesh.loft(sections, along: ring, at: at)), "stations \(at)")
        }
    }

    /// Two sections that meet leave both of them on the surface, one on the
    /// other: a step, and the surface moves toward it without a jump.
    @Test func sectionsThatMeetMakeAStep() {
        let met = Mesh.loft(sections, along: straight, at: [0, 0.5, 0.5, 1], smoothed: false)
        let near = Mesh.loft(sections, along: straight, at: [0, 0.499999, 0.5, 1], smoothed: false)
        #expect(met.positions.count == near.positions.count)
        for (p, q) in zip(met.positions, near.positions) { #expect((p - q).length < 1e-5) }
        func reach(_ mesh: Mesh) -> Double { mesh.positions.filter { abs($0.z - 0.5) < 1e-5 }.map(\.x).max() ?? 0 }
        #expect(abs(reach(met) - 0.5) < 1e-9)        // the wide one is there
        #expect(met.printCheck().isPrintable)
    }

    @Test func stationsOfAnotherCountSpaceTheSectionsEvenly() {
        let even = Mesh.loft(sections, along: straight)
        for at in [[0, 1], [0, 0.2, 0.4, 0.6, 1], []] {
            let mesh = Mesh.loft(sections, along: straight, at: at)
            #expect(mesh.positions == even.positions, "stations \(at)")
        }
    }

    /// Everything else that walks a mesh's corners: how much it holds, where it
    /// balances, cutting, the file writers, and the tangents, where a split
    /// adds vertices a bad corner could come to name.
    @Test func everyReaderLeavesABadCornerOut() throws {
        var box = Mesh.box(size: 1)
        box.indices += [0, 1, 99, 4]
        #expect(abs(box.volume - 1) < 1e-12)
        #expect(box.centroid.length < 1e-12)
        let apart = Mesh.box(size: 1).mapPositions { $0 + Vector3(5, 0, 0) }
        #expect(abs(box.union(apart).volume - 2) < 1e-9)
        #expect(abs(box.union(.box(size: 2)).volume - 8) < 1e-9)
        #expect(abs(Mesh.box(size: 2).subtracting(box).volume - 7) < 1e-9)

        // Two triangles whose uvs mirror each other, so the split adds a
        // vertex 4, which the third triangle names before there is one.
        var mirrored = pair
        mirrored.uvs = [Vector2(0, 0), Vector2(1, 0), Vector2(1, 1), Vector2(1, 0)]
        mirrored.indices += [1, 3, 4]
        let made = mirrored.generatingTangents()
        #expect(made.positions.count > 4)
        #expect(made.wholeIndices.count == 6)

        // A mesh with no whole triangle places nothing.
        let field = MeshField()
        field.place(Mesh(positions: [.zero], indices: [0, 1, 2]), at: [MeshInstance()])
        #expect(field.isEmpty)
    }

    /// Vertices drawn in order with no index list, the last of them short of a
    /// triangle: the next primitive still starts on its own first vertex.
    @Test func leftoverVerticesOfAPrimitiveAreItsOwn() {
        #expect(GLTFDocument.triangles(nil, vertexCount: 4) == [0, 1, 2])
        #expect(GLTFDocument.triangles(nil, vertexCount: 6) == [0, 1, 2, 3, 4, 5])
        #expect(GLTFDocument.triangles(nil, vertexCount: 2).isEmpty)
    }

    /// A part of a model whose list of triangles the file does not hold is left
    /// out: its vertices taken in order would be a surface nobody made.
    @Test func aPartWhoseTriangleListIsMissingIsLeftOut() throws {
        var buffer = Data()
        for f: Float in [0, 0, 0, 1, 0, 0, 0, 1, 0] { withUnsafeBytes(of: f) { buffer.append(contentsOf: $0) } }
        for i: UInt16 in [0, 1, 2] { withUnsafeBytes(of: i) { buffer.append(contentsOf: $0) } }
        let json = """
        { "asset": {"version": "2.0"}, "scene": 0, "scenes": [{"nodes": [0]}], "nodes": [{"mesh": 0}],
          "meshes": [{"primitives": [{"attributes": {"POSITION": 0}, "indices": 99},
                                     {"attributes": {"POSITION": 0}, "indices": 1}]}],
          "accessors": [{"bufferView": 0, "componentType": 5126, "count": 3, "type": "VEC3"},
                        {"bufferView": 1, "componentType": 5123, "count": 3, "type": "SCALAR"}],
          "bufferViews": [{"buffer": 0, "byteOffset": 0, "byteLength": 36}, {"buffer": 0, "byteOffset": 36, "byteLength": 6}],
          "buffers": [{"uri": "data:application/octet-stream;base64,\(buffer.base64EncodedString())", "byteLength": \(buffer.count)}] }
        """
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("ollin-missing-\(UUID().uuidString).gltf")
        try json.write(to: url, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: url) }
        let mesh = try Mesh(contentsOf: url)
        #expect(mesh.indices == [3, 4, 5])
    }

    // MARK: - What a printer is told

    @Test func aCapWithCornersInALineStillAgrees() {
        var refused: [Double] = []
        for k in 0..<60 {
            let w = 0.7 + Double(k) / 211, a = 0.4 + Double(k) / 733, b = 0.6 + Double(k) / 877
            let t = [Vector2(0, 0), Vector2(0.2, 0), Vector2(0.2, a), Vector2(w, a),
                     Vector2(w, b), Vector2(0.2, b), Vector2(0.2, 1), Vector2(0, 1)]
            if !Mesh.sweep(t, along: straight).printCheck().isPrintable { refused.append(w) }
        }
        #expect(refused.isEmpty, "\(refused.count) of 60 T sections refused")
    }

    /// A part that stands mirrored in the model is turned the right way out on
    /// its own, whatever the rest of the model says.
    @Test func eachPieceIsJudgedByItself() {
        let big = Mesh.box(size: 2)
        var mirrored = Mesh.box(size: 1)
        mirrored.positions = mirrored.positions.map { Vector3(5 - $0.x, $0.y, $0.z) }
        mirrored.normals = mirrored.normals.map { Vector3(-$0.x, $0.y, $0.z) }
        for part in [mirrored, Mesh(positions: mirrored.positions, indices: mirrored.indices)] {
            var whole = big
            if part.normals.isEmpty { whole.normals = [] }
            let check = Mesh.joined([whole, part]).printCheck()
            #expect(abs(check.volume - 9) < 1e-9)
            #expect(check.isPrintable)
        }
    }

    /// A hollow's inner wall faces into the hollow and stays that way, with
    /// normals to say so or without.
    @Test func aHollowStaysHollow() {
        let outside = Mesh.box(size: 3)
        var inside = Mesh.box(size: 1)
        for t in stride(from: 0, to: inside.indices.count, by: 3) { inside.indices.swapAt(t + 1, t + 2) }
        inside.normals = inside.normals.map { $0 * -1 }
        let shell = Mesh.joined([outside, inside])
        let bare = Mesh(positions: shell.positions, indices: shell.indices)
        for mesh in [shell, bare] {
            let check = mesh.printCheck()
            #expect(abs(check.volume - 26) < 1e-9)
            #expect(check.isPrintable)
        }
    }

    /// One piece wound inward, normals and all, is the one thing a file of
    /// several pieces can still get wrong, and the check says so.
    @Test func anInsideOutPieceBesideASoundOneIsReported() {
        var inward = Mesh.box(size: 1)
        for t in stride(from: 0, to: inward.indices.count, by: 3) { inward.indices.swapAt(t + 1, t + 2) }
        inward.normals = inward.normals.map { $0 * -1 }
        inward.positions = inward.positions.map { $0 + Vector3(5, 0, 0) }
        let check = Mesh.joined([.box(size: 2), inward]).printCheck()
        #expect(check.isInsideOut)
        #expect(!check.isPrintable)
    }

    /// A part joined without normals is given one direction for all of it, which
    /// says nothing about which way it faces, so its volume does.
    @Test func aPartWithNoNormalsIsJudgedByItsVolume() {
        var bare = Mesh.box(size: 1).mapPositions { $0 + Vector3(5, 0, 0) }
        bare.normals = []
        for t in stride(from: 0, to: bare.indices.count, by: 3) { bare.indices.swapAt(t + 1, t + 2) }
        let check = Mesh.joined([.box(size: 2), bare]).printCheck()
        #expect(abs(check.volume - 9) < 1e-9)
        #expect(check.isPrintable)
    }

    /// A shell turned inside out takes its hollow with it, beside a larger part
    /// that is sound.
    @Test func aShellTurnsWithItsHollow() {
        func box(_ size: Double, inward: Bool, at x: Double = 0) -> Mesh {
            var mesh = Mesh.box(size: size).mapPositions { $0 + Vector3(x, 0, 0) }
            mesh.normals = []
            if inward { for t in stride(from: 0, to: mesh.indices.count, by: 3) { mesh.indices.swapAt(t + 1, t + 2) } }
            return mesh
        }
        let check = Mesh.joined([box(3, inward: true), box(1, inward: false), box(4, inward: false, at: 9)]).printCheck()
        #expect(abs(check.volume - 90) < 1e-9)
        #expect(check.isPrintable)
    }

    /// A solid that reaches out of another is not a hollow in it, whichever of
    /// its corners is asked first.
    @Test func aSolidStandingAcrossAnotherIsNoHollow() {
        for x in [1.25, -1.25] {
            var small = Mesh.box(size: 1).mapPositions { $0 + Vector3(x, 0, 0) }
            for t in stride(from: 0, to: small.indices.count, by: 3) { small.indices.swapAt(t + 1, t + 2) }
            var both = Mesh.joined([.box(size: 2), small])
            both.normals = []
            let check = both.printCheck()
            #expect(abs(check.volume - 9) < 1e-9)
            #expect(check.isPrintable)
        }
    }

    @Test func aSolidWithACornerThatIsNotANumberIsNotPrintable() {
        for bad in [Vector3(.nan, 0, 0), Vector3(.infinity, 0, 0)] {
            var mesh = Mesh(positions: [.zero, .unitX, .unitY, .unitZ], indices: [0, 2, 1, 0, 1, 3, 1, 2, 3, 2, 0, 3])
            #expect(mesh.printCheck().isPrintable)
            mesh.positions[3] = bad
            let check = mesh.printCheck()
            #expect(!check.isPrintable)
            #expect(check.volume.isFinite && check.size.x.isFinite)
            #expect(check.degenerateTriangleCount == 3)
        }
    }

    @Test func aStrayVertexFarAwaySetsNoSize() {
        var mesh = Mesh.box(size: 1)
        mesh.positions.append(Vector3(1e9, 0, 0))
        mesh.normals.append(.unitX)
        let check = mesh.printCheck()
        #expect(check.isPrintable)
        #expect((check.size - Vector3(1, 1, 1)).length < 1e-12)
        #expect(check.vertexCount == 8)
    }

    @Test func anOpenSurfaceWithNoNormalsIsWrittenAsItWasMade() throws {
        for z in [-1.0, 1.0] {
            let sheet = Mesh(positions: [Vector3(0, 0, z), Vector3(1, 0, z), Vector3(0, 1, z)], indices: [0, 1, 2])
            let written = try #require(FabricationMesh(sheet, upAxis: .y))
            let corners = written.indices.map { written.positions[Int($0)] }
            #expect((corners[1] - corners[0]).cross(corners[2] - corners[0]).z > 0, "at z \(z)")
        }
    }

    @Test func twoFacesBackToBackAreNoSolid() {
        let sheet = pair
        var back = pair
        back.indices = [1, 0, 3, 1, 3, 2]
        back.normals = back.normals.map { $0 * -1 }
        let check = Mesh.joined([sheet, back]).printCheck()
        #expect(check.isClosed)
        #expect(!check.isPrintable)
        #expect(check.problems.contains { $0.contains("no space") })
    }

    /// A face with three corners in a line has no area, and it cannot only be
    /// dropped, since the two faces beside it meet through it. The surface is
    /// joined up across it instead.
    @Test func aFaceWithItsCornersInALineIsTakenOut() {
        // A box whose top front edge has a point halfway that the top face
        // meets through a sliver.
        let p = [Vector3(0, 0, 0), Vector3(2, 0, 0), Vector3(2, 1, 0), Vector3(0, 1, 0),
                 Vector3(0, 0, 1), Vector3(2, 0, 1), Vector3(2, 1, 1), Vector3(0, 1, 1), Vector3(1, 1, 1)]
        let mesh = Mesh(positions: p, indices: [0, 2, 1, 0, 3, 2,           // back
                                                4, 5, 6, 4, 6, 8, 4, 8, 7,  // front, through the halfway point
                                                3, 7, 6, 3, 6, 2,           // top, straight from 7 to 6
                                                7, 8, 6,                    // the sliver between them
                                                0, 1, 5, 0, 5, 4, 1, 2, 6, 1, 6, 5, 0, 4, 7, 0, 7, 3])
        let check = mesh.printCheck()
        #expect(check.isPrintable)
        #expect(abs(check.volume - 2) < 1e-12)
        #expect(check.degenerateTriangleCount == 1)
        let written = FabricationMesh(mesh, upAxis: .y)!
        for t in stride(from: 0, to: written.indices.count, by: 3) {
            let c = (0..<3).map { written.positions[Int(written.indices[t + $0])] }
            #expect((c[1] - c[0]).cross(c[2] - c[0]).length > 1e-6)
        }
    }

    /// A face that is only very thin is a face: taking it out would lay an edge
    /// the surface has already.
    @Test func aThinFaceIsKept() {
        let thin = Mesh(positions: [.zero, Vector3(0.5, 5e-10, 0), .unitX, .unitZ],
                        indices: [0, 1, 2, 0, 2, 3, 0, 3, 1, 1, 3, 2])
        let written = FabricationMesh(thin, upAxis: .y)
        #expect(written?.triangleCount == 4)
        #expect(written?.faultCount == 0)
        #expect(thin.printCheck().isPrintable)
    }

    /// Where the edge a cut would lay is there already, the face of no area
    /// stays, and the check says so rather than passing it.
    @Test func aFaceOfNoAreaThatCannotBeTakenOutIsReported() {
        let mesh = Mesh(positions: [.zero, .unitX, Vector3(2, 0, 0), .unitY, .unitZ],
                        indices: [0, 2, 1, 0, 3, 2, 1, 2, 3, 0, 4, 3, 3, 4, 1, 1, 4, 0])
        let check = mesh.printCheck()
        #expect(check.isClosed)
        #expect(!check.isPrintable)
        #expect(check.problems.contains { $0.contains("no area") })
        #expect(check.degenerateTriangleCount == 0)
    }

    /// The same edge cut at `n` places on each side, every one of them at a
    /// place the other side does not have.
    private func opposedRuns(_ n: Int) -> Mesh {
        let far = UInt32(n * 2 + 1), one = far + 1, other = far + 2, half = UInt32(n)
        var indices: [UInt32] = [other, one, 0, one, other, far, half + 1, 0, one, half, far, other]
        for k in half + 1..<far { indices += [0, k, k + 1, k + 1, k, one] }
        for k in 1...half { indices += [far, k, k - 1, k - 1, k, other] }
        return Mesh(positions: (0...far).map { Vector3(Double($0), 0, 0) } + [.unitY, .unitZ], indices: indices)
    }

    /// Runs that cross each other corner by corner are taken out whole up to a
    /// length nothing real passes, and past it the work ends and what is left is
    /// reported.
    @Test func longRunsAlongOneEdgeEnd() {
        for n in [5, 100] {
            let check = opposedRuns(n).printCheck()
            #expect(check.isPrintable, "\(n)")
            #expect(check.degenerateTriangleCount == n * 2)
            #expect(abs(check.volume - Double(n * 2 + 1) / 6) < 1e-9)
        }
        let check = opposedRuns(1500).printCheck()
        #expect(check.isClosed)
        #expect(!check.isPrintable)
        #expect(check.problems.contains { $0.contains("no area") })
    }

    /// The rim's face of no area hides nothing about the piece it lies on.
    @Test func aPieceIsTurnedOnceItsFlatFacesAreGone() {
        // An inward tetrahedron with a face of no area standing on one edge.
        let mesh = Mesh(positions: [.zero, .unitX, .unitY, .unitZ, Vector3(0.5, 0, 0)],
                        indices: [0, 1, 2, 0, 3, 1, 1, 3, 2, 2, 3, 0, 0, 1, 4])
        let check = mesh.printCheck()
        #expect(check.isPrintable)
        #expect(check.degenerateTriangleCount == 1)
        #expect(abs(check.volume - 1.0 / 6) < 1e-12)
    }

    @Test func aFaceOnOnePointFarAwaySetsNoSize() {
        var mesh = Mesh.box(size: 1)
        mesh.positions.append(Vector3(1e9, 0, 0))
        mesh.normals.append(.unitX)
        mesh.indices += [24, 24, 24]
        let check = mesh.printCheck()
        #expect(check.isPrintable)
        #expect(check.vertexCount == 8)
    }

    @Test func aSolidPastWhatAFileHoldsIsNotPrintable() {
        for size in [1e40, 1e103] {
            let check = Mesh.box(size: size).printCheck()
            #expect(!check.isPrintable, "\(size)")
            #expect(check.problems.contains { $0.contains("larger") })
        }
        #expect(Mesh.box(size: 1e30).printCheck().isPrintable)
    }

    /// Every corner of a small piece is asked, not only the outermost six.
    @Test func aPieceWhoseInnerCornerReachesOutIsNoHollow() {
        func tetrahedron(_ p: [Vector3], inward: Bool) -> Mesh {
            let faces: [UInt32] = [0, 2, 1, 0, 1, 3, 1, 2, 3, 2, 0, 3]
            let volume = (p[1] - p[0]).cross(p[2] - p[0]).dot(p[3] - p[0])
            var mesh = Mesh(positions: p, indices: faces)
            if (volume > 0) == inward { for t in stride(from: 0, to: 12, by: 3) { mesh.indices.swapAt(t + 1, t + 2) } }
            return mesh
        }
        let outer = tetrahedron([.zero, Vector3(6, 0, 0), Vector3(0, 6, 0), Vector3(0, 0, 6)], inward: false)
        let across = tetrahedron([Vector3(3, 1, 1), Vector3(1, 3, 1), Vector3(1, 1, 3), Vector3(2.5, 2.5, 2.5)], inward: true)
        var both = Mesh.joined([outer, across])
        both.normals = []
        #expect(abs(both.printCheck().volume - 113.0 / 3) < 1e-9)
    }

    /// One straight edge cut at ten places on one side and not on the other,
    /// the faces of no area between laid in the worst order.
    @Test func aRunOfFacesAlongOneEdgeIsTakenOutWhole() throws {
        let points = (0...11).map { Vector3(Double($0), 0, 0) } + [.unitY, .unitZ]
        let mesh = Mesh(positions: points, indices: [
            0, 10, 11, 0, 9, 10, 0, 8, 9, 0, 7, 8, 0, 6, 7,
            11, 1, 0, 11, 2, 1, 11, 3, 2, 11, 4, 3, 11, 5, 4,
            13, 12, 0, 12, 13, 11, 6, 0, 12, 7, 6, 12, 8, 7, 12,
            9, 8, 12, 10, 9, 12, 11, 10, 12, 5, 11, 13, 4, 5, 13,
            3, 4, 13, 2, 3, 13, 1, 2, 13, 0, 1, 13])
        let check = mesh.printCheck()
        #expect(check.isPrintable)
        #expect(check.degenerateTriangleCount == 10)
        #expect(abs(check.volume - 11.0 / 6) < 1e-12)
        let written = try #require(FabricationMesh(mesh, upAxis: .y))
        for t in stride(from: 0, to: written.indices.count, by: 3) {
            let c = (0..<3).map { written.positions[Int(written.indices[t + $0])] }
            #expect((c[1] - c[0]).cross(c[2] - c[0]).length > 0)
        }
    }

    /// A dust of thousands of separate solids is looked up, not compared pair
    /// by pair.
    ///
    /// Counted as this thread's own CPU time, never the wall clock: beside a
    /// full parallel run the same check read thirty-one seconds of wall time on
    /// a machine where its work is a fraction of one.
    @Test func thousandsOfPiecesAreCheckedQuickly() {
        let grain = Mesh.tetrahedron(radius: 0.4)
        let grains = (0..<8000).map { i -> Mesh in
            let place = Vector3(Double(i % 20), Double(i / 20 % 20), Double(i / 400))
            return grain.mapPositions { $0 + place }
        }
        let dust = Mesh.joined(grains)
        let start = threadCPUSeconds()
        let check = dust.printCheck()
        let spent = threadCPUSeconds() - start
        #expect(check.isPrintable)
        #expect(abs(check.volume - 8000 * grain.volume) < 1e-6)
        // Measured in a debug build: 0.84 s as it is, and 22 s with every pair
        // of boxes compared.
        #expect(spent < 5, "the check of 8,000 pieces cost \(spent) s of CPU")
    }

    // MARK: - Closed or open

    @Test func aMeshKnowsWhetherItIsClosed() {
        let sheet = Mesh.plane(width: 1, depth: 1)
        #expect(sheet.normalized(scale: 3).isClosed == false)
        #expect(sheet.subdivided(levels: 1).isClosed == false)
        #expect(Mesh.joined([sheet, .sphere()]).isClosed == false)
        #expect(Mesh.joined([.sphere(), .box(size: 1)]).isClosed == true)
        #expect(Mesh.cylinder(caps: false).isClosed == false)
        #expect(Mesh.cylinder().isClosed == true)
        #expect(Mesh.superellipsoid().isClosed == true)
        #expect(Mesh.supershape().isClosed == true)
        #expect(Mesh.klein().isClosed == false)      // it has no inside to hide
        #expect(Mesh.lathe([Vector2(0.5, -1), Vector2(0.5, 1)]).isClosed == false)
        #expect(Mesh.lathe([Vector2(0, -1), Vector2(0.5, 0), Vector2(0, 1)]).isClosed == true)
        #expect(Mesh.extrude(Profile.star()).isClosed == true)
        // How far up the axis a profile stands says nothing of its ends.
        #expect(Mesh.lathe([Vector2(1, 2e9), Vector2(1, 2e9 + 5)]).isClosed == false)
        #expect(Heightfield(columns: 4, rows: 4).mesh().isClosed == false)
        let field = MeshField()
        field.place(.sphere(), at: [MeshInstance()])
        field.place(sheet, at: [MeshInstance()])
        field.place(.sphere(), at: [MeshInstance()])
        #expect((0..<3).map(field.isClosed) == [true, false, true])
    }

    // MARK: - Counts past what anything can hold

    @Test func aCountPastAnyMachineIsHeld() {
        #expect(Profile.star(points: .max).count <= 1 << 22)
        #expect(Profile.polygon(sides: .max).count <= 1 << 22)
        #expect(Profile.ellipse(segments: .max).count <= 1 << 22)
        let wide = [Vector3.zero, .unitX, Vector3(1, 1, 0)], flat = [.zero, .unitX, Vector3(1, 1e-7, 0), Vector3(0, 1e-7, 0)]
        for (anchors, closed) in [(wide, false), (wide, true), (flat, true)] {
            #expect(Curve3D(curveThrough: anchors, closed: closed, segments: .max).points.count <= Curve3D.mostPoints)
        }
        // Gaps of two sizes share the limit between them, and a path that fits
        // under it is not cut short.
        var x = 0.0
        let uneven = (0..<400_001).map { i in defer { x += i % 2 == 0 ? 1 : 4 }; return Vector3(x, 0, 0) }
        let shared = Curve3D.threaded(through: uneven, closed: false, spline: .catmullRom, segments: 4).count
        #expect(shared <= Curve3D.mostPoints && shared > Curve3D.mostPoints / 2)
        let even = (0..<400_000).map { Vector3(Double($0), 0, 0) }
        #expect(Curve3D.threaded(through: even, closed: false, spline: .catmullRom, segments: 2).count == 799_999)
    }

    /// A grid asked for past the limit keeps its proportions, and one laid
    /// several times over is held by all of them.
    @Test func aGridIsHeldInProportion() {
        let (a, b) = Mesh.held(10_000_000, atLeast: 3, by: 5_000_000, atLeast: 2, of: "a test grid")
        #expect((a + 1) * (b + 1) <= Mesh.mostVertices)
        #expect((a + 1) * (b + 1) > Mesh.mostVertices * 9 / 10)
        #expect(abs(Double(a) / Double(b) - 2) < 0.01)
        for (x, y) in [(Int.max, Int.max), (.max, 1), (1, .max), (.min, .max)] {
            for copies in [1, 2, 6] {
                let (a, b) = Mesh.held(x, atLeast: 3, by: y, atLeast: 1, copies: copies, of: "a test grid")
                #expect(a >= 3 && b >= 1 && copies * (a + 1) * (b + 1) <= Mesh.mostVertices)
            }
        }
    }

    @Test func aPathRespacedVeryFinelyStops() {
        let path = Curve3D([.zero, Vector3(1, 0, 0), Vector3(1, 1, 0)])
        let fine = path.resampled(spacing: 1e-300)
        #expect(fine.points.count <= Curve3D.mostPoints)
        #expect(fine.points.last == Vector3(1, 1, 0))
        let steps = zip(fine.points, fine.points.dropFirst()).map { ($1 - $0).length }
        #expect(abs((steps.max() ?? 0) - 2.0 / Double(Curve3D.mostPoints - 1)) < 1e-12)
    }

    @Test func aPathRespacedPastItsLengthKeepsItsEnds() {
        let path = Curve3D([.zero, Vector3(1, 0, 0), Vector3(1, 1, 0)])
        for spacing in [3.0, 1e6, 1e10, 1e300] {
            #expect(path.resampled(spacing: spacing).points == [.zero, Vector3(1, 1, 0)], "spacing \(spacing)")
        }
        // An end beside the start is still the end.
        let back = Curve3D([.zero, .unitX, Vector3(0, 1e-10, 0)])
        #expect(back.resampled(spacing: 3).points == [.zero, Vector3(0, 1e-10, 0)])
    }

    @Test func positionsThatAreNotNumbersAreNoVertexToMerge() {
        var mesh = Mesh.box(size: 1)
        mesh.positions[0] = Vector3(.nan, 0, 0)
        mesh.positions[5] = Vector3(.infinity, 0, 0)
        mesh.positions[9] = Vector3(1e300, 1e300, 0)
        #expect(mesh.welded().remap.count == mesh.positions.count)
        #expect(!mesh.subdivided(levels: 1).isEmpty)
        _ = mesh.printCheck()
    }

    /// A thing a long way off merges the vertices it did at home, and no others.
    @Test func aWeldIsMeasuredFromTheMeshItself() {
        let slim = Mesh.box(width: 1, height: 0.004, depth: 1)
        #expect(slim.welded().count == 8)
        let far = slim.mapPositions { $0 + Vector3(1e12, 0, 0) }
        #expect(far.welded().count == 8)
        #expect(far.subdivided(levels: 1).triangleCount == slim.subdivided(levels: 1).triangleCount)
        // Vertices on an even grid never fall between two cells.
        for segments in [64, 128, 256] {
            let grid = Mesh.plane(width: 1, depth: 1, segments: segments)
            var doubled = Mesh.joined([grid, grid])
            for i in grid.positions.count..<doubled.positions.count {
                let p = doubled.positions[i]
                doubled.positions[i] = Vector3(p.x.nextUp, p.y, p.z.nextDown)
            }
            #expect(doubled.welded().count == grid.positions.count, "\(segments)")
        }
    }

    @Test func aDrawingOfSomethingFarAwayIsStillDrawn() {
        let box = Mesh.box(size: 1)
        let near = FeatureEdgeTopology.search(box)
        let far = FeatureEdgeTopology.search(box.mapPositions { $0 + Vector3(1e14, 0, 0) })
        #expect(far.edges.count == near.edges.count)
        var broken = box
        broken.positions[0] = Vector3(.nan, .infinity, 1e300)
        _ = FeatureEdgeTopology.search(broken)
    }

    /// A thing so far off the canvas that its place on it passes any whole
    /// number is worked out like any other.
    @Test func aDrawingFarOffTheCanvasIsWorkedOut() {
        let camera = Camera3D(eye: Vector3(0, 0, 5), target: .zero, projection: .orthographic(height: 1))
        let triangle = Mesh(positions: [.zero, .unitX, .unitY], indices: [0, 1, 2])
        for x in [1e6, 1e15, 1e30, 1e300] {
            for mesh in [triangle.mapPositions({ $0 + Vector3(x, 0, 0) }), triangle.mapPositions({ $0 * x })] {
                _ = LineDrawing(of: [mesh], camera: camera, size: Vector2(1000, 1000))
            }
        }
    }

    /// A solid none of whose triangles can be read is no solid, and a vertex no
    /// triangle names is no part of one.
    @Test func aCutterWithNothingToReadCutsNothing() {
        let box = Mesh.box(size: 1), nothing = Mesh(positions: [.zero], indices: [0, 1, 2])
        #expect(nothing.intersection(box).isEmpty && box.intersection(nothing).isEmpty)
        #expect(nothing.subtracting(box).isEmpty)
        #expect(box.subtracting(nothing).triangleCount == 12)
        #expect(nothing.union(box).triangleCount == 12 && box.union(nothing).triangleCount == 12)
        var stray = box
        stray.positions.append(Vector3(1e12, 0, 0))
        stray.normals.append(.unitX)
        let cutter = Mesh.box(size: 0.5).mapPositions { $0 + Vector3(0.5, 0, 0) }
        #expect(abs(stray.subtracting(cutter).printCheck().volume - 0.9375) < 1e-9)
    }

    @Test func aHeightReadFarOffTheMapTakesItsEdge() throws {
        let map = try Image(width: 2, height: 2, straightRGBA: [0, 0, 0, 255, 255, 255, 255, 255,
                                                                0, 0, 0, 255, 255, 255, 255, 255])
        var sheet = Mesh.plane(width: 1, depth: 1)
        sheet.uvs = [Vector2(1e300, 0), Vector2(.nan, 0), Vector2(-1e300, 0), Vector2(0.5, .infinity)]
        let moved = sheet.displaced(by: map, scale: 1)
        #expect(abs(moved.positions[0].y) < 1e-9)
        #expect(abs(moved.positions[2].y + 1) < 1e-9)
        #expect(moved.positions.allSatisfy { $0.y.isFinite })
    }

    // MARK: - How far a placement stretches

    /// The bound a copy is culled by holds the copy under a lean as well.
    @Test func theStretchOfAMatrixIsNeverUnderstated() {
        let lean = Drawer.scaling3(2, 1, 1) * Drawer.rotation3(.pi / 4, axis: SIMD3(0, 0, 1))
        #expect(lean.largestStretch >= 2 - 1e-5)
        var random = SplitMix64(seed: 5)
        for _ in 0..<200 {
            func n() -> Float { Float.random(in: -2...2, using: &random) }
            let m = simd_float4x4(SIMD4(n(), n(), n(), 0), SIMD4(n(), n(), n(), 0), SIMD4(n(), n(), n(), 0),
                                  SIMD4(0, 0, 0, 1))
            for _ in 0..<40 {
                let d = simd_normalize(SIMD3<Float>(n(), n(), n() + 0.001))
                let moved = m * SIMD4(d, 0)
                #expect(simd_length(moved) <= m.largestStretch * 1.00001)
            }
        }
        // A placement as a sketch writes it keeps the exact stretch it had.
        let plain = MeshInstance(position: .unitX, rotation: .aboutY(0.7), scale: Vector3(1, 3, 2)).matrix
        #expect(abs(plain.largestStretch - 3) < 1e-5)
    }
}
