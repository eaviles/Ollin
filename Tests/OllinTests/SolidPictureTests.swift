import Foundation
import Testing
@testable import Ollin

/// Where a picture sits on each built-in solid: whole, the right way round, and
/// at the place the reference says. GPU-free, read off the vertices. The ball,
/// the plane, and the meshes swept along a path have theirs read in
/// `MeshPictureDirectionTests`, whose `readingShare` this borrows.
@MainActor
struct SolidPictureTests {

    // MARK: - Every solid carries one

    private static let knotted = Curve3D(curveThrough: [Vector3(0, 0, 0), Vector3(1, 0.5, 0), Vector3(2, 0, 1)])
    private static let hexagon = (0..<6).map { k -> Vector3 in
        let a = Double(k) / 6 * 2 * .pi
        return Vector3(cos(a), 0, sin(a))
    }
    private static let goblet = [Vector2(0, -1), Vector2(0.6, -1), Vector2(0.1, -0.8), Vector2(0.1, 0),
                                 Vector2(0.7, 0.4), Vector2(0.6, 1)]

    private static let solids: [(name: String, mesh: Mesh)] = [
        ("box", .box(width: 2, height: 1, depth: 3)),
        ("rounded box", .roundedBox(width: 2, height: 1, depth: 3, radius: 0.2)),
        ("rounded box, all rounding", .roundedBox(size: 1, radius: 0.5)),
        ("rounded box, square edges", .roundedBox(size: 1, radius: 0, segments: 3)),
        ("cylinder", .cylinder()),
        ("cylinder, 7 sides", .cylinder(segments: 7)),
        ("pipe", .cylinder(caps: false)),
        ("cone", .cone()),
        ("cone, pointing down", .cone(height: -1, segments: 9)),
        ("frustum", .frustum(topRadius: 0.2, bottomRadius: 0.5, height: 1)),
        ("frustum, pointing down", .frustum(topRadius: 0.2, bottomRadius: 0.5, height: -1)),
        ("torus", .torus()),
        ("torus, odd counts", .torus(segments: 11, sides: 7)),
        ("torus, no hole", .torus(radius: 0.2, tube: 0.5)),
        ("capsule", .capsule()),
        ("pyramid", .pyramid(width: 2, depth: 1, height: 1)),
        ("pyramid, pointing down", .pyramid(height: -1)),
        ("tetrahedron", .tetrahedron()),
        ("octahedron", .octahedron()),
        ("dodecahedron", .dodecahedron()),
        ("icosahedron", .icosahedron()),
        ("helix", .helix()),
        ("torus knot", .torusKnot()),
        ("tube", .tube(along: knotted.points, radius: 0.1)),
        ("tube, closed", .tube(along: hexagon, radius: 0.1, closed: true)),
        ("tube, round a closed loop", .tube(along: Curve3D(curveThrough: hexagon, closed: true).points,
                                            radius: 0.1, closed: true)),
        ("lathe, listed up", .lathe(goblet)),
        ("lathe, listed down", .lathe(goblet.reversed())),
        ("lathe, a ring", .lathe(Profile.ellipse(radiusX: 0.2, radiusY: 0.2, segments: 12).map { $0 + Vector2(1, 0) }
                + [Vector2(1.2, 0)])),
        ("extrusion", .extrude(Profile.star())),
        ("extrusion with a hole", .extrude(Shape(outer: Profile.rectangle(width: 2, height: 1),
                                                 holes: [Profile.ellipse(radiusX: 0.3, radiusY: 0.2)]))),
        ("type", .text("Og")),
        ("Möbius band", .mobius()),
        ("Klein bottle", .klein()),
        ("superellipsoid", .superellipsoid()),
        ("superellipsoid, odd counts", .superellipsoid(segments: 13, rings: 7)),
        ("supershape", .supershape()),
    ]

    @Test func everySolidCarriesAPictureTheRightWayRound() {
        for (name, mesh) in Self.solids {
            #expect(mesh.uvs.count == mesh.positions.count, "\(name) has \(mesh.uvs.count) uvs")
            let outside = mesh.uvs.filter { !($0.x > -1e-9 && $0.x < 1 + 1e-9 && $0.y > -1e-9 && $0.y < 1 + 1e-9) }
            #expect(outside.isEmpty, "\(name): \(outside.prefix(3)) are off the picture")
            let share = MeshPictureDirectionTests.readingShare(mesh)
            #expect(share > 0.999, "\(name) reads the right way round on \(share) of its area")
        }
        #expect(Mesh.icosphere().uvs.isEmpty)
    }

    /// No triangle runs the picture backwards across a join: the two ends of a
    /// wrap are two columns, so no triangle spans more of the picture than a few
    /// steps of it.
    @Test func noTriangleSpansTheJoin() {
        for (name, mesh) in Self.solids where ["cylinder", "cone", "frustum", "torus", "capsule", "helix", "torus knot",
                                               "tube, round a closed loop", "lathe, listed up", "Klein bottle",
                                               "superellipsoid", "supershape"].contains(name) {
            var widest = 0.0
            for t in stride(from: 0, to: mesh.indices.count, by: 3) {
                let v = (0..<3).map { Int(mesh.indices[t + $0]) }
                // A cap shows the picture whole, over a fan from its center.
                let flat = v.allSatisfy { (mesh.normals[$0] - mesh.normals[v[0]]).length < 1e-9 }
                if flat { continue }
                for a in v { for b in v { widest = max(widest, abs(mesh.uvs[a].x - mesh.uvs[b].x)) } }
            }
            #expect(widest > 0 && widest < 0.2, "\(name): a triangle spans \(widest) of the picture's width")
        }
    }

    // MARK: - Solids turned about y

    /// The wall of a turned solid shows the picture a ball shows there: its
    /// middle on the front, +x on its right, its side edges at the back.
    @Test func aTurnedSolidHasThePicturesMiddleOnItsFront() {
        func turned(_ segments: Int) -> [(name: String, mesh: Mesh)] {
            [("cylinder", .cylinder(segments: segments, caps: false)),
             ("cone", .cone(segments: segments)), ("cone down", .cone(height: -1, segments: segments)),
             ("frustum", .frustum(topRadius: 0.2, bottomRadius: 0.5, height: 1, segments: segments)),
             ("frustum down", .frustum(topRadius: 0.2, bottomRadius: 0.5, height: -1, segments: segments)),
             ("capsule", .capsule(segments: segments)),
             ("torus", .torus(segments: segments)),
             ("lathe", .lathe(Self.goblet, segments: segments)),
             ("superellipsoid", .superellipsoid(e1: 1, e2: 1, segments: segments))]
        }
        for segments in [3, 5, 6, 7, 8, 32, 48] {
            for (name, mesh) in turned(segments) {
                var worst = 0.0, read = 0
                for (k, p) in mesh.positions.enumerated() {
                    // A vertex on the axis stands at every angle at once, and a
                    // flat cap shows the picture whole.
                    guard Vector2(p.x, p.z).length > 1e-6, abs(mesh.normals[k].y) < 0.999 else { continue }
                    // From the back by +x and the front, against u.
                    let round = atan2(p.x, -p.z) / (2 * .pi)
                    let apart = (1 - mesh.uvs[k].x) - round
                    worst = max(worst, abs(apart - apart.rounded()))
                    read += 1
                }
                #expect(read > segments, "\(name) of \(segments) was not read")
                let allowed = segments % 4 == 0 ? 1e-9 : 0.5 / Double(segments) + 1e-9
                #expect(worst <= allowed, "\(name) of \(segments): the picture stands \(worst) of a turn off")
            }
        }
    }

    /// The top of the picture is at the top of the solid, whichever way up it was
    /// built, and it runs down by the distance walked over the surface.
    @Test func thePictureRunsDownTheWallByTheDistanceWalked() {
        for mesh in [Mesh.cylinder(height: 3, caps: false), .cone(height: 3), .cone(height: -3),
                     .frustum(topRadius: 0.1, bottomRadius: 0.4, height: 3),
                     .frustum(topRadius: 0.1, bottomRadius: 0.4, height: -3)] {
            for (k, p) in mesh.positions.enumerated() where abs(mesh.normals[k].y) < 0.999 {
                #expect(abs(mesh.uvs[k].y - (0.5 - p.y / 3)) < 1e-12)
            }
        }
        // A capsule: a quarter circle, the straight part, a quarter circle.
        let radius = 0.5, height = 2.0, overall = Double.pi * radius + height
        let capsule = Mesh.capsule(radius: radius, height: height)
        for (p, uv) in zip(capsule.positions, capsule.uvs) {
            let over = max(min(p.y, height / 2), -height / 2)
            let lean = asin(max(min((p.y - over) / radius, 1), -1))
            #expect(abs(uv.y - (overall / 2 - over - lean * radius) / overall) < 1e-7)
        }
        // A profile: each point's own share of the profile's length, from the top
        // of the outside, listed either way.
        var walked = [0.0]
        for j in 1..<Self.goblet.count { walked.append(walked[j - 1] + (Self.goblet[j] - Self.goblet[j - 1]).length) }
        for profile in [Self.goblet, Self.goblet.reversed()] {
            let mesh = Mesh.lathe(profile)
            for (p, uv) in zip(mesh.positions, mesh.uvs) {
                let at = Self.goblet.firstIndex {
                    abs($0.y - p.y) < 1e-9 && abs($0.x - Vector2(p.x, p.z).length) < 1e-9
                }
                guard let at else { Issue.record("no profile point at \(p)"); continue }
                #expect(abs(uv.y - (1 - walked[at] / walked[walked.count - 1])) < 1e-9)
            }
        }
    }

    /// The picture's middle lies along the ring's outer side, its top half above.
    @Test func aTorusHasThePicturesMiddleOnItsOuterSide() {
        for (radius, tube) in [(0.5, 0.2), (0.2, 0.5)] {
            let mesh = Mesh.torus(radius: radius, tube: tube, segments: 16, sides: 24)
            var outer = 0
            for (p, uv) in zip(mesh.positions, mesh.uvs) {
                let out = Vector2(p.x, p.z).length
                if out > radius + tube - 1e-9 { #expect(abs(uv.y - 0.5) < 1e-9); outer += 1 }
                if uv.y > 1e-9, uv.y < 0.5 - 1e-9 { #expect(p.y > -1e-9) }
                if uv.y < 1 - 1e-9, uv.y > 0.5 + 1e-9 { #expect(p.y < 1e-9) }
            }
            #expect(outer == 17)
        }
    }

    /// The columns stand where the solid's count puts them, not where the picture
    /// does, and the faces are listed from +x: a see-through solid blends its
    /// faces in that order.
    @Test func thePictureDoesNotTurnTheSolid() {
        for segments in [3, 5, 6, 8] {
            for (mesh, per) in [(Mesh.cylinder(segments: segments), 6), (.cone(segments: segments), 3),
                                (.frustum(topRadius: 0.2, bottomRadius: 0.5, height: 1, segments: segments), 6)] {
                let wall = mesh.indices.prefix(segments * per).map { mesh.positions[Int($0)] }
                for face in 0..<segments {
                    let angles = wall[(face * per)..<((face + 1) * per)].filter { Vector2($0.x, $0.z).length > 1e-9 }
                        .map { p -> Double in
                            let a = atan2(p.z, p.x) / (2 * .pi) * Double(segments) - Double(face)
                            return a - (a / Double(segments)).rounded(.down) * Double(segments)
                        }
                    for a in angles {
                        let off = min(abs(a), abs(a - 1), abs(a - Double(segments)))
                        #expect(off < 1e-9, "face \(face) of \(segments) has a corner \(a) sides along")
                    }
                }
            }
        }
    }

    // MARK: - Boxes

    /// Each face's own right and up as a viewer in front of it sees them: upright
    /// on the sides, the top's upper edge at the back, the bottom's at the front.
    private static let faces: [(out: Vector3, right: Vector3, up: Vector3)] = [
        (.unitZ, .unitX, .unitY), (-.unitZ, -.unitX, .unitY), (.unitX, -.unitZ, .unitY),
        (-.unitX, .unitZ, .unitY), (.unitY, .unitX, -.unitZ), (-.unitY, .unitX, .unitZ),
    ]

    @Test func aBoxShowsThePictureWholeOnEachFace() {
        let size = Vector3(2, 1, 3)
        let box = Mesh.box(width: size.x, height: size.y, depth: size.z)
        #expect(box.positions.count == 24)
        for (p, n, uv) in zip3(box) {
            guard let face = Self.faces.first(where: { $0.out.dot(n) > 0.999 }) else { Issue.record("\(n)"); continue }
            let wide = abs(size.dot(face.right)), tall = abs(size.dot(face.up))
            let expected = Vector2(0.5 + p.dot(face.right) / wide, 0.5 - p.dot(face.up) / tall)
            #expect((uv - expected).length < 1e-12, "at \(p) facing \(n): \(uv), not \(expected)")
        }
    }

    /// A rounded box shows it the same way up, and over each edge by the distance
    /// walked: the flat, then a quarter circle shared with the next face.
    @Test func aRoundedBoxMeasuresThePictureOverItsSurface() {
        let half = Vector3(1, 0.6, 1.5), radius = 0.25
        let segments = 12, per = (segments + 1) * (segments + 1)
        let mesh = Mesh.roundedBox(width: half.x * 2, height: half.y * 2, depth: half.z * 2, radius: radius, segments: segments)
        #expect(mesh.positions.count == per * 6)
        for f in 0..<6 {
            let place = (f * per)..<((f + 1) * per)
            // The face a patch belongs to is the one its middle vertex looks out of.
            let middle = mesh.normals[place.lowerBound + per / 2]
            guard let face = Self.faces.first(where: { $0.out.dot(middle) > 0.999 }) else { Issue.record("\(middle)"); continue }
            for k in place {
                let p = mesh.positions[k], n = mesh.normals[k]
                func share(_ axis: Vector3) -> Double {
                    let flat = abs(half.dot(axis)) - radius
                    let walked = max(min(p.dot(axis), flat), -flat) + radius * atan2(n.dot(axis), n.dot(face.out))
                    return (walked / (flat + radius * .pi / 4) + 1) / 2
                }
                let expected = Vector2(share(face.right), 1 - share(face.up))
                #expect((mesh.uvs[k] - expected).length < 1e-9, "at \(p): \(mesh.uvs[k]), not \(expected)")
            }
        }
        // With square edges it is the box's own map.
        let square = Mesh.roundedBox(size: 2, radius: 0, segments: 4), box = Mesh.box(size: 2)
        for (p, n, uv) in zip3(box) {
            let match = zip3(square).contains { ($0.0 - p).length + ($0.1 - n).length + ($0.2 - uv).length < 1e-9 }
            #expect(match, "no corner of the square-edged box at \(p) facing \(n) with \(uv)")
        }
    }

    /// The flat ends of a turned solid carry the picture as a box's top and
    /// bottom do, cut to the disk.
    @Test func aFlatEndShowsThePictureAsABoxDoes() {
        let solids: [Mesh] = [.cylinder(radius: 2), .cone(radius: 2), .cone(radius: 2, height: -1),
                              .frustum(topRadius: 2, bottomRadius: 2, height: 1), .frustum(topRadius: 2, bottomRadius: 2, height: -1)]
        for mesh in solids {
            var read = 0
            for (p, n, uv) in zip3(mesh) where abs(n.y) > 0.999 {
                let expected = Vector2(0.5 + p.x / 4, 0.5 + p.z * (n.y > 0 ? 1 : -1) / 4)
                #expect((uv - expected).length < 1e-12)
                read += 1
            }
            #expect(read >= 34)
        }
    }

    /// A faceted solid cuts each face from the middle of the picture, at one
    /// scale both ways and the same on every face.
    @Test func aFacetedSolidShowsThePictureAtOneScale() {
        for mesh in [Mesh.tetrahedron(), .octahedron(), .dodecahedron(), .icosahedron()] {
            var scales: [Double] = []
            for t in stride(from: 0, to: mesh.indices.count, by: 3) {
                let v = (0..<3).map { Int(mesh.indices[t + $0]) }
                for k in 0..<3 {
                    let a = v[k], b = v[(k + 1) % 3]
                    scales.append((mesh.uvs[a] - mesh.uvs[b]).length / (mesh.positions[a] - mesh.positions[b]).length)
                }
                // Up the face is up the picture, unless the face is level.
                let n = mesh.normals[v[0]], up = Vector3.unitY - n * n.y
                guard up.length > 1e-6 else { continue }
                for k in 0..<3 {
                    let a = v[k], b = v[(k + 1) % 3]
                    let climbed = (mesh.positions[b] - mesh.positions[a]).dot(up.normalized)
                    #expect(abs(mesh.uvs[a].y - mesh.uvs[b].y - climbed * scales[0]) < 1e-9)
                }
            }
            #expect(scales.allSatisfy { abs($0 - scales[0]) < 1e-9 })
        }
    }

    // MARK: - Type

    /// The letters show a picture the way letters cut out of it would: one picture
    /// over the whole string, read from the front.
    @Test func aPictureLiesOverTheWholeWord() {
        let letters = Mesh.textGlyphs("Hop", size: 2, depth: 0.3), word = Mesh.text("Hop", size: 2, depth: 0.3)
        #expect(letters.count == 3)
        #expect(word.uvs.count == word.positions.count)
        let low = word.bounds.min, high = word.bounds.max
        for mesh in letters + [word] {
            for (p, n, uv) in zip3(mesh) where abs(n.z) > 0.999 && abs(abs(p.z) - 0.15) < 1e-9 {
                let across = (p.x - low.x) / (high.x - low.x), down = (high.y - p.y) / (high.y - low.y)
                #expect((uv - Vector2(n.z > 0 ? across : 1 - across, down)).length < 1e-6)
            }
            #expect(MeshPictureDirectionTests.readingShare(mesh, facing: .unitZ) > 0.999)
            #expect(MeshPictureDirectionTests.readingShare(mesh, facing: -.unitZ) > 0.999)
        }
    }

    private func zip3(_ mesh: Mesh) -> [(Vector3, Vector3, Vector2)] {
        mesh.positions.indices.map { (mesh.positions[$0], mesh.normals[$0], mesh.uvs[$0]) }
    }
}
