import Foundation
import Testing
@testable import Ollin

/// A place on a mesh by its texture coordinate, and the coordinate under a
/// line of sight: the two directions of one question, held to shapes whose
/// answer is known from their own formula.
@Suite struct MeshSurfacePointsTests {

    /// A sheet in the plane z = 0: x from -1 to 1 and y from 1 down to -1 as
    /// the coordinate runs across and down, cut into a grid.
    private static func sheet(cells: Int = 4) -> Mesh {
        var positions: [Vector3] = [], uvs: [Vector2] = [], indices: [UInt32] = []
        for row in 0...cells {
            for column in 0...cells {
                let u = Double(column) / Double(cells), v = Double(row) / Double(cells)
                positions.append(Vector3(2 * u - 1, 1 - 2 * v, 0))
                uvs.append(Vector2(u, v))
            }
        }
        for row in 0..<cells {
            for column in 0..<cells {
                let a = UInt32(row * (cells + 1) + column), b = a + 1
                let c = a + UInt32(cells + 1), d = c + 1
                indices += [a, c, b, b, c, d]
            }
        }
        return Mesh(positions: positions, indices: indices, uvs: uvs)
    }

    /// A dome: the sheet's grid lifted onto a ball of radius 2 about the
    /// origin, each vertex with the ball's own normal.
    private static func dome(cells: Int = 24) -> Mesh {
        var mesh = sheet(cells: cells)
        mesh.positions = mesh.positions.map { p in
            let onBall = Vector3(p.x, p.y, (4 - p.x * p.x - p.y * p.y).squareRoot())
            return onBall
        }
        mesh.normals = mesh.positions.map { $0.normalized }
        return mesh
    }

    @Test func aCoordinateNamesItsPlaceOnAFlatSheet() throws {
        let sheet = Self.sheet()
        for (u, v) in [(0.5, 0.5), (0.1, 0.9), (0.93, 0.07), (0.25, 0.25), (0, 0), (1, 1)] {
            let patch = try #require(sheet.surface(at: Vector2(u, v)), "(\(u), \(v)) is on the sheet")
            #expect(patch.origin.distance(to: Vector3(2 * u - 1, 1 - 2 * v, 0)) < 1e-12)
            #expect(patch.normal.distance(to: .unitZ) < 1e-12, "it faces the way the sheet does")
            #expect(patch.up.distance(to: .unitY) < 1e-12, "its up is the image's up")
            #expect(patch.right.distance(to: .unitX) < 1e-12, "its right is the image's right")
        }
    }

    @Test func aCoordinateOffTheMeshNamesNothing() {
        let sheet = Self.sheet()
        #expect(sheet.surface(at: Vector2(1.2, 0.5)) == nil)
        #expect(sheet.surface(at: Vector2(0.5, -0.01)) == nil)
        // A mesh with an opening: the cell over the middle left out.
        var holed = Self.sheet(cells: 3)
        holed.indices.removeSubrange(24..<30)       // the fifth cell of nine
        #expect(holed.surface(at: Vector2(0.5, 0.5)) == nil, "nothing covers the opening")
        #expect(holed.surface(at: Vector2(0.1, 0.5)) != nil)
        // And one with no coordinates at all.
        #expect(Mesh(positions: sheet.positions, indices: sheet.indices).surface(at: Vector2(0.5, 0.5)) == nil)
    }

    @Test func onACurvedMeshThePlaceFollowsTheSurfaceAndItsNormalsBlend() throws {
        let dome = Self.dome()
        for (u, v) in [(0.5, 0.5), (0.31, 0.62), (0.77, 0.18), (0.12, 0.44)] {
            let patch = try #require(dome.surface(at: Vector2(u, v)))
            let x = 2 * u - 1, y = 1 - 2 * v
            let onBall = Vector3(x, y, (4 - x * x - y * y).squareRoot())
            // A flat triangle under a ball of radius 2 sags at most a few
            // tenths of a millimeter of a unit at this grid.
            #expect(patch.origin.distance(to: onBall) < 2e-3)
            #expect(patch.normal.distance(to: onBall.normalized) < 2e-3,
                    "the facing is the ball's own, blended across the triangle")
            #expect(abs(patch.up.dot(patch.normal)) < 1e-12 && abs(patch.right.dot(patch.up)) < 1e-12)
            #expect(patch.up.y > 0.8, "up still runs up the image")
            #expect(patch.right.x > 0.8)
        }
    }

    @Test func aMirroredUnwrapStillFacesOutAndKeepsTheImagesUp() throws {
        // The same sheet with its coordinates run right to left.
        var mirrored = Self.sheet()
        mirrored.uvs = mirrored.uvs.map { Vector2(1 - $0.x, $0.y) }
        let patch = try #require(mirrored.surface(at: Vector2(0.25, 0.5)))
        #expect(patch.origin.distance(to: Vector3(0.5, 0, 0)) < 1e-12)
        #expect(patch.normal.distance(to: .unitZ) < 1e-12, "the facing is the mesh's, not the unwrap's")
        #expect(patch.up.distance(to: .unitY) < 1e-12)
    }

    @Test func aLineOfSightFindsTheCoordinateUnderIt() throws {
        let dome = Self.dome()
        for (u, v) in [(0.5, 0.5), (0.31, 0.62), (0.77, 0.18), (0.12, 0.44)] {
            let place = try #require(dome.surface(at: Vector2(u, v))).origin
            // From well in front of the dome, aimed at the place.
            let ray = Ray3(from: Vector3(0.3, -0.2, 6), toward: place)
            let found = try #require(dome.textureCoordinate(along: ray))
            #expect(found.distance(to: Vector2(u, v)) < 1e-9, "(\(u), \(v)) came back as \(found)")
            let distance = try #require(ray.hit(dome))
            #expect(abs(distance - Vector3(0.3, -0.2, 6).distance(to: place)) < 1e-9)
        }
    }

    @Test func aLineOfSightMeetsTheNearestFaceFromEitherSideAndNothingBehindIt() throws {
        let sheet = Self.sheet()
        // Two sheets, one behind the other: the nearer answers.
        var far = sheet
        far.positions = far.positions.map { Vector3($0.x, $0.y, -1) }
        var both = sheet
        both.positions += far.positions
        both.uvs += far.uvs.map { Vector2($0.x * 0.5, $0.y * 0.5) }      // told apart by their coordinates
        both.indices += far.indices.map { $0 + UInt32(sheet.positions.count) }
        let front = Ray3(origin: Vector3(0.2, 0.4, 3), direction: Vector3(0, 0, -1))
        #expect(try #require(front.hit(both)) == 3)
        #expect(try #require(both.textureCoordinate(along: front)).distance(to: Vector2(0.6, 0.3)) < 1e-12)
        // From behind, the far sheet is the near one, met on its back.
        let back = Ray3(origin: Vector3(0.2, 0.4, -5), direction: Vector3(0, 0, 1))
        #expect(try #require(back.hit(both)) == 4)
        #expect(try #require(both.textureCoordinate(along: back)).distance(to: Vector2(0.3, 0.15)) < 1e-12)
        // A ray that points away meets nothing, and so does one that passes beside.
        #expect(Ray3(origin: Vector3(0, 0, 3), direction: .unitZ).hit(both) == nil)
        #expect(Ray3(origin: Vector3(5, 0, 3), direction: Vector3(0, 0, -1)).hit(both) == nil)
        #expect(Ray3(origin: .zero, direction: .zero).hit(both) == nil)
    }
}
