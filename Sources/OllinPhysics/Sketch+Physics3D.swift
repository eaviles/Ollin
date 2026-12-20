import Foundation
import Ollin
internal import CJolt

// Drawing and mouse sugar for `World3D`: pose the transform stack from a body,
// and grab bodies through the camera with the cursor. All of it is built on the
// public core surface (`withState`, the 3D transforms, `activeCamera`), so
// exports, batches, and every renderer rule apply with no new machinery.
private extension Camera3D {

    /// How far ahead of the eye a point is, along the way the camera looks.
    func viewDepth(of point: Vector3) -> Double { -(point - eye).dot(basis.back) }

    /// Where a line of sight reaches `depth`. It is measured from the eye, and a
    /// flat camera that draws behind itself starts its rays back there.
    func place(on ray: Ray3, atDepth depth: Double) -> Vector3? {
        let along = -ray.direction.dot(basis.back)
        guard along > 1e-6 else { return nil }
        return ray.origin + ray.direction * ((depth - viewDepth(of: ray.origin)) / along)
    }

    /// The stretch of a line of sight the camera draws: from its near plane, since
    /// nothing nearer is in the picture, to its far one.
    func drawn(of ray: Ray3) -> (from: Vector3, to: Vector3)? {
        guard let from = place(on: ray, atDepth: near), let to = place(on: ray, atDepth: far) else { return nil }
        return (from, to)
    }
}

private extension World3D {
    /// The first thing on a line of sight, and where. The solver answers in single
    /// precision as a share of the whole line, which on one as long as a camera with no
    /// far plane draws is a unit either way; asked again close to the answer, it is exact.
    func firstHit(from: Vector3, to: Vector3) -> Hit3D? {
        guard let hit = raycast(from: from, to: to) else { return nil }
        let length = (to - from).length
        guard length > 1000 else { return hit }
        let around = (to - from) * (1e-6 + 1 / length)
        let along = (hit.point - from).dot(around) > around.lengthSquared ? hit.point - around : from
        return raycast(from: along, to: hit.point + around) ?? hit
    }
}

extension Sketch {

    /// Run `draw` with the 3D transform stack moved to `body`'s pose, so the
    /// block draws in the body's local space:
    ///
    /// ```swift
    /// withBody(box) { drawBox(width: 1, height: 1, depth: 1) }
    /// ```
    public func withBody(_ body: Body3D, _ draw: () -> Void) {
        let position = body.position
        let rotation = body.rotation
        withState {
            translate(position)
            if rotation != .identity { rotate(rotation) }
            draw()
        }
    }

    /// Run `draw` with the 3D transform stack moved to `character`'s feet and
    /// turned to its `facing`, so the block draws a figure standing on the
    /// ground at the origin:
    ///
    /// ```swift
    /// withCharacter(walker) {
    ///     translate(0, 0.9, 0)                 // the capsule's middle
    ///     drawCapsule(radius: 0.3, height: 1.2)
    /// }
    /// ```
    public func withCharacter(_ character: Character3D, _ draw: () -> Void) {
        withState {
            translate(character.position)
            if character.facing != 0 { rotate(character.facing, axis: .unitY) }
            draw()
        }
    }

    /// Run `draw` with the 3D transform stack moved to `wheel`'s pose, so the
    /// block draws in the wheel's local space: steered, spinning, and moving with
    /// its suspension. A tire modeled as a cylinder along +y lands right:
    ///
    /// ```swift
    /// for wheel in car.wheels {
    ///     withWheel(wheel) { drawCylinder(radius: wheel.radius, height: wheel.width) }
    /// }
    /// ```
    public func withWheel(_ wheel: Wheel3D, _ draw: () -> Void) {
        withState {
            translate(wheel.center)
            let rotation = wheel.rotation
            if rotation != .identity { rotate(rotation) }
            draw()
        }
    }

    /// Run `draw` with the 3D transform stack moved to a ragdoll limb's fitted
    /// *shape*: its body's pose, then the offset and turn that put the capsule
    /// on the bone. A capsule modeled along +y lands exactly where the solver
    /// thinks the limb is, which is how a figure's collision shapes are drawn
    /// beside the mesh they carry:
    ///
    /// ```swift
    /// for limb in ragdoll.limbs {
    ///     withLimb(limb) {
    ///         if case .capsule(let height, let radius) = limb.collider {
    ///             drawCapsule(radius: radius, height: height)
    ///         }
    ///     }
    /// }
    /// ```
    public func withLimb(_ limb: Ragdoll3D.Limb, _ draw: () -> Void) {
        withBody(limb.body) {
            translate(limb.shapeCenter)
            if abs(limb.shapeAngle) > 1e-9 { rotate(limb.shapeAngle, axis: limb.shapeAxis) }
            draw()
        }
    }

    /// Run `draw` with the 3D transform stack standing in the middle of one of
    /// a rope's segments, turned so that **+y runs along the rope**, which is
    /// the axis Ollin's cylinders, capsules, and cones stand on. So a primitive
    /// drawn inside the block lies along the rope with no turning of its own,
    /// and anything else attached to the rope is placed the same way a rigid body is
    /// by `withBody(_:)`:
    ///
    /// ```swift
    /// for segment in vine.segments where segment.index % 3 == 0 {
    ///     withSegment(segment) {
    ///         translate(0, 0, 0.12)
    ///         drawSphere(radius: 0.06)     // a leaf, carried and twisted by the stem
    ///     }
    /// }
    /// ```
    ///
    /// The turn is the rod's own, not one worked out from the neighboring
    /// points, so it carries the rope's twist as well as its bend.
    public func withSegment(_ segment: RopeSegment3D, _ draw: () -> Void) {
        let q = segment.rotation.normalized
        let w = max(-1, min(1, q.real))
        let angle = 2 * acos(w)
        let s = (1 - w * w).squareRoot()
        withState {
            translate(segment.center)
            if s > 1e-6 {
                rotate(angle, axis: Vector3(q.imag.x / s, q.imag.y / s, q.imag.z / s))
            }
            draw()
        }
    }

    /// Draw a soft body's simulated surface.
    ///
    /// Unlike `withBody(_:)`, which moves the transform stack to a rigid body's
    /// pose and lets the sketch draw whatever it likes there, a soft body *is*
    /// its mesh: the simulation's answer arrives already in world space, so
    /// this draws it where it is, under the current fill, stroke, and material.
    ///
    /// ```swift
    /// fill(.crimson)
    /// material(.dielectric(roughness: 0.6))
    /// drawSoftBody(cloth)
    /// ```
    public func drawSoftBody(_ softBody: SoftBody3D) {
        drawMesh(softBody.mesh)
    }

    /// A hold on one particle of a soft body, from `grabSoftBody(at:in:)`.
    public struct SoftGrip {
        /// The body being held.
        public let body: SoftBody3D
        /// Which of its source mesh's vertices is in hand.
        public let vertex: Int
        /// Whether that particle was already pinned before it was picked up, so
        /// letting go can put it back the way it was.
        let wasPinned: Bool
        /// How deep into the view the grip sits, so dragging moves it in the
        /// plane through that point rather than toward the camera.
        let viewDepth: Double
    }

    /// Take hold of the nearest particle of the soft body under a canvas point.
    /// `nil` when the cursor is not on one.
    ///
    /// A soft body has no single pose to hang a joint from, so a grip is a
    /// *pinned particle* the sketch drives instead. Drag it with
    /// `dragSoftGrip(_:to:)` each frame and `releaseSoftGrip(_:)` to let go:
    ///
    /// ```swift
    /// var grip: SoftGrip?
    /// override func mousePressed() {
    ///     grip = grabSoftBody(at: Vector2(mouseX, mouseY), in: world)
    /// }
    /// override func mouseReleased() {
    ///     if let grip { releaseSoftGrip(grip) }
    ///     grip = nil
    /// }
    /// // in draw():
    /// if let grip { dragSoftGrip(grip, to: Vector2(mouseX, mouseY)) }
    /// ```
    public func grabSoftBody(at canvasPoint: Vector2, in world: World3D) -> SoftGrip? {
        guard let camera = activeCamera,
              let ray = cameraRay(through: canvasPoint), let sight = camera.drawn(of: ray) else {
            return nil
        }
        let hit = world.firstHit(from: sight.from, to: sight.to)
        if let hit, let soft = hit.body as? SoftBody3D,
           let vertex = soft.nearestVertex(to: hit.point) {
            return SoftGrip(body: soft, vertex: vertex, wasPinned: soft.isPinned(vertex),
                            viewDepth: camera.viewDepth(of: hit.point))
        }
        // A rope has no surface for a ray to strike, so nothing above can find
        // one. What the cursor means on a rope is still perfectly clear, so the
        // fallback is to take the nearest particle to the line of sight, within
        // the rope's own radius of it. One behind what the line did strike is hidden.
        let struck = hit.map { ($0.point - ray.origin).dot(ray.direction) } ?? .infinity
        var best: (rope: Rope3D, vertex: Int, point: Vector3, distance: Double)?
        for rope in world.softBodies.compactMap({ $0 as? Rope3D }) {
            for (index, point) in rope.particlePositions.enumerated() {
                let along = (point - ray.origin).dot(ray.direction)
                guard (camera.near...camera.far).contains(camera.viewDepth(of: point)),
                      along <= struck + rope.radius else { continue }
                let distance = (point - (ray.origin + ray.direction * along)).length
                guard distance <= max(rope.radius, 1e-6) * 3 else { continue }
                if best == nil || along < (best!.point - ray.origin).dot(ray.direction) {
                    best = (rope, index, point, distance)
                }
            }
        }
        guard let best else { return nil }
        return SoftGrip(body: best.rope, vertex: best.vertex,
                        wasPinned: best.rope.isPinned(best.vertex),
                        viewDepth: camera.viewDepth(of: best.point))
    }

    /// Drag a soft-body grip toward a canvas point, keeping the particle at the
    /// view depth where it was picked up.
    public func dragSoftGrip(_ grip: SoftGrip, to canvasPoint: Vector2) {
        guard let camera = activeCamera,
              let ray = cameraRay(through: canvasPoint) else {
            return
        }
        guard let place = camera.place(on: ray, atDepth: grip.viewDepth) else { return }
        grip.body.move(grip.vertex, to: place)
    }

    /// Let go of a soft-body grip. A particle that was free before it was picked
    /// up is handed back to the simulation; one that was already pinned stays
    /// pinned where the drag left it.
    public func releaseSoftGrip(_ grip: SoftGrip) {
        if !grip.wasPinned { grip.body.unpin(grip.vertex) }
    }

    /// The dynamic body under a canvas point, seen through the active camera,
    /// with the world point where the ray touched it. `nil` when nothing is
    /// there (or no camera is active). Use it to probe; use
    /// `grabBody(at:in:)` to pick up.
    public func body(under canvasPoint: Vector2, in world: World3D)
        -> (body: Body3D, point: Vector3)? {
        guard let camera = activeCamera,
              let ray = cameraRay(through: canvasPoint), let sight = camera.drawn(of: ray) else {
            return nil
        }
        // The ray sees everything the world holds, the ones kept out of
        // `bodies` included (a ragdoll's limbs, a character's stand-in, the
        // ground slab). A cloth in front of a crate answers for the crate: it
        // is what the cursor is on, and `grabSoftBody(at:in:)` is what takes
        // hold of one.
        guard let hit = world.firstHit(from: sight.from, to: sight.to),
              let body = hit.body as? Body3D else {
            return nil
        }
        return (body, hit.point)
    }

    /// Grab the body under a canvas point (through the active camera) and
    /// return the grab joint, or `nil` when the cursor isn't on a body. Drag
    /// with `dragGrab(_:to:)` each frame and `remove()` the joint to let go:
    ///
    /// ```swift
    /// var grabbed: Joint3D?
    /// override func mousePressed() {
    ///     grabbed = grabBody(at: Vector2(mouseX, mouseY), in: world)
    /// }
    /// override func mouseReleased() {
    ///     grabbed?.remove()
    ///     grabbed = nil
    /// }
    /// // in draw():
    /// if let grabbed { dragGrab(grabbed, to: Vector2(mouseX, mouseY)) }
    /// ```
    public func grabBody(at canvasPoint: Vector2, in world: World3D) -> Joint3D? {
        guard let camera = activeCamera,
              let hit = body(under: canvasPoint, in: world),
              hit.body.kind == .dynamic else {
            return nil
        }
        let joint = world.grab(hit.body, at: hit.point)
        // Remember how deep into the view the grip sits, so dragging moves the
        // body in the screen-parallel plane through the grab point.
        joint.grabViewDepth = camera.viewDepth(of: hit.point)
        return joint
    }

    /// Drag a grab joint (from `grabBody(at:in:)`) toward a canvas point,
    /// keeping the body at the view depth where it was grabbed.
    public func dragGrab(_ joint: Joint3D, to canvasPoint: Vector2) {
        guard let camera = activeCamera, let depth = joint.grabViewDepth,
              let ray = cameraRay(through: canvasPoint) else {
            return
        }
        guard let place = camera.place(on: ray, atDepth: depth) else { return }
        joint.target = place
    }

    /// Draw `collider` as the geometry it collides as, at the current
    /// transform: every case renders, so no body silently disappears the way a
    /// hand-written switch with a `default: break` lets it. Spheres, boxes,
    /// capsules, cylinders, cones, and tapered shapes draw as themselves; a
    /// `.mesh` draws its mesh and a `.heightfield` its terrain (built per
    /// call, so cache the mesh yourself when it is large); a `.compound`
    /// recurses through its parts at their own placements; a `.hull` marks its
    /// corners (a small sphere each), since the solid between them is the
    /// solver's to know. Takes the current fill and material like any draw.
    public func drawCollider(_ collider: Collider3D) {
        switch collider {
        case .sphere(let radius):
            drawSphere(radius: radius)
        case .box(let width, let height, let depth):
            drawBox(width: width, height: height, depth: depth)
        case .capsule(let height, let radius):
            drawCapsule(radius: radius, height: height)
        case .cylinder(let height, let radius):
            drawCylinder(radius: radius, height: height)
        case .cone(let height, let radius):
            drawCone(radius: radius, height: height)
        case .taperedCylinder(let height, let topRadius, let bottomRadius):
            drawMesh(.frustum(topRadius: topRadius, bottomRadius: bottomRadius,
                              height: height))
        case .taperedCapsule(let height, let topRadius, let bottomRadius):
            drawMesh(.frustum(topRadius: topRadius, bottomRadius: bottomRadius,
                              height: height))
            withState {
                translate(0, height / 2, 0)
                drawSphere(radius: topRadius)
            }
            withState {
                translate(0, -height / 2, 0)
                drawSphere(radius: bottomRadius)
            }
        case .hull(let corners):
            var extent = 0.0
            for c in corners { extent = max(extent, c.length) }
            let marker = max(0.02, extent * 0.06)
            for c in corners {
                withState {
                    translate(c)
                    drawSphere(radius: marker, segments: 12, rings: 6)
                }
            }
        case .mesh(let mesh):
            drawMesh(mesh)
        case .heightfield(let field, let width, let depth, let height):
            drawMesh(field.mesh(width: width, depth: depth, height: height))
        case .compound(let parts):
            for part in parts {
                withState {
                    translate(part.position)
                    if part.angle != 0 { rotate(part.angle, axis: part.axis) }
                    drawCollider(part.collider)
                }
            }
        }
    }

    /// Draw `body` where it is: `withBody` around `drawCollider`, so a whole
    /// world renders as one loop with no switch of its own.
    ///
    /// ```swift
    /// for body in world.bodies {
    ///     fill(body.userData as? Color ?? .white)
    ///     drawBody(body)
    /// }
    /// ```
    public func drawBody(_ body: Body3D) {
        withBody(body) {
            drawCollider(body.collider)
        }
    }

    /// Draw a tensegrity where its struts are now: each strut as its capsule
    /// body and each cable as a thin capsule of `cableRadius` between the live
    /// node positions, all in the current fill and material.
    ///
    /// ```swift
    /// fill(.white)
    /// material(.metal(roughness: 0.4))
    /// drawTensegrity(mast)
    /// ```
    ///
    /// For struts and cables in different colors, draw the struts with
    /// `drawBody(_:)` and the cables from `endpoints(of:)` yourself.
    public func drawTensegrity(_ tensegrity: Tensegrity3D, cableRadius: Double = 0.008) {
        for strut in tensegrity.struts { drawBody(strut) }
        let nodes = tensegrity.nodes
        for cable in tensegrity.source.cables {
            drawCapsule(from: nodes[cable.a], to: nodes[cable.b], radius: cableRadius,
                        segments: 8, rings: 3)
        }
    }

    /// Let the mouse pick up, drag, and drop the world's bodies: one call in
    /// `draw()`, replacing the grab-joint variable and the press and release
    /// overrides it needs by hand.
    ///
    /// ```swift
    /// override func draw() {
    ///     …
    ///     world.advance(by: deltaTime)
    ///     dragBodies(in: world)
    /// }
    /// ```
    ///
    /// While the button is down the body under the cursor is held on a grab
    /// joint and dragged in its own view-parallel plane; releasing lets go. A
    /// press that lands on nothing grabs nothing for that press (it does not
    /// keep trying as the cursor moves). The joint state lives on the world,
    /// so several worlds drag independently.
    public func dragBodies(in world: World3D) {
        if mouseIsPressed {
            if world.pointerGrab == nil, !world.pointerGrabAttempted {
                world.pointerGrab = grabBody(at: mouse, in: world)
                world.pointerGrabAttempted = true
            }
            if let joint = world.pointerGrab {
                dragGrab(joint, to: mouse)
            }
        } else {
            world.pointerGrab?.remove()
            world.pointerGrab = nil
            world.pointerGrabAttempted = false
        }
    }
}
