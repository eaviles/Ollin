import Foundation
import Testing
@testable import Ollin
@testable import OllinPhysics

/// A body picked up through the camera stays under the cursor at the depth it was
/// picked up at, whatever lens is looking.
@MainActor
struct GrabThroughCameraTests {

    private func sketch(_ camera: Camera3D) -> Sketch {
        let sketch = Sketch()
        sketch.width = 600; sketch.height = 600
        sketch.camera(camera)
        return sketch
    }

    /// Held still, a grip does not move the body. A flat camera that draws behind
    /// itself starts its rays back there, and the depth is still the eye's.
    @Test func aGripHeldStillMovesNothing() throws {
        let place = Vector3(0.4, 0.3, -3)
        for (name, camera) in [
            ("perspective", Camera3D.perspective(eye: .zero, target: Vector3(0, 0, -1))),
            ("flat", .orthographic(eye: .zero, target: Vector3(0, 0, -1), height: 6)),
            ("flat, drawing behind itself", .orthographic(eye: .zero, target: Vector3(0, 0, -1), height: 6, near: -2, far: 20)),
        ] {
            let world = World3D()
            _ = try world.addBody(.sphere(radius: 0.5), at: place)
            let sketch = sketch(camera)
            let cursor = try #require(sketch.project(place), "\(name)")
            let held = try #require(sketch.body(under: cursor, in: world), "\(name)").point
            let grip = try #require(sketch.grabBody(at: cursor, in: world), "\(name)")
            sketch.dragGrab(grip, to: cursor)
            #expect((grip.target - held).length < 1e-4, "\(name): \(held) went to \(grip.target)")
        }
    }

    /// The cursor reaches whatever is drawn, out to the far plane in the corners of
    /// the canvas as well as in its middle.
    @Test func theCursorReachesTheFarPlaneInTheCorners() throws {
        let world = World3D()
        let place = Vector3(6, 6, -9.4)
        let ball = try world.addBody(.sphere(radius: 0.5), at: place)
        let sketch = sketch(.perspective(eye: .zero, target: Vector3(0, 0, -1), fieldOfView: 1.6, near: 0.1, far: 10))
        let cursor = try #require(sketch.project(place))
        #expect(sketch.body(under: cursor, in: world)?.body === ball)
    }

    /// What stands nearer than the near plane is not in the picture, and does not
    /// answer for what is drawn behind it. One the plane cuts through still does.
    @Test func whatIsNotDrawnIsNotPicked() throws {
        let world = World3D()
        _ = try world.addBody(.sphere(radius: 0.3), at: Vector3(0, 0, -1), kind: .static)
        let seen = try world.addBody(.sphere(radius: 0.5), at: Vector3(0, 0, -5))
        for camera in [Camera3D.perspective(eye: .zero, target: Vector3(0, 0, -1), near: 2, far: 10),
                       .orthographic(eye: .zero, target: Vector3(0, 0, -1), height: 6, near: 2, far: 10)] {
            let found = try #require(sketch(camera).body(under: Vector2(300, 300), in: world))
            #expect(found.body === seen)
            #expect((found.point - Vector3(0, 0, -4.5)).length < 1e-3, "picked at \(found.point)")
        }
        let through = sketch(.perspective(eye: .zero, target: Vector3(0, 0, -1), near: 5, far: 10))
        #expect(through.body(under: Vector2(300, 300), in: world)?.body === seen)
    }

    /// A rope is found by its particles, and one nearer than the near plane does not
    /// stand in the way of the rope that is drawn.
    @Test func aRopeThatIsNotDrawnIsNotPicked() throws {
        let world = World3D()
        let across = (0...20).map { Vector3(Double($0 - 10) * 0.1, 0, 0) }
        _ = try world.addRope(through: across, at: Vector3(0, 0, -1))
        let seen = try world.addRope(through: across, at: Vector3(0, 0, -5))
        for camera in [Camera3D.perspective(eye: .zero, target: Vector3(0, 0, -1), near: 2, far: 10),
                       .orthographic(eye: .zero, target: Vector3(0, 0, -1), height: 6, near: 2, far: 10)] {
            let grip = try #require(sketch(camera).grabSoftBody(at: Vector2(300, 300), in: world))
            #expect(grip.body === seen)
        }
    }

    /// A rope behind something solid is hidden by it, and not in reach.
    @Test func aRopeBehindABallIsNotPicked() throws {
        let camera = Camera3D.perspective(eye: .zero, target: Vector3(0, 0, -1), near: 1, far: 10)
        let across = (0...20).map { Vector3(Double($0 - 10) * 0.1, 0, 0) }
        let world = World3D()
        _ = try world.addRope(through: across, at: Vector3(0, 0, -6))
        #expect(sketch(camera).grabSoftBody(at: Vector2(300, 300), in: world) != nil)
        _ = try world.addBody(.sphere(radius: 0.5), at: Vector3(0, 0, -3), kind: .static)
        #expect(sketch(camera).grabSoftBody(at: Vector2(300, 300), in: world) == nil)
    }

    /// A camera with no far plane picks at any distance, and says where to the same hair.
    @Test func aPickWithNoFarPlaneIsExact() throws {
        for (near, away) in [(1e-6, 25.0), (0.1, 25), (0.1, 900), (1, 7_700), (1, 13_311)] {
            let world = World3D()
            let ball = try world.addBody(.sphere(radius: 0.5), at: Vector3(0, 0, -away), kind: .static)
            _ = try world.addBody(.box(width: 20, height: 20, depth: 1), at: Vector3(0, 0, -away - 700), kind: .static)
            let camera = Camera3D.perspective(eye: .zero, target: Vector3(0, 0, -1), near: near, far: .infinity)
            let found = try #require(sketch(camera).body(under: Vector2(300, 300), in: world), "near \(near), \(away) away")
            #expect(found.body === ball)
            #expect(abs(found.point.z + away - 0.5) < 1e-3 + Double(Float(away).ulp), "near \(near), \(away) away: picked at \(found.point)")
        }
    }

    /// Seen at an angle it is the distance along the line of sight that says which is
    /// in front: a rope just behind a slab is nearer than that in depth.
    @Test func aRopeBehindASlantedSlabIsNotPicked() throws {
        let along = Vector3(0.8, 0, -0.6)
        let canvas = sketch(.perspective(eye: .zero, target: Vector3(0, 0, -1), fieldOfView: 2.2, near: 0.5, far: 10))
        let place = try #require(canvas.project(along))
        let world = World3D()
        _ = try world.addRope(through: (0...20).map { Vector3(0, Double($0 - 10) * 0.1, 0) }, at: along * 5.15, radius: 0.1)
        #expect(canvas.grabSoftBody(at: place, in: world) != nil)
        _ = try world.addBody(.box(width: 4, height: 4, depth: 0.02), at: along * 5.01, kind: .static,
                              rotated: atan2(along.x, along.z), axis: .unitY)
        #expect(canvas.grabSoftBody(at: place, in: world) == nil)
    }
}
