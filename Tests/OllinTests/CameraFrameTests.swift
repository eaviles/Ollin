@testable import Ollin
import Foundation
import Testing
import simd

/// A camera always has a frame to draw with: wherever it stands and whatever
/// numbers it is handed, its view is a rigid turn and step, its lens answers
/// numbers, and the place a point lands on and the ray back through that place
/// agree.
@Suite
@MainActor
struct CameraFrameTests {

    // MARK: The frame

    /// Poses with nothing wrong with them, and poses where the direction looked
    /// in and the `up` it was given say the same thing, or nothing at all.
    nonisolated private static let poses: [(String, Camera3D)] = {
        var all: [(String, Camera3D)] = [
            ("ordinary", .perspective(eye: Vector3(3, 4, 12), target: Vector3(0, 1, 0))),
            ("straight down", .perspective(eye: Vector3(0, 10, 0))),
            ("straight up", .perspective(eye: Vector3(0, -10, 0))),
            ("straight down, off the origin", .perspective(eye: Vector3(4, 10, 5), target: Vector3(4, 0, 5))),
            ("straight down, flat", .orthographic(eye: Vector3(0, 10, 0), height: 8)),
            ("along a sideways up", .perspective(eye: Vector3(10, 0, 0), up: .unitX)),
            ("no up", .perspective(eye: Vector3(0, 0, 10), up: .zero)),
            ("no up, from above", .perspective(eye: Vector3(0, 10, 0), up: .zero)),
            ("at its own target", .perspective(eye: Vector3(2, 2, 2), target: Vector3(2, 2, 2))),
            ("an orbit with no radius", .orbiting(target: Vector3(1, 2, 3), radius: 0, azimuth: 0.4, elevation: 0.3)),
        ]
        for target in [Vector3.zero, Vector3(0, 0, 5), Vector3(-30, 7, 90)] {
            for quarter in -4...4 {
                for off in [-1e-3, -1e-9, 0, 1e-9, 1e-3] {
                    let elevation = Double(quarter) * .pi / 2 + off
                    all.append(("orbit at \(elevation) around \(target)",
                                .orbiting(target: target, radius: 6, azimuth: 0.7, elevation: elevation)))
                }
            }
        }
        return all
    }()

    @Test func everyPoseHasARigidView() {
        for (name, camera) in Self.poses {
            let view = camera.viewMatrix
            let determinant = simd_determinant(view)
            #expect(abs(determinant - 1) < 1e-4, "\(name): the view's determinant is \(determinant)")
            let x = SIMD3(view.columns.0.x, view.columns.1.x, view.columns.2.x)
            let y = SIMD3(view.columns.0.y, view.columns.1.y, view.columns.2.y)
            let z = SIMD3(view.columns.0.z, view.columns.1.z, view.columns.2.z)
            for (a, b) in [(x, y), (y, z), (z, x)] {
                #expect(abs(simd_dot(a, b)) < 1e-5, "\(name): two axes lean on each other")
            }
        }
    }

    /// A lamp standing with the camera, a place projected, and the picture all
    /// read one frame.
    @Test func theAxesAreTheOnesTheViewTurnsInto() {
        for (name, camera) in Self.poses {
            let view = camera.viewMatrix, axes = camera.basis
            for (row, axis) in [(SIMD3(view.columns.0.x, view.columns.1.x, view.columns.2.x), axes.right),
                                (SIMD3(view.columns.0.y, view.columns.1.y, view.columns.2.y), axes.up),
                                (SIMD3(view.columns.0.z, view.columns.1.z, view.columns.2.z), axes.back)] {
                let gap = Double(simd_length(row - SIMD3<Float>(Float(axis.x), Float(axis.y), Float(axis.z))))
                #expect(gap < 1e-5, "\(name): an axis is \(gap) from the view's")
            }
        }
    }

    /// Turned slowly over the top or under the bottom, an orbit keeps turning
    /// the same way: the picture never swaps ends between two frames.
    @Test func anOrbitTurnsOverThePoleWithoutAFlip() {
        for azimuth in [0.0, 0.7, 2.5, -1.9] {
            for target in [Vector3.zero, Vector3(3, -2, 40)] {
                var last: Camera3D?
                for step in -800...800 {
                    let camera = Camera3D.orbiting(target: target, radius: 9, azimuth: azimuth,
                                                   elevation: Double(step) * 0.01)
                    if let last {
                        let turned = camera.basis.right.dot(last.basis.right)
                        #expect(turned > 0.99, "at elevation \(Double(step) * 0.01) the frame turned \(turned)")
                    }
                    last = camera
                }
            }
        }
    }

    @Test func aCameraStraightAboveDrawsItsTargetInTheMiddle() throws {
        let sketch = Sketch()
        sketch.width = 600; sketch.height = 400
        for camera in [Camera3D.perspective(eye: Vector3(0, 10, 0)),
                       .orthographic(eye: Vector3(0, 10, 0), height: 8),
                       .orbiting(target: Vector3(0, 0, 5), radius: 8, elevation: .pi / 2)] {
            sketch.camera(camera)
            let middle = try #require(sketch.project(camera.target))
            #expect(middle.distance(to: Vector2(300, 200)) < 1e-3)
            // Right is right and the far side (-z) is up, as an orbit arrives there.
            let right = try #require(sketch.project(camera.target + .unitX))
            let away = try #require(sketch.project(camera.target - .unitZ))
            #expect(right.x > 310 && abs(right.y - 200) < 1e-3)
            #expect(away.y < 190 && abs(away.x - 300) < 1e-3)
            let corner = try #require(sketch.cameraRay(through: Vector2(0, 0)))
            let center = try #require(sketch.cameraRay(through: Vector2(300, 200)))
            #expect(corner.origin.distance(to: center.origin) > 1 || corner.direction.distance(to: center.direction) > 0.1)
        }
    }

    // MARK: There and back

    nonisolated private static let lenses: [(String, Camera3D)] = [
        ("perspective", .perspective(eye: Vector3(3, 2, 6), target: Vector3(0, 0.5, 0))),
        ("orthographic", .orthographic(eye: Vector3(3, 2, 6), target: Vector3(0, 0.5, 0), height: 6)),
        ("a measured lens", {
            var camera = Camera3D.intrinsic(CameraIntrinsics(fx: 500, fy: 450, cx: 260, cy: 200, width: 640, height: 480))
            camera.eye = Vector3(3, 2, 6); camera.target = Vector3(0, 0.5, 0)
            return camera
        }()),
    ]

    /// A point and the ray back through the place it lands on meet, through
    /// every lens and through either eye of a pair.
    @Test func theRayThroughAPlaceMeetsThePointDrawnThere() throws {
        let sketch = Sketch()
        sketch.width = 800; sketch.height = 400
        for (name, middle) in Self.lenses {
            for (which, camera) in [("", middle),
                                    (", left eye", middle.stereoEye(.left, interocular: 0.2, convergence: 5)),
                                    (", right eye", middle.stereoEye(.right, interocular: 0.2, convergence: 5))] {
                sketch.camera(camera)
                for world in [Vector3(0, 0, 0), Vector3(1, 0.5, -2), Vector3(-1.2, 1.4, 1)] {
                    let place = try #require(sketch.project(world))
                    let ray = try #require(sketch.cameraRay(through: place))
                    let along = (world - ray.origin).dot(ray.direction)
                    let miss = (ray.origin + ray.direction * along).distance(to: world)
                    #expect(miss < 1e-5, "\(name)\(which): the ray misses by \(miss)")
                }
            }
        }
    }

    /// A flat camera has an eye, and what is behind it is behind it. With a near
    /// plane behind the eye it draws that far back, so a point there has a place,
    /// and the ray through the place starts far enough back to reach it.
    @Test func aFlatCameraAnswersForWhatItDraws() throws {
        let sketch = Sketch()
        sketch.width = 400; sketch.height = 400
        sketch.ortho(eye: .zero, target: Vector3(0, 0, -5), height: 6)
        #expect(sketch.project(Vector3(1, 0, 3)) == nil, "three units behind the camera")
        #expect(sketch.project(Vector3(1, 0, -3)) != nil)

        sketch.ortho(eye: .zero, target: Vector3(0, 0, -5), height: 6, near: -2, far: 8)
        #expect(sketch.project(Vector3(1, 0, 3)) == nil, "behind even the near plane")
        let behind = Vector3(1, 0, 1)
        let place = try #require(sketch.project(behind))
        let ray = try #require(sketch.cameraRay(through: place))
        let along = (behind - ray.origin).dot(ray.direction)
        #expect(along > 0, "the ray starts past the point it should find")
        #expect((ray.origin + ray.direction * along).distance(to: behind) < 1e-5)
    }

    // MARK: Lens and clip values that cannot be drawn with

    /// Whatever the lens or the clip range is handed, a point in front of the
    /// camera has a place that is a number, upright, and nearer reads nearer.
    @Test func noLensValueLosesThePicture() throws {
        let sketch = Sketch()
        sketch.width = 400; sketch.height = 400
        let eye = Vector3(0, 0, 10)
        var cameras: [(String, Camera3D)] = []
        for fov in [0.0, -1, .pi, 3.2, 60, .nan, .infinity] {
            cameras.append(("field of view \(fov)", .perspective(eye: eye, fieldOfView: fov)))
        }
        for height in [0.0, -4, .nan, .infinity] {
            cameras.append(("height \(height)", .orthographic(eye: eye, height: height)))
        }
        for (near, far) in [(0.0, 100.0), (-1, 100), (100, 1), (1, 1), (1, 1.00000001),
                            (1, .infinity), (-.infinity, .infinity), (.nan, 100), (1, .nan), (0.1, 0)] {
            cameras.append(("near \(near), far \(far)", .perspective(eye: eye, near: near, far: far)))
            cameras.append(("flat, near \(near), far \(far)", .orthographic(eye: eye, height: 8, near: near, far: far)))
        }
        cameras.append(("a lens with no size", {
            var c = Camera3D.intrinsic(CameraIntrinsics(fx: 0, fy: 0, cx: 0, cy: 0, width: 0, height: 0))
            c.eye = eye; c.target = .zero
            return c
        }()))
        for (name, camera) in cameras {
            sketch.camera(camera)
            let up = try #require(sketch.project(Vector3(0, 0.001, 0)), "\(name)")
            let down = try #require(sketch.project(Vector3(0, -0.001, 0)), "\(name)")
            #expect(up.x.isFinite && up.y.isFinite && down.y.isFinite, "\(name): \(up), \(down)")
            #expect(up.y < down.y, "\(name): upside down or flat (\(up.y), \(down.y))")
            let drawn = try #require(sketch.activeCamera)
            let matrix = drawn.viewProjectionMatrix(aspect: 1)
            func depth(_ z: Float) -> Float { let c = matrix * SIMD4<Float>(0, 0, z, 1); return c.z / c.w }
            #expect(depth(0).isFinite, "\(name): depth \(depth(0))")
            #expect(depth(5) < depth(0), "\(name): five units nearer is not nearer (\(depth(5)), \(depth(0)))")
            // A range that says where to look is kept as it was said; every other one
            // has to hold what the camera is looking at.
            if !Self.saysWhere.contains(name) {
                #expect(depth(0) > 0 && depth(0) < 1, "\(name): its subject is at depth \(depth(0)), cut away")
            }
        }
    }

    /// A flat camera's two numbers can each be any distance, 0 included, so a pair
    /// given the wrong way round says where to look, even where it misses a subject
    /// ten units away.
    nonisolated private static let saysWhere: Set<String> = ["flat, near 0.1, far 0.0"]

    /// Two planes are kept as close as single precision can draw between, and what
    /// stands between them is drawn. Closer than that they are opened out, and it is
    /// drawn then too.
    @Test func aThinClipRangeIsKept() {
        for (near, steps, kept) in [(1.0, 12.0, true), (0.1, 12, true), (730, 9, true), (0.1, 2, false), (1, 1, false)] {
            let far = near + steps * Double(Float(near).ulp)
            for camera in [Camera3D.perspective(eye: .zero, target: Vector3(0, 0, -1), near: near, far: far),
                           .orthographic(eye: .zero, target: Vector3(0, 0, -1), height: 4, near: near, far: far)] {
                #expect((camera.drawable == camera) == kept, "\(near) to \(far)")
                let clip = camera.projectionMatrix(aspect: 1) * SIMD4<Float>(0, 0, -Float((near + far) / 2), 1)
                #expect(clip.z >= 0 && clip.z <= clip.w, "\(near) to \(far): \(clip.z) of \(clip.w)")
            }
        }
    }

    /// A still sketch waits for a turn at the pole, where the eye stays put and the
    /// picture goes round.
    @Test func aTurnAtThePoleIsNotAtRest() {
        func above(_ azimuth: Double) -> Camera3D { .orbiting(radius: 10, azimuth: azimuth, elevation: .pi / 2) }
        #expect(!SketchRunner.poseSettled(above(1), above(0.99)))
        #expect(SketchRunner.poseSettled(above(1), above(1)))
    }

    /// A camera with nothing wrong with it is handed on exactly as it came.
    @Test func anOrdinaryCameraIsLeftAlone() {
        let sketch = Sketch()
        sketch.width = 400; sketch.height = 400
        for (_, camera) in Self.lenses {
            sketch.camera(camera)
            #expect(sketch.activeCamera == camera)
        }
        let behind = Camera3D.orthographic(eye: .zero, target: Vector3(0, 0, -1), height: 4, near: -5, far: 5)
        sketch.camera(behind)
        #expect(sketch.activeCamera == behind)
    }

    // MARK: A layer's own size and camera

    @Test func insideALayerTheMatricesAreTheLayersShape() throws {
        let sketch = Sketch()
        sketch.width = 800; sketch.height = 400
        let layer = sketch.makeRenderTarget(width: 320, height: 480)
        let camera = Camera3D.perspective(eye: Vector3(0, 0, 5))
        sketch.camera(camera)
        sketch.withTarget(layer) {
            let packed = sketch.cameraParams().bytes
            var own = camera.matrices(aspect: 320.0 / 480)
            let expected = withUnsafeBytes(of: &own) { Array($0) }
            #expect(packed == expected, "packed for the canvas's shape")
        }
    }

    /// A block inside a block on the same layer sets that layer's one camera,
    /// so the outer block reads the same camera the layer is drawn through.
    @Test func aBlockInsideItsOwnLayerSetsTheLayersCamera() throws {
        let sketch = Sketch()
        sketch.width = 400; sketch.height = 400
        let layer = sketch.makeRenderTarget(width: 200, height: 200)
        let other = sketch.makeRenderTarget(width: 200, height: 200)
        let canvas = Camera3D.perspective(eye: Vector3(0, 0, 5))
        let flat = Camera3D.orthographic(eye: Vector3(0, 0, 5), height: 4)
        sketch.camera(canvas)
        sketch.withTarget(layer) {
            sketch.camera(.perspective(eye: Vector3(0, 0, 9)))
            sketch.withTarget(layer) { sketch.camera(flat) }
            #expect(sketch.activeCamera == flat)
            sketch.withTarget(other) { sketch.camera(.perspective(eye: Vector3(9, 0, 0))) }
            #expect(sketch.activeCamera == flat)
        }
        #expect(sketch.activeCamera == canvas)
    }

    /// The frame borrows the camera its first layer ends up drawn through, not one
    /// that was set over.
    @Test func theFrameBorrowsTheCameraTheLayerKept() {
        let sketch = Sketch()
        sketch.width = 400; sketch.height = 400
        let layer = sketch.makeRenderTarget(width: 200, height: 200)
        let kept = Camera3D.orthographic(eye: Vector3(0, 0, 5), height: 4)
        sketch.withTarget(layer) {
            sketch.camera(.perspective(eye: Vector3(0, 0, 9)))
            sketch.withTarget(layer) { sketch.camera(kept) }
        }
        #expect(sketch.activeCamera == nil)
        sketch.drawer.endFrame()
        #expect(sketch.drawer.camera3D == kept)
    }

    /// With no far plane, nothing is too far to be drawn, however near the near one is.
    @Test func noFarPlaneCutsNothing() {
        for near in [1e-6, 0.1, 50] {
            let matrix = Camera3D.perspective(eye: .zero, target: Vector3(0, 0, -1), near: near, far: .infinity).projectionMatrix(aspect: 1)
            for away in [25.0, 1e5, 1e9] where away > near {
                let clip = matrix * SIMD4<Float>(0, 0, -Float(away), 1)
                #expect(clip.z >= 0 && clip.z <= clip.w, "near \(near), \(away) away: \(clip.z) of \(clip.w)")
            }
        }
    }

    // MARK: Line work

    /// In a thin slice of the scene a face still hides what is close behind it.
    @Test func aThinSliceStillHides() {
        let camera = Camera3D.orthographic(eye: .zero, target: Vector3(0, 0, -1), height: 4, near: 9.999, far: 10.001)
        func triangle(_ reach: Double, at depth: Double) -> Mesh {
            Mesh(positions: [Vector3(-reach, -reach, -depth), Vector3(reach, -reach, -depth), Vector3(0, reach, -depth)], indices: [0, 1, 2])
        }
        let drawing = LineDrawing(of: [triangle(1.5, at: 9.9995), triangle(0.3, at: 10.0005)], camera: camera, size: Vector2(400, 400))
        let inside = drawing.paths.flatMap(\.points).filter { $0.distance(to: Vector2(200, 200)) < 45 }
        #expect(inside.isEmpty && !drawing.paths.isEmpty, "the one behind shows at \(inside.prefix(3))")
    }

    /// Line work shows what the camera draws: nothing from behind a flat
    /// camera, nothing past the far plane, and the part inside for a solid that
    /// stands across a plane.
    @Test func lineWorkStaysInsideWhatTheCameraDraws() {
        let size = Vector2(400, 400)
        func box(at z: Double, depth: Double = 1) -> Mesh {
            var mesh = Mesh.box(width: 1, height: 1, depth: depth)
            mesh.positions = mesh.positions.map { $0 + Vector3(0.2, 0.3, z) }
            return mesh
        }
        func paths(_ mesh: Mesh, _ camera: Camera3D) -> LineDrawing {
            LineDrawing(of: [mesh], camera: camera, size: size)
        }
        let flat = Camera3D.orthographic(eye: .zero, target: Vector3(0, 0, -1), height: 8, near: 0.1, far: 10)
        let lens = Camera3D.perspective(eye: .zero, target: Vector3(0, 0, -1), near: 0.1, far: 10)
        for (name, camera) in [("flat", flat), ("perspective", lens)] {
            #expect(!paths(box(at: -5), camera).paths.isEmpty, "\(name): in front")
            #expect(paths(box(at: 5), camera).paths.isEmpty, "\(name): behind the camera")
            #expect(paths(box(at: -15), camera).paths.isEmpty, "\(name): past the far plane")
            let across = paths(box(at: -10, depth: 4), camera)
            #expect(!across.paths.isEmpty, "\(name): across the far plane")
        }
        // The far end of a solid that crosses the far plane is not drawn, so a
        // box across it has fewer lines than the whole box through a longer range.
        func length(_ drawing: LineDrawing) -> Double {
            var sum = 0.0
            for path in drawing.paths + drawing.hidden {
                var points = path.points
                if path.isClosed, let first = points.first { points.append(first) }
                for (from, to) in zip(points, points.dropFirst()) { sum += from.distance(to: to) }
            }
            return sum
        }
        var longer = lens; longer.far = 100
        #expect(length(paths(box(at: -10, depth: 4), lens)) < length(paths(box(at: -10, depth: 4), longer)) * 0.95)
    }

    /// Something wholly outside the clip range hides nothing.
    @Test func aSolidNearerThanTheNearPlaneHidesNothing() {
        func box(_ width: Double, at z: Double) -> Mesh {
            var mesh = Mesh.box(width: width, height: width, depth: 0.2)
            mesh.positions = mesh.positions.map { $0 + Vector3(0, 0, z) }
            return mesh
        }
        for camera in [Camera3D.perspective(eye: .zero, target: Vector3(0, 0, -1), near: 2, far: 50),
                       .orthographic(eye: .zero, target: Vector3(0, 0, -1), height: 8, near: 2, far: 50)] {
            let alone = LineDrawing(of: [box(1, at: -6)], camera: camera, size: Vector2(400, 400))
            let behindAWall = LineDrawing(of: [box(3, at: -1), box(1, at: -6)], camera: camera, size: Vector2(400, 400))
            #expect(behindAWall.paths.count == alone.paths.count)
            #expect(behindAWall.hidden.count == alone.hidden.count)
        }
    }

    // MARK: Files

    private func roundTrip(_ camera: Camera3D, _ nodes: [SceneNode] = []) throws -> Camera3D {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("camera-frame-\(UUID().uuidString).usda")
        defer { try? FileManager.default.removeItem(at: url) }
        try Scene(nodes: nodes, cameras: [camera]).write(to: url)
        return try #require(try Scene(contentsOf: url).camera)
    }

    @Test func aCameraComesBackFromAFileTheRightWayUp() throws {
        for (name, camera) in [("ordinary", Camera3D.orbiting(radius: 10, azimuth: 0.4, elevation: 0.3)),
                               ("a hair off the top", .orbiting(radius: 10, elevation: .pi / 2 - 0.01)),
                               ("a hair off the bottom", .orbiting(radius: 10, azimuth: 1, elevation: -.pi / 2 + 0.01)),
                               ("straight down", .perspective(eye: Vector3(0, 10, 0))),
                               ("rolled", .perspective(eye: Vector3(0, 0, 10), up: Vector3(1, 1, 0)))] {
            let back = try roundTrip(camera)
            #expect(back.basis.up.dot(camera.basis.up) > 0.9999, "\(name): up was \(camera.basis.up), is \(back.basis.up)")
            #expect(back.basis.back.dot(camera.basis.back) > 0.9999, "\(name)")
        }
    }

    /// A flat camera whose near plane stands behind it still looks the way it
    /// looked, whatever stands behind it.
    @Test func aFlatCameraWithANearPlaneBehindItKeepsItsAim() throws {
        let camera = Camera3D.orthographic(eye: .zero, target: Vector3(0, 0, -5), height: 6, near: -2, far: 8)
        var box = SceneNode(name: "box")
        box.mesh = Mesh.box(width: 1, height: 1, depth: 1)
        var behind = box
        behind.mesh!.positions = behind.mesh!.positions.map { $0 + Vector3(0, 0, 1) }
        for nodes in [[], [box], [behind]] {
            let back = try roundTrip(camera, nodes)
            #expect(abs(simd_determinant(back.viewMatrix) - 1) < 1e-4)
            #expect(back.basis.back.dot(camera.basis.back) > 0.9999, "it looks \(back.basis.back * -1)")
        }
    }

    /// A lens whose middle is off to one side is still off to that side. Its pixels
    /// are square, since a film back has the one focal length.
    @Test func aMeasuredLensComesBackFromAFileOffCenter() throws {
        let sketch = Sketch()
        sketch.width = 800; sketch.height = 400
        var lens = Camera3D.intrinsic(CameraIntrinsics(fx: 500, fy: 500, cx: 260, cy: 200, width: 640, height: 480))
        lens.target = Vector3(0, 0, -5)
        let back = try roundTrip(lens)
        for world in [Vector3(0, 0, -5), Vector3(1, 0.4, -3), Vector3(-0.5, -0.7, -8)] {
            sketch.camera(lens)
            let before = try #require(sketch.project(world))
            sketch.camera(back)
            let after = try #require(sketch.project(world))
            #expect(before.distance(to: after) < 0.05, "\(before) came back as \(after)")
        }
    }

    /// A lens past a full turn can only have been meant in degrees, and the picture
    /// is the one those degrees give.
    @Test func aLensGivenInDegreesDrawsThoseDegrees() throws {
        let size = Vector2(800, 600), point = Vector3(0.7, 0.4, -1)
        for degrees in [35.0, 60, 90] {
            let meant = Camera3D.perspective(eye: Vector3(0, 1, 6), fieldOfView: degrees * .pi / 180)
            let given = Camera3D.perspective(eye: Vector3(0, 1, 6), fieldOfView: degrees)
            let a = try #require(meant.canvasPoint(of: point, in: size)), b = try #require(given.canvasPoint(of: point, in: size))
            #expect(a.distance(to: b) < 1e-6)
        }
    }

    /// A face lying on the near plane itself hides what is behind it, whichever way
    /// its depth rounds across it.
    @Test func aFaceOnTheNearPlaneHidesWhatIsBehindIt() {
        let size = Vector2(400, 400)
        let camera = Camera3D.orthographic(eye: .zero, target: Vector3(0, 0, -1), height: 4, near: 0.1, far: 10)
        let face = Mesh.plane(width: 3, depth: 3).transformed(by: MeshInstance(position: Vector3(0.1, 0.07, -0.1),
                                                                              rotation: .aboutX(.pi / 2)))
        let behind = Mesh.box(size: 1).transformed(by: MeshInstance(position: Vector3(0.1, 0.07, -3)))
        let drawing = LineDrawing(of: [face, behind], camera: camera, size: size)
        for path in drawing.paths {
            for point in path.points {
                let x = abs(point.x - 210), y = abs(point.y - 193)
                #expect(max(x, y) > 100, "a line of the box behind shows at \(point)")
            }
        }
        // The face's own outline is there: three units of four, all the way around.
        let drawn = drawing.paths.reduce(0.0) { sum, path in
            let next = path.points.dropFirst() + (path.isClosed ? path.points.prefix(1) : [])
            return sum + zip(path.points, next).reduce(0) { $0 + $1.0.distance(to: $1.1) }
        }
        #expect(drawn > 1190, "the outline is \(drawn) long")
    }

    /// An edge that runs through a near plane a hair from the eye is cut there, and
    /// the rest of it is drawn.
    @Test func anEdgeThroughANearPlaneAtTheEyeIsDrawn() {
        let camera = Camera3D.perspective(eye: .zero, target: Vector3(0, 0, -1), near: 1e-6, far: 10)
        let sliver = Mesh(positions: [Vector3(4e-7, 0, 1), Vector3(0, 0, -1), Vector3(0.3, 0.2, -1)], indices: [0, 1, 2])
        let drawing = LineDrawing(of: [sliver], camera: camera, size: Vector2(400, 400))
        // At the plane the edge is 2e-7 to the right and 1e-6 ahead, 69 points across;
        // from there it runs level to the middle. No other edge ends near that place.
        let end = Vector2(200 + 0.2 * 200 / tan(.pi / 6), 200)
        let nearest = drawing.paths.flatMap(\.points).map { $0.distance(to: end) }.min() ?? .infinity
        #expect(nearest < 1, "the nearest end stands \(nearest) from where the plane cuts it")
    }

    // MARK: What a file says

    /// The slides a file holds, read from the text: the window of an off-center lens
    /// is moved right for a middle that is left of the picture's, and down for one
    /// above it, and an eye of a stereo pair slides its own besides.
    @Test func aFileSaysWhichWayTheWindowSlid() throws {
        func written(_ camera: Camera3D) throws -> (focal: Double, across: Double, x: Double, y: Double) {
            let url = FileManager.default.temporaryDirectory.appendingPathComponent("slide-\(UUID().uuidString).usda")
            defer { try? FileManager.default.removeItem(at: url) }
            try Scene(nodes: [], cameras: [camera]).write(to: url)
            let text = try String(contentsOf: url, encoding: .utf8)
            func number(_ name: String) -> Double {
                guard let line = text.split(separator: "\n").first(where: { $0.contains(" \(name) = ") }) else { return 0 }
                return Double(line.split(separator: "=")[1].trimmingCharacters(in: .whitespaces)) ?? .nan
            }
            return (number("focalLength"), number("horizontalAperture"),
                    number("horizontalApertureOffset"), number("verticalApertureOffset"))
        }
        // The middle 60 pixels left of the picture's and 40 above it, on a film back
        // 15.2908 high for 480 pixels.
        var lens = Camera3D.intrinsic(CameraIntrinsics(fx: 500, fy: 500, cx: 260, cy: 200, width: 640, height: 480))
        lens.target = Vector3(0, 0, -5)
        let perPixel = 15.2908 / 480
        let file = try written(lens)
        #expect(abs(file.x - 60 * perPixel) < 1e-4, "across \(file.x)")
        #expect(abs(file.y + 40 * perPixel) < 1e-4, "down \(file.y)")

        // The right eye stands to the right, so its window slides back to the left.
        let plain = Camera3D.perspective(eye: Vector3(0, 0, 5))
        for (name, middle) in [("plain", plain), ("measured", lens)] {
            let whole = try written(middle), eye = try written(middle.stereoEye(.right, interocular: 0.2, convergence: 5))
            #expect(abs((eye.x - whole.x) + eye.focal * 0.1 / 5) < 1e-4, "\(name): \(whole.x) became \(eye.x)")
        }
    }

    /// A stereo eye draws the same picture after a trip through a file, on a canvas
    /// of any shape, with a vanishing point or without.
    @Test(arguments: [Vector2(800, 400), Vector2(200, 500)])
    func aStereoEyeComesBackFromAFile(_ size: Vector2) throws {
        var lens = Camera3D.intrinsic(CameraIntrinsics(fx: 500, fy: 500, cx: 260, cy: 200, width: 640, height: 480))
        lens.target = Vector3(0, 0, -5)
        // Its middle a two-hundredth of a pixel off, and still a measured lens.
        var almost = Camera3D.intrinsic(CameraIntrinsics(fx: 500, fy: 500, cx: 319.995, cy: 240, width: 640, height: 480))
        almost.target = Vector3(0, 0, -5)
        for middle in [lens, almost, Camera3D.perspective(eye: Vector3(0, 0, 5), target: .zero),
                       .orthographic(eye: Vector3(0, 0, 5), target: .zero, height: 6)] {
            let eye = middle.stereoEye(.right, interocular: 0.2, convergence: 5), back = try roundTrip(eye)
            for point in [Vector3(0.2, 0.1, -5), Vector3(-0.4, 0.5, -9)] {
                let before = try #require(eye.canvasPoint(of: point, in: size)), after = try #require(back.canvasPoint(of: point, in: size))
                #expect(before.distance(to: after) < 0.05, "\(before) came back as \(after)")
            }
        }
        let kept = try #require(try roundTrip(almost.stereoEye(.right, interocular: 0.2, convergence: 5)).measuredLens)
        #expect(abs(kept.cx / Double(kept.width) - 319.995 / 640) < 1e-6, "the middle came back at \(kept.cx / Double(kept.width))")
        // Through a long lens the lean is thousands of film backs wide, and what its
        // rounding leaves is no reason to take a plain lens for a measured one.
        let long = Camera3D.perspective(eye: Vector3(0, 0, 5), fieldOfView: 2 * atan(15.2908 / 50_000))
        #expect(try roundTrip(long.stereoEye(.right, interocular: 2, convergence: 3)).measuredLens == nil)
    }

    /// A near plane a millionth of a unit out, a lens a quarter of a degree wide, and a
    /// measured lens with its middle in the middle all come back as they went.
    @Test func aFileKeepsTheNumbersItWasGiven() throws {
        let close = try roundTrip(.perspective(eye: Vector3(0, 0, 5), near: 1e-6, far: 1e-5))
        #expect(abs(close.near - 1e-6) < 1e-12 && abs(close.far - 1e-5) < 1e-11, "\(close.near) to \(close.far)")
        guard case .perspective(let narrow) = try roundTrip(.perspective(eye: Vector3(0, 0, 5), fieldOfView: 0.005)).projection else {
            Issue.record("the plain lens came back another kind"); return
        }
        #expect(abs(narrow - 0.005) < 1e-8, "0.005 came back as \(narrow)")
        let middle = try roundTrip(.intrinsic(CameraIntrinsics(fx: 500, fy: 500, cx: 320, cy: 240, width: 640, height: 480)))
        let lens = try #require(middle.measuredLens, "the measured lens came back a plain one")
        #expect(abs(lens.fx / Double(lens.width) - 500.0 / 640) < 1e-5 && abs(lens.cx / Double(lens.width) - 0.5) < 1e-5)
    }

    // MARK: What reads the lens besides the picture

    /// The depth effects rebuild where each pixel was, so they have to read the
    /// lens the layer was drawn through: fitted into the layer's shape, and leaned
    /// for one eye of a pair.
    @Test func theDepthEffectsRebuildWhatTheLensDrew() throws {
        let measured = Camera3D.intrinsic(CameraIntrinsics(fx: 500, fy: 480, cx: 260, cy: 200, width: 640, height: 480))
        let plain = Camera3D.perspective(eye: Vector3(1, 2, 6), target: Vector3(0, 0.5, 0), near: 0.5, far: 40)
        let cameras: [(String, Camera3D)] = [
            ("plain", plain), ("measured", measured),
            ("an eye", plain.stereoEye(.left, interocular: 0.4, convergence: 5)),
        ]
        for (name, camera) in cameras {
            for (w, h) in [(640, 480), (900, 300), (200, 500)] {
                let pack = DepthReconstruction(camera: camera, pixelWidth: w, pixelHeight: h)
                for ahead in [1.0, 3, 12] {
                    let point = camera.eye + camera.basis.right * 0.2 - camera.basis.up * 0.3 - camera.basis.back * ahead
                    let place = try #require(camera.canvasPoint(of: point, in: Vector2(Double(w), Double(h))))
                    let u = place.x / Double(w), v = place.y / Double(h)
                    let x = (u - Double(pack.principalX)) * 2 * Double(pack.tanHalfFovX) * ahead
                    let y = (Double(pack.principalY) - v) * 2 * Double(pack.tanHalfFovY) * ahead
                    #expect(abs(x - 0.2) < 1e-4 && abs(y + 0.3) < 1e-4,
                            "\(name) at \(w) by \(h), \(ahead) ahead: (0.2, -0.3) came back as (\(x), \(y))")
                }
            }
        }
    }

    #if os(macOS)
    /// Looking straight down an axis its two dots sit on one spot of the window's
    /// axis widget. A click there asks for the side that is drawn on top.
    @Test func aClickOnTwoDotsAsksForTheNearerOne() {
        typealias Dot = AxisWidget.ProjectedAxis
        func dot(_ view: CameraView, _ x: Double, _ near: Double) -> Dot {
            Dot(view: view, color: .red, isPositive: true, point: CGPoint(x: x, y: 39), near: near, radius: 4)
        }
        let axes = [dot(.back, 39, 0), dot(.left, 10, 0.5), dot(.front, 39, 1)]
        #expect(AxisWidget.nearestAxis(to: CGPoint(x: 39, y: 39), in: axes) == .front)
        #expect(AxisWidget.nearestAxis(to: CGPoint(x: 40, y: 38), in: axes) == .front)
        #expect(AxisWidget.nearestAxis(to: CGPoint(x: 11, y: 39), in: axes) == .left)
        #expect(AxisWidget.nearestAxis(to: CGPoint(x: 70, y: 70), in: axes) == nil)
    }
    #endif
}
