import CoreGraphics
import Foundation
import simd
import Ollin
@testable import OllinPhone

/// A mannequin's head for the synthetic room: one closed shape whose every
/// point is given by a formula, the part of it a phone in Face mode would
/// track (a mesh with texture coordinates and openings over the eyes and the
/// mouth), and what it does over a loop (a turn, a nod, a blink, an open
/// mouth), so a Face recording can be made on the Mac and what is read back
/// from it held to numbers.
///
/// Everything is in **face-local** space as the phone reports a face: meters,
/// the origin inside the head, x across the face, y up it, z out of it.
enum SyntheticHead {

    // MARK: The shape

    /// The middle the head's surface is measured from.
    static let center = Vector3(0, 0.02, -0.035)

    /// How far the surface reaches from the middle along each axis, by side:
    /// a head is deeper behind than in front and longer below than above.
    private static func reach(_ d: Vector3) -> Vector3 {
        Vector3(0.078, d.y >= 0 ? 0.115 : 0.125, d.z >= 0 ? 0.095 : 0.105)
    }

    /// The part of the head the phone tracks, as the directions it covers:
    /// this far to each side, and from this far below level to this far above.
    static let faceYaw = 62.0 * Double.pi / 180
    static let faceLow = -64.0 * Double.pi / 180
    static let faceHigh = 50.0 * Double.pi / 180

    /// Where the eyes and the mouth sit, as directions (to the side, above level).
    static let eyeYaw = 0.38, eyePitch = 0.10
    static let mouthPitch = -0.46

    /// The surface point along a direction from the middle. `jaw` drops the
    /// chin, as an open mouth does.
    static func surface(toward direction: Vector3, jaw: Double = 0) -> Vector3 {
        let d = direction.normalized
        let r = reach(d)
        let sx = d.x / r.x, sy = d.y / r.y, sz = d.z / r.z
        let along = 1 / (sx * sx + sy * sy + sz * sz).squareRoot()
        // The features are bumps and hollows on the front, each a smooth hill
        // in the two angles, so the head stays one smooth closed shape.
        let yaw = atan2(d.x, d.z), pitch = asin(max(-1, min(1, d.y)))
        var relief = 0.0
        if d.z > 0 {
            // The nose, a hill on the middle line a little below level.
            let noseAcross = yaw / 0.26, noseDown = (pitch + 0.14) / 0.24
            relief += 0.15 * exp(-noseAcross * noseAcross - noseDown * noseDown)
            // A hollow for each eye.
            let eyeAcross = (abs(yaw) - eyeYaw) / 0.16, eyeDown = (pitch - eyePitch) / 0.12
            relief -= 0.045 * exp(-eyeAcross * eyeAcross - eyeDown * eyeDown)
        }
        let point = center + d * (along * (1 + relief))
        let drop = max(0, min(1, (-0.35 - pitch) / 0.55))
        let eased = drop * drop * (3 - 2 * drop)
        let front: Double = d.z > 0 ? 1 : max(0, 1 + d.z * 4)
        return Vector3(point.x, point.y - jaw * 0.022 * eased * front, point.z)
    }

    /// The direction a texture coordinate names: across the face from one
    /// side of the tracked part to the other, and down it from top to bottom.
    static func direction(at uv: Vector2) -> Vector3 {
        let yaw = (2 * uv.x - 1) * faceYaw
        let pitch = faceHigh + (faceLow - faceHigh) * uv.y
        return Vector3(sin(yaw) * cos(pitch), sin(pitch), cos(yaw) * cos(pitch))
    }

    /// The spot of skin a texture coordinate names, from the formula alone:
    /// what a test holds the framework's own lookup against.
    static func skin(at uv: Vector2, jaw: Double = 0) -> Vector3 {
        surface(toward: direction(at: uv), jaw: jaw)
    }

    /// The tracked mesh's grid, and the cells left open over each eye and the mouth.
    static let columns = 20, rows = 24
    static let openCells: Set<[Int]> = [[5, 9], [6, 9], [7, 9], [12, 9], [13, 9], [14, 9], [9, 16], [10, 16]]

    /// The middle of the opening over one eye, as a texture coordinate.
    static func eyeCoordinate(left: Bool) -> Vector2 {
        Vector2((left ? 13.5 : 6.5) / Double(columns), 9.5 / Double(rows))
    }

    /// The mesh a phone would track: the front of the head on a grid, a
    /// texture coordinate on every vertex, the eyes and the mouth left open.
    static func faceMesh(jaw: Double = 0)
        -> (positions: [SIMD3<Float>], indices: [UInt16], coordinates: [SIMD2<Float>]) {
        var positions: [SIMD3<Float>] = [], coordinates: [SIMD2<Float>] = [], indices: [UInt16] = []
        for row in 0...rows {
            for column in 0...columns {
                let uv = Vector2(Double(column) / Double(columns), Double(row) / Double(rows))
                let p = skin(at: uv, jaw: jaw)
                positions.append(SIMD3<Float>(Float(p.x), Float(p.y), Float(p.z)))
                coordinates.append(SIMD2<Float>(Float(uv.x), Float(uv.y)))
            }
        }
        for row in 0..<rows {
            for column in 0..<columns where !openCells.contains([column, row]) {
                let a = UInt16(row * (columns + 1) + column), b = a + 1
                let c = a + UInt16(columns + 1), d = c + 1
                // Counter-clockwise seen from in front of the face.
                indices += [a, c, b, b, c, d]
            }
        }
        return (positions, indices, coordinates)
    }

    /// The whole head as one closed mesh, for the room's picture.
    static func headMesh(jaw: Double = 0) -> Mesh {
        let rings = 56, segments = 72
        var positions: [Vector3] = [], indices: [UInt32] = []
        for ring in 0...rings {
            let polar = Double.pi * Double(ring) / Double(rings)
            for segment in 0..<segments {
                let around = 2 * Double.pi * Double(segment) / Double(segments)
                positions.append(surface(toward: Vector3(sin(polar) * sin(around), cos(polar),
                                                         sin(polar) * cos(around)), jaw: jaw))
            }
        }
        for ring in 0..<rings {
            for segment in 0..<segments {
                let a = UInt32(ring * segments + segment)
                let b = UInt32(ring * segments + (segment + 1) % segments)
                let c = a + UInt32(segments), d = b + UInt32(segments)
                indices += [a, c, b, b, c, d]
            }
        }
        return Mesh(positions: positions, indices: indices).generatingSmoothNormals()
    }

    /// The middle of an eyeball, a little inside the skin of its hollow.
    static func eye(left: Bool) -> Vector3 {
        let yaw = left ? eyeYaw : -eyeYaw
        let d = Vector3(sin(yaw) * cos(eyePitch), sin(eyePitch), cos(yaw) * cos(eyePitch))
        return surface(toward: d) - d * 0.006
    }

    // MARK: What it does

    /// The head's turn and place in the room on a frame of a loop of `total`:
    /// a turn of the head to each side, a nod, and a tilt, about a point that
    /// sways a centimeter or two.
    static func pose(at frame: Int, of total: Int) -> (orientation: simd_quatd, position: Vector3) {
        let a = 2 * Double.pi * Double(frame) / Double(max(1, total))
        let yaw = simd_quatd(angle: 0.42 * sin(a), axis: SIMD3<Double>(0, 1, 0))
        let pitch = simd_quatd(angle: 0.15 * sin(2 * a + 0.5), axis: SIMD3<Double>(1, 0, 0))
        let roll = simd_quatd(angle: 0.08 * sin(a + 1), axis: SIMD3<Double>(0, 0, 1))
        return (yaw * pitch * roll, Vector3(0.015 * sin(a), 1.49 + 0.008 * sin(2 * a), 0.01 * cos(a)))
    }

    /// The head's pose as the matrix that carries face-local space into the room.
    static func transform(at frame: Int, of total: Int) -> simd_float4x4 {
        let (q, p) = pose(at: frame, of: total)
        var m = simd_float4x4(simd_quatf(ix: Float(q.imag.x), iy: Float(q.imag.y), iz: Float(q.imag.z),
                                         r: Float(q.real)))
        m.columns.3 = SIMD4<Float>(Float(p.x), Float(p.y), Float(p.z), 1)
        return m
    }

    /// A face-local point stood in the room on a frame, in doubles.
    static func world(_ point: Vector3, at frame: Int, of total: Int) -> Vector3 {
        let (q, p) = pose(at: frame, of: total)
        let r = q.act(SIMD3<Double>(point.x, point.y, point.z))
        return Vector3(r.x, r.y, r.z) + p
    }

    /// A smooth hill: 1 at 0, 0 from 1 out.
    private static func hill(_ x: Double) -> Double {
        let inside = max(0, 1 - x * x)
        return inside * inside
    }

    /// What the face is doing on a frame of the loop. Over one loop: one
    /// blink of both eyes (a third of the way in), one lowering of the lids
    /// that stops short of a blink (past the middle), the mouth opened once
    /// (in the last quarter), and a smile that comes and goes once.
    static func expression(at frame: Int, of total: Int)
        -> (blink: Double, jaw: Double, smile: Double) {
        let a = Double(frame) / Double(max(1, total))
        let blink = 0.08 + 0.87 * hill((a - 0.30) / 0.035) + 0.37 * hill((a - 0.62) / 0.05)
        let jaw = 0.04 + 0.7 * hill((a - 0.83) / 0.08)
        let smile = 0.4 + 0.3 * sin(2 * Double.pi * (a - 0.05))
        return (blink, jaw, smile)
    }

    /// The face a phone in Face mode would send for a frame.
    static func sample(at frame: Int, of total: Int, time: Double) -> PhoneFaceSample {
        let (q, p) = pose(at: frame, of: total)
        let doing = expression(at: frame, of: total)
        var shapes = [Float](repeating: 0, count: PhoneBlendShape.allCases.count)
        shapes[Int(PhoneBlendShape.eyeBlinkLeft.rawValue)] = Float(doing.blink)
        shapes[Int(PhoneBlendShape.eyeBlinkRight.rawValue)] = Float(doing.blink)
        shapes[Int(PhoneBlendShape.jawOpen.rawValue)] = Float(doing.jaw)
        shapes[Int(PhoneBlendShape.mouthSmileLeft.rawValue)] = Float(doing.smile)
        shapes[Int(PhoneBlendShape.mouthSmileRight.rawValue)] = Float(doing.smile)
        let mesh = faceMesh(jaw: doing.jaw)
        func single(_ v: Vector3) -> SIMD3<Float> { SIMD3<Float>(Float(v.x), Float(v.y), Float(v.z)) }
        return PhoneFaceSample(
            isTracked: true, timestamp: time,
            headOrientation: SIMD4<Float>(Float(q.imag.x), Float(q.imag.y), Float(q.imag.z), Float(q.real)),
            headPosition: single(p), blendShapes: shapes, meshVertices: mesh.positions,
            triangleIndices: mesh.indices, textureCoordinates: mesh.coordinates,
            leftEyePosition: single(eye(left: true)), rightEyePosition: single(eye(left: false)),
            lookAtPoint: SIMD3<Float>(0, 0, 0.4))
    }

    // MARK: Marks on the skin

    /// Flat marks on the skin at known texture coordinates, in the colors a
    /// video keeps apart: the forehead, each cheek, and the chin.
    @MainActor static let marks: [(coordinate: Vector2, mark: SyntheticRoom.Mark)] = {
        let places = [Vector2(0.5, 0.14), Vector2(0.27, 0.62), Vector2(0.73, 0.62), Vector2(0.5, 0.9)]
        return zip(places, SyntheticRoom.marks).map { ($0, $1) }
    }()

    /// The radius of a mark on the skin, in meters, and how far off the skin
    /// it stands so that it draws cleanly over a curved surface.
    static let markRadius = 0.0065
    static let markLift = 0.0008

    /// The small flat surface standing on the skin at a texture coordinate,
    /// from the formula: the point, and the way the skin faces there.
    static func patch(at uv: Vector2, jaw: Double = 0) -> Plane3 {
        let h = 1e-4
        let across = skin(at: Vector2(uv.x + h, uv.y), jaw: jaw) - skin(at: Vector2(uv.x - h, uv.y), jaw: jaw)
        let down = skin(at: Vector2(uv.x, uv.y + h), jaw: jaw) - skin(at: Vector2(uv.x, uv.y - h), jaw: jaw)
        return Plane3(origin: skin(at: uv, jaw: jaw), normal: across.cross(-down), up: -down)
    }

    private static let markDisk: Mesh = {
        let sides = 40
        var positions = [Vector3.zero]
        var indices: [UInt32] = []
        for i in 0..<sides {
            let a = 2 * Double.pi * Double(i) / Double(sides)
            positions.append(Vector3(cos(a) * markRadius, sin(a) * markRadius, 0))
            indices += [0, UInt32(1 + i), UInt32(1 + (i + 1) % sides)]
        }
        return Mesh(positions: positions, normals: [Vector3](repeating: .unitZ, count: positions.count),
                    indices: indices)
    }()

    // MARK: Drawing it into the room

    static let skinColor = Color(hex: 0xC2B5A7)

    /// Draw the head into the synthetic room on a frame: the bust that does
    /// not turn (a neck, shoulders), then the head under its own pose, its
    /// eyes and mouth, and the marks on its skin when they are asked for.
    @MainActor
    static func draw(in s: Sketch, frame: Int, of total: Int, marks showsMarks: Bool) {
        let (_, place) = pose(at: frame, of: total)
        let doing = expression(at: frame, of: total)
        s.noStroke()
        s.withState {
            s.translate(place)
            s.fill(Color(hex: 0xB3A698))
            s.withState {
                s.translate(0, -0.15, -0.045)
                s.drawCylinder(radius: 0.043, height: 0.16)
            }
            s.fill(Color(hex: 0x4F5A66))
            s.withState {
                s.translate(0, -0.3, -0.05)
                s.scale(0.23, 0.085, 0.12)
                s.drawSphere(radius: 1, segments: 48, rings: 24)
            }
        }
        s.withState {
            s.transform(transform(at: frame, of: total))
            s.fill(skinColor)
            s.drawMesh(headMesh(jaw: doing.jaw))
            // The eyes: a ball in each hollow, white while the lid is up and
            // the skin's color as it comes down, with a dark pupil.
            for left in [true, false] {
                let middle = eye(left: left)
                let open = max(0, min(1, 1 - (doing.blink - 0.2) / 0.5))
                s.withState {
                    s.translate(middle)
                    s.fill(Color.mix(skinColor, Color(hex: 0xF2F0EC), open))
                    s.drawSphere(radius: 0.0115, segments: 24, rings: 12)
                    if open > 0.4 {
                        s.translate(0, 0, 0.0085)
                        s.fill(Color(hex: 0x1E1B1A))
                        s.drawSphere(radius: 0.0052, segments: 16, rings: 8)
                    }
                }
            }
            // The mouth: a dark seam that opens with the jaw.
            let lips = surface(toward: Vector3(0, sin(mouthPitch), cos(mouthPitch)), jaw: doing.jaw * 0.5)
            s.withState {
                s.translate(lips - Vector3(0, 0, 0.0055))
                s.scale(0.021, 0.0025 + 0.011 * doing.jaw, 0.006)
                s.fill(Color(hex: 0x4A2F2B))
                s.drawSphere(radius: 1, segments: 24, rings: 12)
            }
            if showsMarks {
                s.noLights()
                for entry in marks {
                    s.withState {
                        s.withPlane(patch(at: entry.coordinate, jaw: doing.jaw)) {
                            s.translate(0, 0, markLift)
                            s.fill(entry.mark.color)
                            s.drawMesh(markDisk)
                        }
                    }
                }
            }
        }
    }
}

extension SyntheticRecording {

    /// A recording of the head in the room, made the way a phone in Face mode
    /// makes one: held upright (a quarter turn), with the face it tracks
    /// beside every frame.
    static func writeFace(named name: String, width: Int = 360, height: Int = 480, frames: Int = 24,
                          framesPerSecond: Double = 30, showsMarks: Bool = false,
                          bitRate: Int? = nil, to destination: URL? = nil) async throws -> SyntheticRecording {
        try await write(named: name, width: width, height: height, frames: frames,
                        framesPerSecond: framesPerSecond, quarterTurnsCW: 1, mode: .face,
                        to: destination, isLoop: true, showsMarks: showsMarks, bitRate: bitRate,
                        head: true) { frame, time in
            [.face([SyntheticHead.sample(at: frame, of: frames, time: time)])]
        }
    }
}
