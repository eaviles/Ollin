import Testing
import Foundation
import simd
import Ollin
@testable import OllinPhone

/// Exercises `PhoneFace`'s accessors over staged values (GPU-free, CI-safe): the
/// face-local/world split for the eyes and the look-at point, the gaze directions,
/// and the texture coordinates riding the mesh. The numbers are chosen so each
/// expectation has one hand-checkable answer.
@Suite(.timeLimit(.minutes(1))) struct PhoneFaceTests {

    /// 90° about +y as a quaternion `(x, y, z, w)`: face-local +z lands on world +x.
    private var quarterTurnY: SIMD4<Float> {
        simd_quatf(angle: .pi / 2, axis: SIMD3<Float>(0, 1, 0)).vector
    }

    /// A face standing at (1, 2, -3), turned a quarter turn about y, its left eye
    /// 3 cm out along face-local +x and its gaze converging half a meter ahead.
    private var turnedFace: PhoneFace {
        PhoneFace(headOrientation: quarterTurnY,
                  headPosition: Vector3(1, 2, -3),
                  leftEyePosition: Vector3(0.03, 0.05, 0.02),
                  lookAtPoint: Vector3(0, 0, 0.5))
    }

    @Test func faceLocalReadsIgnoreTheHead() {
        let face = turnedFace
        let eye = face.eyePosition(.left)
        #expect(abs(eye.x - 0.03) < 1e-5 && abs(eye.y - 0.05) < 1e-5 && abs(eye.z - 0.02) < 1e-5)
        #expect(abs(face.lookAtPoint.z - 0.5) < 1e-5)
    }

    @Test func worldReadsApplyTheHead() {
        // The quarter turn sends local (x, y, z) to (z, y, -x), then the head
        // position moves it: the eye to (1.02, 2.05, -3.03), the look-at point to
        // (1.5, 2, -3). A missing turn would leave the point behind the head.
        let face = turnedFace
        let eye = face.worldEyePosition(.left)
        #expect(abs(eye.x - 1.02) < 1e-5 && abs(eye.y - 2.05) < 1e-5 && abs(eye.z + 3.03) < 1e-5)
        let target = face.worldLookAtPoint
        #expect(abs(target.x - 1.5) < 1e-5 && abs(target.y - 2) < 1e-5 && abs(target.z + 3) < 1e-5)
    }

    @Test func aNeutralEyeGazesOutOfTheFace() {
        // Identity eye orientation: face-local gaze is +z, and the head's quarter
        // turn stands it along world +x.
        let face = turnedFace
        let local = face.gazeDirection(.left)
        #expect(abs(local.x) < 1e-5 && abs(local.y) < 1e-5 && abs(local.z - 1) < 1e-5)
        let world = face.worldGazeDirection(.left)
        #expect(abs(world.x - 1) < 1e-5 && abs(world.y) < 1e-5 && abs(world.z) < 1e-5)
    }

    @Test func aTurnedEyeTurnsItsGaze() {
        // An eye turned 30° about +y gazes at (sin 30°, 0, cos 30°) in face space.
        let q = simd_quatf(angle: .pi / 6, axis: SIMD3<Float>(0, 1, 0)).vector
        let face = PhoneFace(leftEyeOrientation: q)
        let gaze = face.gazeDirection(.left)
        #expect(abs(gaze.x - 0.5) < 1e-5 && abs(gaze.y) < 1e-5 && abs(gaze.z - 0.8660254) < 1e-5)
    }

    @Test func theHeadTransformMatchesTheWorldReads() {
        // Standing the face-local eye through `headTransform` must agree with
        // `worldEyePosition`, so a mesh drawn under it holds the eyes inside it.
        let face = turnedFace
        let local = face.eyePosition(.left)
        let p = face.headTransform * SIMD4<Float>(Float(local.x), Float(local.y), Float(local.z), 1)
        let world = face.worldEyePosition(.left)
        #expect(abs(Double(p.x) - world.x) < 1e-5)
        #expect(abs(Double(p.y) - world.y) < 1e-5)
        #expect(abs(Double(p.z) - world.z) < 1e-5)
    }

    @Test func theMeshWearsItsTextureCoordinates() {
        // Aligned UVs ride onto the mesh; a misaligned set is dropped rather than
        // shifted onto the wrong vertices.
        let points = [Vector3(0, 0, 0), Vector3(1, 0, 0), Vector3(0, 1, 0)]
        let uvs = [Vector2(0, 0), Vector2(1, 0), Vector2(0.5, 1)]
        let dressed = PhoneFace(meshPoints: points, triangleIndices: [0, 1, 2],
                                textureCoordinates: uvs)
        #expect(dressed.mesh().uvs.count == 3)
        #expect(dressed.meshUVs.count == 3)
        let misaligned = PhoneFace(meshPoints: points, triangleIndices: [0, 1, 2],
                                   textureCoordinates: [Vector2(0, 0)])
        #expect(misaligned.mesh().uvs.isEmpty)
    }

    @Test func aWireSampleCarriesTheEyesOntoTheFace() {
        // The decode-side init must map every new wire field onto the face.
        let sample = PhoneFaceSample(
            isTracked: true, timestamp: 4,
            headOrientation: SIMD4<Float>(0, 0, 0, 1),
            headPosition: SIMD3<Float>(0, 1.6, -0.4),
            blendShapes: [Float](repeating: 0, count: PhoneBlendShape.allCases.count),
            meshVertices: [SIMD3<Float>(0, 0, 0)],
            textureCoordinates: [SIMD2<Float>(0.25, 0.75)],
            leftEyePosition: SIMD3<Float>(0.032, 0.03, 0.025),
            rightEyePosition: SIMD3<Float>(-0.032, 0.03, 0.025),
            lookAtPoint: SIMD3<Float>(0, -0.01, 0.6))
        let face = PhoneFace(sample)
        #expect(abs(face.eyePosition(.left).x - 0.032) < 1e-6)
        #expect(abs(face.eyePosition(.right).x + 0.032) < 1e-6)
        #expect(abs(face.lookAtPoint.z - 0.6) < 1e-6)
        #expect(face.meshUVs.count == 1)
        #expect(abs(face.meshUVs[0].y - 0.75) < 1e-6)
    }

    @Test func tiedBlendShapesComeInTheirListedOrder() {
        // Every shape at one value: the only order left is the tie's. A dictionary
        // walks its keys in an order seeded per process, so without a rule for the
        // tie this list would differ from run to run, and fifty-two keys do not
        // fall into their listed order by chance.
        let all = PhoneBlendShape.allCases
        let level = PhoneFace(blendShapes: Dictionary(uniqueKeysWithValues: all.map { ($0, 0.5) }))
        #expect(level.strongestBlendShapes(count: all.count).map(\.shape) == all)

        // A stronger shape still leads, and the tie under it keeps the listed order.
        var raised = Dictionary(uniqueKeysWithValues: all.map { ($0, 0.5) })
        raised[.jawOpen] = 0.9
        let strongest = PhoneFace(blendShapes: raised).strongestBlendShapes(count: 4).map(\.shape)
        #expect(strongest == [.jawOpen] + all.filter { $0 != .jawOpen }.prefix(3))
    }

    // MARK: A place on the skin

    /// The synthetic head on a frame where it is turned, nodding, and its
    /// mouth is part open: the face as a phone would send it, and the
    /// formula's own word on where its skin is.
    private var turnedHead: (face: PhoneFace, jaw: Double, frame: Int, total: Int) {
        let frame = 100, total = 120       // inside the opening of the mouth
        let face = PhoneFace(SyntheticHead.sample(at: frame, of: total, time: 0))
        return (face, SyntheticHead.expression(at: frame, of: total).jaw, frame, total)
    }

    @Test func aTextureCoordinateNamesItsSpotOfSkin() throws {
        let (face, jaw, frame, total) = turnedHead
        #expect(jaw > 0.3, "the frame is one with the mouth open, so the mesh has moved")
        for uv in [Vector2(0.5, 0.14), Vector2(0.27, 0.62), Vector2(0.73, 0.62), Vector2(0.5, 0.9),
                   Vector2(0.06, 0.5), Vector2(0.9, 0.31)] {
            let patch = try #require(face.surface(at: uv), "\(uv) is on the face")
            let truth = SyntheticHead.patch(at: uv, jaw: jaw)
            // The mesh is flat between its vertices and the head is not: a
            // few tenths of a millimeter, on a head a hand's width across.
            #expect(patch.origin.distance(to: truth.origin) < 6e-4,
                    "\(uv): \(patch.origin.distance(to: truth.origin)) m from the formula's spot")
            #expect(patch.normal.dot(truth.normal) > 0.985, "it faces the way the skin does")
            #expect(patch.up.dot(truth.up) > 0.97, "its up runs toward the top of the head")

            // The same spot stood in the room.
            let inRoom = try #require(face.worldSurface(at: uv))
            let expected = SyntheticHead.world(truth.origin, at: frame, of: total)
            #expect(inRoom.origin.distance(to: expected) < 6e-4)
            #expect(abs(inRoom.normal.length - 1) < 1e-6 && abs(inRoom.up.dot(inRoom.normal)) < 1e-6)
        }
    }

    @Test func theOpeningsOverTheEyesHaveNoSkin() {
        let face = turnedHead.face
        #expect(face.surface(at: SyntheticHead.eyeCoordinate(left: true)) == nil)
        #expect(face.surface(at: SyntheticHead.eyeCoordinate(left: false)) == nil)
        #expect(face.surface(at: Vector2(1.3, 0.5)) == nil, "and nothing lies off the mesh")
        #expect(PhoneFace().surface(at: Vector2(0.5, 0.5)) == nil, "a face with no mesh has no skin")
    }

    @Test func aLineOfSightFindsTheCoordinateOfTheSkinItMeets() throws {
        let (face, _, _, _) = turnedHead
        // From where a phone held up to the face would be, toward each spot.
        let eye = Vector3(0.02, 1.52, 0.43)
        for uv in [Vector2(0.5, 0.14), Vector2(0.27, 0.62), Vector2(0.73, 0.62), Vector2(0.5, 0.9)] {
            let spot = try #require(face.worldSurface(at: uv)).origin
            let found = try #require(face.textureCoordinate(along: Ray3(from: eye, toward: spot)))
            #expect(found.distance(to: uv) < 1e-3, "\(uv) came back as \(found)")
        }
        // A line of sight that passes beside the head meets no skin.
        #expect(face.textureCoordinate(along: Ray3(origin: eye, direction: Vector3(0.6, 0, -1))) == nil)
    }

    // MARK: The head as what hides

    @Test func theOccluderIsTheFaceWithTheRestOfTheHeadBehindIt() throws {
        let (face, jaw, _, _) = turnedHead
        let occluder = face.occluder()
        let own = face.meshPoints.count
        #expect(occluder.positions.count > own, "it adds to the face's mesh")
        #expect(Array(occluder.positions.prefix(own)) == face.meshPoints, "and keeps the face as it is")

        // Every added point lies inside the head, by the head's own formula:
        // nearer the middle than the skin in its direction. So the added
        // shape can hide nothing the head would not.
        var outside = 0, furthestOut = 0.0, deepestBehind = 0.0
        for point in occluder.positions.dropFirst(own) {
            let out = point - SyntheticHead.center
            let skin = SyntheticHead.surface(toward: out, jaw: jaw) - SyntheticHead.center
            if out.length >= skin.length {
                outside += 1
                furthestOut = max(furthestOut, out.length - skin.length)
            }
            // Behind the middle and above it, where the face's mesh has nothing.
            if out.z < 0, out.y > -0.03 { deepestBehind = max(deepestBehind, skin.length - out.length) }
        }
        #expect(outside == 0, "\(outside) points of the added shape poke out of the head, by up to \(furthestOut) m")
        #expect(deepestBehind < 0.03,
                "and it is a head's size: behind the face it is within \(deepestBehind) m of the skin")

        // It closes the openings from behind: a line of sight through an eye
        // meets it.
        let throughEye = SyntheticHead.eye(left: true)
        let ray = Ray3(origin: throughEye + Vector3(0, 0, 0.5), direction: Vector3(0, 0, -1))
        #expect(ray.hit(face.mesh()) == nil, "the face's own mesh is open over the eye")
        #expect(ray.hit(occluder) != nil)
        // And it reaches behind the face, where the mesh has nothing.
        let fromTheSide = Ray3(origin: Vector3(0.5, 0.03, -0.07), direction: Vector3(-1, 0, 0))
        #expect(fromTheSide.hit(face.mesh()) == nil)
        #expect(fromTheSide.hit(occluder) != nil)

        #expect(PhoneFace().occluder().positions.isEmpty, "no mesh, nothing to hide with")
    }
}
