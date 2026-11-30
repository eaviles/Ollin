import Testing
import CoreGraphics
import Foundation
import simd
import Ollin
@testable import OllinPhone

/// A surface fitted from depth, held to the synthetic room's own numbers: the
/// room's depth is worked out from its floor, its wall, and its solids with
/// nothing of the framework's projection asked, a surface is fitted from it,
/// and the surface has to be the room's own within a centimeter and a degree.
///
/// The tests that play a recording write its video with the media engine, so
/// the suite sits inside `PhoneMediaTests`.
extension PhoneMediaTests {
@MainActor
@Suite struct PhoneDepthSurfaceTests {

    // MARK: The room, as a depth camera sees it

    /// A depth camera standing on a frame of the walk along the wall, with a
    /// 256 by 192 grid.
    @MainActor
    private struct View {
        let pose: simd_float4x4
        let lens: CameraIntrinsics
        let depth: [Float]

        /// `alongTheWall` is the walk close along the back wall; without it
        /// the camera stands back in the room, where the floor is in view.
        init(frame: Int = 3, noise: Double = 0.003, alongTheWall: Bool = true) {
            let room = SyntheticRoom(width: 640, height: 480, frames: 24)
            pose = SyntheticRoom.pose(at: frame, of: 24, wall: alongTheWall)
            lens = room.lens.scaled(toWidth: 256, height: 192)
            depth = SyntheticRoom.depth(pose: pose, lens: lens, noise: noise, seed: UInt64(frame + 1))
        }

        /// The sample a point of the room falls on.
        func sample(of point: Vector3) -> (column: Double, row: Double) {
            let d = SIMD3<Double>(point.x, point.y, point.z)
                - SIMD3<Double>(Double(pose.columns.3.x), Double(pose.columns.3.y), Double(pose.columns.3.z))
            func axis(_ c: SIMD4<Float>) -> SIMD3<Double> { SIMD3<Double>(Double(c.x), Double(c.y), Double(c.z)) }
            let right = simd_dot(d, axis(pose.columns.0)), above = simd_dot(d, axis(pose.columns.1))
            let ahead = -simd_dot(d, axis(pose.columns.2))
            return (lens.cx + lens.fx * right / ahead, lens.cy - lens.fy * above / ahead)
        }

        func surface(at point: Vector3, tolerance: Double = 0.02) -> DepthSurface? {
            let at = sample(of: point)
            return DepthSurface.grown(depth: depth, confidence: nil, width: lens.width, height: lens.height,
                                      intrinsics: lens, column: at.column, row: at.row, pose: pose,
                                      tolerance: tolerance, minConfidence: .medium)
        }

        var eye: Vector3 {
            Vector3(Double(pose.columns.3.x), Double(pose.columns.3.y), Double(pose.columns.3.z))
        }
    }

    private static func degrees(between a: Vector3, and b: Vector3) -> Double {
        acos(min(1, max(-1, a.normalized.dot(b.normalized)))) * 180 / .pi
    }

    private static let onTheWall = Vector3(0.45, 1.9, SyntheticRoom.wallZ)

    // MARK: The fit

    /// The wall, fitted from one frame of noisy depth under a point on it,
    /// lies within a centimeter and a degree of the room's own wall, faces the
    /// camera, and reads the room's up.
    @Test(arguments: [0, 3, 9, 17])
    func aWallFittedFromDepthIsTheRoomsWall(frame: Int) throws {
        let view = View(frame: frame)
        let found = try #require(view.surface(at: Self.onTheWall))

        #expect(Self.degrees(between: found.plane.normal, and: .unitZ) < 1,
                "the wall's facing is \(Self.degrees(between: found.plane.normal, and: .unitZ)) degrees off")
        for x in stride(from: -1.5, through: 1.5, by: 0.75) {
            for y in [0.4, 1.4, 2.4] {
                let off = found.plane.distance(to: Vector3(x, y, SyntheticRoom.wallZ))
                #expect(abs(off) < 0.01, "the wall at (\(x), \(y)) is \(off * 100) cm off the fit")
            }
        }
        // The front is the side the camera is on, x runs to the right of
        // someone facing it, and y climbs it.
        #expect(found.plane.distance(to: view.eye) > 0)
        #expect(Self.degrees(between: found.plane.up, and: .unitY) < 1)
        #expect(Self.degrees(between: found.plane.right, and: .unitX) < 1)

        // The patch is most of what the camera saw of the wall: meters wide,
        // every corner of its outline on the wall, the origin inside it.
        #expect(found.width > 1.5 && found.height > 1)
        #expect(found.sampleCount > 5000)
        for corner in found.boundary { #expect(abs(corner.z - SyntheticRoom.wallZ) < 0.01) }
        #expect(abs(found.plane.origin.z - SyntheticRoom.wallZ) < 0.01)
        // The spread is the depth's own noise: 3 mm at a meter, two and a
        // half meters away.
        #expect(found.spread > 0.003 && found.spread < 0.012)

        // The outline runs counter-clockwise for someone facing the front.
        var turn = Vector3.zero
        for i in found.boundary.indices {
            let a = found.boundary[i] - found.plane.origin
            let b = found.boundary[(i + 1) % found.boundary.count] - found.plane.origin
            turn += a.cross(b)
        }
        #expect(turn.dot(found.plane.normal) > 0)
    }

    /// The floor, from a point on it, is the room's floor and not the wall.
    @Test func theFloorIsFittedFromAPointOnIt() throws {
        // From back in the room, where the floor fills the lower view.
        let view = View(frame: 6, alongTheWall: false)
        let onTheFloor = Vector3(0.3, 0, 0.2)
        guard let found = view.surface(at: onTheFloor) else {
            Issue.record("the floor under \(onTheFloor) gave no surface")
            return
        }
        #expect(Self.degrees(between: found.plane.normal, and: .unitY) < 1)
        #expect(abs(found.plane.distance(to: Vector3(0.5, 0, 0))) < 0.01)
        #expect(found.plane.distance(to: view.eye) > 1)
        for corner in found.boundary { #expect(abs(corner.y) < 0.01) }
    }

    /// A solid's face is found as that face, and the fit stops at its edges:
    /// it does not run on over the wall behind it.
    @Test func aSolidsFaceStopsAtItsEdges() throws {
        let view = View(frame: 3)
        // The tall solid by the wall: its front face.
        let solid = SyntheticRoom.solids[3]
        let front = solid.center.z + solid.size.z / 2
        let onTheFace = Vector3(solid.center.x, 0.95, front)
        let found = try #require(view.surface(at: onTheFace))
        #expect(Self.degrees(between: found.plane.normal, and: .unitZ) < 3)
        #expect(abs(found.plane.distance(to: onTheFace)) < 0.01)
        for corner in found.boundary {
            #expect(abs(corner.x - solid.center.x) < solid.size.x / 2 + 0.06, "the face ran on to x \(corner.x)")
            #expect(corner.y < solid.center.y + solid.size.y / 2 + 0.06)
        }
        #expect(found.width < solid.size.x + 0.1)
    }

    /// A point where the wall meets a solid's edge gives one of the two
    /// surfaces or none, never a plane tilted between them.
    @Test func anEdgeGivesOneSurfaceOrNone() {
        let view = View(frame: 3)
        let solid = SyntheticRoom.solids[3]
        for lift in stride(from: -0.04, through: 0.04, by: 0.01) {
            let atTheEdge = Vector3(solid.center.x + solid.size.x / 2 + lift, 1.0,
                                    solid.center.z + solid.size.z / 2)
            guard let found = view.surface(at: atTheEdge) else { continue }
            let toWall = Self.degrees(between: found.plane.normal, and: .unitZ)
            let toSide = Self.degrees(between: found.plane.normal, and: .unitX)
            #expect(min(toWall, toSide) < 3, "a surface tilted \(toWall) degrees from the wall at an edge")
        }
    }

    /// The same map gives the same surface, number for number.
    @Test func theSameMapGivesTheSameSurface() throws {
        let view = View()
        let first = try #require(view.surface(at: Self.onTheWall))
        let second = try #require(view.surface(at: Self.onTheWall))
        #expect(first.plane == second.plane)
        #expect(first.boundary == second.boundary)
        #expect(first.sampleCount == second.sampleCount && first.spread == second.spread)
    }

    /// What cannot be a surface reads as none and never traps: no reading
    /// under the point, a point off the map, a map shorter than its grid, a
    /// grid whose sides multiply past an `Int`, a number that is not one.
    @Test func whatIsNotASurfaceIsNone() {
        let view = View()
        func grown(depth: [Float], width: Int, height: Int, column: Double, row: Double,
                   tolerance: Double = 0.02) -> DepthSurface? {
            DepthSurface.grown(depth: depth, confidence: nil, width: width, height: height,
                               intrinsics: view.lens, column: column, row: row, pose: view.pose,
                               tolerance: tolerance, minConfidence: .medium)
        }
        let at = view.sample(of: Self.onTheWall)
        #expect(grown(depth: view.depth, width: 256, height: 192, column: at.column, row: at.row) != nil)
        // Nothing measured anywhere near the point.
        var holed = view.depth
        for row in 0..<192 {
            for column in 0..<256 where abs(Double(column) - at.column) < 6 && abs(Double(row) - at.row) < 6 {
                holed[row * 256 + column] = 0
            }
        }
        #expect(grown(depth: holed, width: 256, height: 192, column: at.column, row: at.row) == nil)
        #expect(grown(depth: view.depth, width: 256, height: 192, column: -40, row: 10) == nil)
        #expect(grown(depth: view.depth, width: 256, height: 192, column: 100, row: 4000) == nil)
        #expect(grown(depth: view.depth, width: 256, height: 192, column: .nan, row: 10) == nil)
        #expect(grown(depth: view.depth, width: 256, height: 192, column: .infinity, row: 10) == nil)
        #expect(grown(depth: Array(view.depth.prefix(1000)), width: 256, height: 192, column: 5, row: 2) == nil)
        #expect(grown(depth: view.depth, width: Int.max / 2, height: 8, column: 5, row: 2) == nil)
        #expect(grown(depth: view.depth, width: 0, height: 192, column: 5, row: 2) == nil)
        #expect(grown(depth: view.depth, width: 256, height: 192, column: at.column, row: at.row,
                      tolerance: 0) == nil)
        #expect(grown(depth: [Float](repeating: .nan, count: 256 * 192), width: 256, height: 192,
                      column: 100, row: 100) == nil)
        // Noise with no surface in it: readings scattered over meters.
        var state: UInt64 = 5
        let scattered = (0..<(256 * 192)).map { _ -> Float in
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return 0.5 + Float(state >> 40) / Float(1 << 24) * 4
        }
        #expect(grown(depth: scattered, width: 256, height: 192, column: 100, row: 100) == nil)
        // A sample the frame is not sure of takes no part.
        let unsure = DepthSurface.grown(
            depth: view.depth, confidence: [UInt8](repeating: 0, count: view.depth.count),
            width: 256, height: 192, intrinsics: view.lens, column: at.column, row: at.row,
            pose: view.pose, tolerance: 0.02, minConfidence: .medium)
        #expect(unsure == nil)
    }

    /// The same call on a frame of depth and color, in the camera's own space
    /// when no pose is given.
    @Test func aFrameFitsInTheCamerasOwnSpace() throws {
        let view = View()
        let frame = RGBDFrame(color: Image(width: 4, height: 3, color: .black), depth: view.depth,
                              confidence: nil, depthWidth: 256, depthHeight: 192, intrinsics: view.lens)
        let at = view.sample(of: Self.onTheWall)
        let found = try #require(frame.surface(atColumn: at.column, row: at.row))
        // In the camera's space the camera is the origin, and the wall is in
        // front of it, facing back at it.
        #expect(found.plane.distance(to: .zero) > 1.5)
        #expect(found.plane.origin.z < -1.5)
        // The same surface as the one fitted in the room, moved by the pose.
        let inRoom = try #require(frame.surface(atColumn: at.column, row: at.row, pose: view.pose))
        #expect(Self.degrees(between: inRoom.plane.normal, and: .unitZ) < 1)
        #expect(inRoom.sampleCount == found.sampleCount)
    }

    // MARK: Through a device

    /// A World-mode recording carries no surface, and a point of its canvas
    /// still gives the wall under it, through the device, however the phone
    /// was held. A point of the room gives the same wall, a point behind the
    /// wall gives none, and so does a point a solid hides.
    @Test(arguments: [UInt8(0), UInt8(1)])
    func aWorldRecordingGivesTheWallUnderAPoint(turns: UInt8) async throws {
        let frames = 8
        let width = turns == 0 ? 320 : 240, height = turns == 0 ? 240 : 320
        let room = SyntheticRoom(width: width, height: height, frames: frames)
        room.facesWall = true
        let plan = SyntheticRecording(folder: URL(fileURLWithPath: "/dev/null"), room: room, frames: frames,
                                      framesPerSecond: 30, quarterTurnsCW: turns, firstTime: 1000)
        let depths = (0..<frames).map { plan.depthMessage(at: $0) }
        let made = try await SyntheticRecording.write(
            named: "depth-wall", width: width, height: height, frames: frames, quarterTurnsCW: turns,
            mode: .world, wallDetail: true, facesWall: true) { frame, _ in [depths[frame]] }
        defer { made.remove() }

        let recording = try PhoneRecording(folder: made.folder)
        recording.pause()
        recording.seek(toFrame: 5)
        let device = PhoneDevice(playing: recording)
        device.start()
        device.advance(to: 0)
        let view = try #require(device.latestCamera)
        #expect(view.frameIndex == 5)
        #expect(device.planes.isEmpty)

        let canvas = Vector2(540, 720)
        let onTheWall = Vector3(0.3, 1.7, SyntheticRoom.wallZ)
        let click = try #require(view.canvasPoint(of: onTheWall, covering: canvas))
        let found = try #require(device.surface(under: click, covering: canvas))
        #expect(found.surface == .unclassified && found.alignment == .vertical)
        #expect(Self.degrees(between: found.normal, and: .unitZ) < 1)
        #expect(abs(found.plane.distance(to: Vector3(-0.8, 2.2, SyntheticRoom.wallZ))) < 0.01)
        #expect(found.width > 1 && found.height > 1)
        // The click itself lands on it: the line of sight meets it where it was aimed.
        let ray = view.ray(through: click, covering: canvas)
        let spot = try #require(found.intersection(with: ray))
        #expect(spot.distance(to: onTheWall) < 0.02)

        // By a point of the room: the same wall.
        let byPoint = try #require(device.surface(at: onTheWall))
        #expect(Self.degrees(between: byPoint.normal, and: found.normal) < 0.5)
        #expect(abs(byPoint.plane.distance(to: found.center)) < 0.005)
        // A point behind the wall, and a point a solid stands in front of.
        #expect(device.surface(at: onTheWall + Vector3(0, 0, -0.4)) == nil)
        let solid = SyntheticRoom.solids[3]
        #expect(device.surface(at: Vector3(solid.center.x, 0.9, SyntheticRoom.wallZ)) == nil)
        // The floor is horizontal.
        if let floorClick = view.canvasPoint(of: Vector3(0.1, 0, -0.6), covering: canvas),
           let floor = device.surface(under: floorClick, covering: canvas) {
            #expect(floor.alignment == .horizontal)
            #expect(Self.degrees(between: floor.normal, and: .unitY) < 1.5)
        }
        // A point off the canvas's picture gives none.
        #expect(device.surface(under: Vector2(-4000, 100), covering: canvas) == nil)
    }

    /// Where the phone found surfaces, the one under the point is the answer:
    /// the table in front of the floor, the wall behind both, by the line of
    /// sight.
    @Test func aRoomRecordingGivesTheFoundSurfaceUnderAPoint() async throws {
        let made = try await SyntheticRecording.write(named: "found", frames: 6, mode: .room) { frame, time in
            frame == 0 ? SyntheticRecording.surfaces(at: time) : []
        }
        defer { made.remove() }
        let recording = try PhoneRecording(folder: made.folder)
        recording.pause()
        recording.seek(toFrame: 3)
        let device = PhoneDevice(playing: recording)
        device.start()
        device.advance(to: 0)
        let view = try #require(device.latestCamera)
        let canvas = Vector2(640, 480)

        let table = SyntheticRoom.solids[0]
        let onTheTable = Vector3(table.center.x, table.center.y + table.size.y / 2, table.center.z)
        let click = try #require(view.canvasPoint(of: onTheTable, covering: canvas))
        #expect(device.surface(under: click, covering: canvas)?.surface == .table)
        #expect(device.surface(at: onTheTable)?.surface == .table)

        let onTheWall = Vector3(0.2, 1.9, SyntheticRoom.wallZ)
        let wallClick = try #require(view.canvasPoint(of: onTheWall, covering: canvas))
        #expect(device.surface(under: wallClick, covering: canvas)?.surface == .wall)
        #expect(device.surface(at: onTheWall)?.surface == .wall)
        // A point in the room's air is on no surface, and this recording has
        // no depth to fit one from.
        #expect(device.surface(at: Vector3(0, 1.2, 0.5)) == nil)
    }

    // MARK: A World recording to try a sketch on

    /// Writes a World-mode recording of the synthetic room's tiled wall, with
    /// a depth map beside every frame and no surface: what a phone in World
    /// mode records, for trying a sketch that fits its wall from depth. Run it
    /// with `OLLIN_WRITE_WORLD_RECORDING` naming the folder to write.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["OLLIN_WRITE_WORLD_RECORDING"] != nil,
                   "writes a World-mode recording only when asked to"))
    func writesAWorldRecording() async throws {
        let path = try #require(ProcessInfo.processInfo.environment["OLLIN_WRITE_WORLD_RECORDING"])
        let folder = URL(fileURLWithPath: (path as NSString).expandingTildeInPath)
        try? FileManager.default.removeItem(at: folder)
        let frames = 180
        let room = SyntheticRoom(width: 540, height: 720, frames: frames)
        room.facesWall = true
        let plan = SyntheticRecording(folder: folder, room: room, frames: frames, framesPerSecond: 30,
                                      quarterTurnsCW: 1, firstTime: 1000)
        let depths = (0..<frames).map { plan.depthMessage(at: $0) }
        let made = try await SyntheticRecording.write(
            named: "world", width: 540, height: 720, frames: frames, quarterTurnsCW: 1, mode: .world,
            to: folder, showsMarks: false, bitRate: 1_400_000, wallDetail: true, facesWall: true
        ) { frame, time in
            var messages = [depths[frame]]
            if frame % 6 == 0 {
                messages.append(.light(PhoneLightSample(timestamp: time, ambientIntensity: 1000,
                                                        colorTemperature: 5600)))
            }
            return messages
        }
        let recording = try PhoneRecording(path: made.folder.path)
        #expect(recording.frameCount == frames)
        #expect(recording.mode == .world)
    }

    // MARK: A found surface and a line of sight

    /// A line of sight meets a surface inside its outline or not at all, and
    /// a point's distance to a surface is to its outlined patch.
    @Test func aSurfaceAnswersForItsOutline() {
        // A wall two meters wide and one high, facing +z, its middle at (0, 1.5, -2).
        let corners = [Vector3(-1, 1, -2), Vector3(1, 1, -2), Vector3(1, 2, -2), Vector3(-1, 2, -2)]
        let wall = PhonePlane(id: UUID(), surface: .wall, alignment: .vertical,
                              center: Vector3(0, 1.5, -2), normal: .unitZ, width: 2, height: 1,
                              boundary: corners)
        let eye = Vector3(0, 1.5, 1)
        let met = wall.intersection(with: Ray3(from: eye, toward: Vector3(0.5, 1.8, -2)))
        #expect((met?.distance(to: Vector3(0.5, 1.8, -2)) ?? 1) < 1e-9)
        #expect(wall.intersection(with: Ray3(from: eye, toward: Vector3(1.3, 1.5, -2))) == nil)
        #expect(wall.intersection(with: Ray3(from: eye, toward: Vector3(0, 2.2, -2))) == nil)
        #expect(wall.intersection(with: Ray3(origin: eye, direction: .unitZ)) == nil)
        #expect(wall.intersection(with: Ray3(origin: eye, direction: .unitX)) == nil)

        #expect(wall.distance(to: Vector3(0.2, 1.4, -2)) == 0)
        #expect(abs(wall.distance(to: Vector3(0.2, 1.4, -1.7)) - 0.3) < 1e-12)
        #expect(abs(wall.distance(to: Vector3(1.4, 1.5, -2)) - 0.4) < 1e-12)
        #expect(abs(wall.distance(to: Vector3(1.3, 2.4, -2)) - 0.5) < 1e-12)

        // A floor in front of the wall: the nearer of the two a ray meets wins.
        let floor = PhonePlane(id: UUID(), surface: .floor, alignment: .horizontal,
                               center: Vector3(0, 0, 0), normal: .unitY, width: 4, height: 4,
                               boundary: [Vector3(-2, 0, 2), Vector3(2, 0, 2), Vector3(2, 0, -2), Vector3(-2, 0, -2)])
        var planes = PhonePlanes()
        planes.apply(wall)
        planes.apply(floor)
        #expect(planes.nearest(along: Ray3(from: eye, toward: Vector3(0, 1.5, -2)))?.surface == .wall)
        #expect(planes.nearest(along: Ray3(from: eye, toward: Vector3(0, 0, -1)))?.surface == .floor)
        #expect(planes.nearest(along: Ray3(origin: eye, direction: .unitY)) == nil)
        #expect(planes.nearest(to: Vector3(0, 1.4, -1.9))?.surface == .wall)
        #expect(planes.nearest(to: Vector3(0, 0.1, 0))?.surface == .floor)
        #expect(PhonePlanes().nearest(to: .zero) == nil)
    }
}
}
