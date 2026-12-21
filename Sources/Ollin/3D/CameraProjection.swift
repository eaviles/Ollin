import Foundation
import simd

/// A camera's projection as the few numbers it is made of, in doubles: how much
/// the picture is scaled each way, and how far it is slid to one side.
///
/// A point `(x, y, z)` in the camera's own space (it looks down −z) lands at
///
///     perspective   ndc = ((scaleX · x + slideX · z) / −z, (scaleY · y + slideY · z) / −z)
///     flat          ndc = ( scaleX · x + slideX · z,        scaleY · y + slideY · z)
///
/// The projection matrix, the place a point is drawn at, and the ray back
/// through that place are all read from these four, so they cannot disagree:
/// an off-center lens, the fit of a picture into a canvas of another shape, and
/// the lean of one eye of a stereo pair are each already in them.
struct CameraLensTerms: Equatable, Sendable {
    var scaleX: Double
    var scaleY: Double
    var slideX: Double
    var slideY: Double
    /// No vanishing point: an orthographic camera.
    var isFlat: Bool
}

extension Camera3D {

    /// This camera's lens at a viewport of `aspect` (width over height).
    func lensTerms(aspect: Double) -> CameraLensTerms {
        let a = aspect > 0 && aspect.isFinite ? aspect : 1
        var terms: CameraLensTerms
        switch projection {
        case .perspective(let fieldOfView):
            let scale = 1 / tan(fieldOfView / 2)
            terms = CameraLensTerms(scaleX: scale / a, scaleY: scale, slideX: 0, slideY: 0, isFlat: false)
        case .orthographic(let height):
            terms = CameraLensTerms(scaleX: 2 / (height * a), scaleY: 2 / height, slideX: 0, slideY: 0, isFlat: true)
        case .intrinsic(let k):
            let w = Double(k.width), h = Double(k.height)
            terms = CameraLensTerms(scaleX: 2 * k.fx / w, scaleY: 2 * k.fy / h,
                                    slideX: 1 - 2 * k.cx / w, slideY: 2 * k.cy / h - 1, isFlat: false)
            // The lens covers its whole picture. Fit that picture into the
            // viewport with its proportion kept, the fit `drawDepthScene(_ frame:)`
            // gives the backdrop, so the two stay aligned.
            let picture = w / h
            if a > picture {
                terms.scaleX *= picture / a; terms.slideX *= picture / a
            } else {
                terms.scaleY *= a / picture; terms.slideY *= a / picture
            }
        }
        // One eye of a pair, having stepped sideways, leans back in so both
        // agree at the convergence distance (see `projectionMatrix(aspect:)`).
        if stereoLateral != 0, stereoConvergence > 0 {
            terms.slideX -= terms.scaleX * stereoLateral / stereoConvergence
        }
        return terms
    }
}

/// A camera made ready for one viewport: its axes and its lens worked out once,
/// for as many points and rays as a frame asks it about.
struct CameraProjector: Sendable {
    let size: Vector2
    private let eye: Vector3
    private let right: Vector3
    private let up: Vector3
    private let back: Vector3
    private let lens: CameraLensTerms
    /// How far behind the eye the camera still draws: 0, or an orthographic
    /// camera's near plane when that stands behind it.
    private let nearest: Double

    /// `nil` when the viewport has no size.
    init?(_ camera: Camera3D, size: Vector2) {
        guard size.x > 0, size.y > 0, size.x.isFinite, size.y.isFinite else { return nil }
        let camera = camera.drawable
        self.size = size
        eye = camera.eye
        (right, up, back) = camera.basis
        lens = camera.lensTerms(aspect: size.x / size.y)
        nearest = lens.isFlat ? min(camera.near, 0) : 0
    }

    /// Whether the camera has no vanishing point.
    var isFlat: Bool { lens.isFlat }

    /// How far down the way the camera looks a point is: the depth things are
    /// sorted by, negative behind the eye.
    func depth(of point: Vector3) -> Double { -(point - eye).dot(back) }

    /// Where a world point falls on the viewport (top-left origin), or `nil`
    /// when it is behind the camera.
    func place(of point: Vector3) -> Vector2? {
        guard let spot = spot(of: point), !lens.isFlat || spot.depth >= nearest else { return nil }
        return spot.place
    }

    /// Where a world point falls and how far ahead it is, for a flat camera behind
    /// the eye as well as ahead of it. `nil` where a point has no place at all.
    func spot(of point: Vector3) -> (place: Vector2, depth: Double)? {
        let d = point - eye
        let x = d.dot(right), y = d.dot(up), ahead = -d.dot(back)
        let ndcX: Double, ndcY: Double
        if lens.isFlat {
            ndcX = lens.scaleX * x - lens.slideX * ahead
            ndcY = lens.scaleY * y - lens.slideY * ahead
        } else {
            guard ahead > 0 else { return nil }
            ndcX = lens.scaleX * x / ahead - lens.slideX
            ndcY = lens.scaleY * y / ahead - lens.slideY
        }
        guard ndcX.isFinite, ndcY.isFinite else { return nil }
        return (Vector2((ndcX + 1) / 2 * size.x, (1 - ndcY) / 2 * size.y), ahead)
    }

    /// The ray through a place on the viewport, the inverse of `place(of:)`.
    func ray(through place: Vector2) -> Ray3 {
        let ndcX = 2 * (place.x / size.x) - 1
        let ndcY = 1 - 2 * (place.y / size.y)
        if lens.isFlat {
            // Parallel rays, tipped by a stereo eye's lean. Each starts on the
            // eye's plane, or as far behind it as the camera draws.
            let direction = back * -1 + right * (lens.slideX / lens.scaleX) + up * (lens.slideY / lens.scaleY)
            let onPlane = eye + right * (ndcX / lens.scaleX) + up * (ndcY / lens.scaleY)
            return Ray3(origin: nearest < 0 ? onPlane + direction * nearest : onPlane, direction: direction)
        }
        let direction = back * -1
            + right * ((ndcX + lens.slideX) / lens.scaleX)
            + up * ((ndcY + lens.slideY) / lens.scaleY)
        return Ray3(origin: eye, direction: direction)
    }
}

public extension Camera3D {

    /// Where a world point falls on a canvas of `size` seen through this camera
    /// (top-left origin, in the units of `size`), or `nil` when the point is
    /// behind the camera. The answer `project(_:)` gives for the camera in
    /// effect, for any camera and without a frame to be drawing.
    ///
    /// Behind is behind the eye. An orthographic camera whose `near` is negative
    /// draws that far back, and answers for it. A place is not a promise that
    /// the point is seen: it can be off the canvas, nearer than `near`, past
    /// `far`, or hidden by something.
    func canvasPoint(of point: Vector3, in size: Vector2) -> Vector2? {
        CameraProjector(self, size: size)?.place(of: point)
    }

    /// The ray through a point of a canvas of `size` seen through this camera,
    /// with its origin and a unit direction: the inverse of
    /// `canvasPoint(of:in:)`, and the answer `cameraRay(through:)` gives for the
    /// camera in effect. `nil` when `size` is empty.
    func ray(through canvasPoint: Vector2, in size: Vector2) -> Ray3? {
        CameraProjector(self, size: size)?.ray(through: canvasPoint)
    }
}

// MARK: - Numbers nothing can be drawn through

private extension Vector3 {
    var isFinite: Bool { x.isFinite && y.isFinite && z.isFinite }
}

extension Camera3D {

    /// This camera with any number nothing could be drawn through replaced by the
    /// nearest one that can be, and a note saying which. A camera with nothing
    /// wrong comes back as it is.
    ///
    /// The frame's camera goes through here as it is set, so the picture, the
    /// depth effects, and the places and rays a sketch asks for all read one lens
    /// and one clip range.
    var drawable: Camera3D {
        guard !isDrawable else { return self }
        var camera = self
        camera.repairPose()
        camera.repairLens()
        camera.repairClip()
        return camera
    }

    private var isDrawable: Bool {
        guard eye.isFinite, target.isFinite, up.isFinite, near.isFinite, far.isFinite else { return false }
        switch projection {
        case .perspective(let fieldOfView):
            guard fieldOfView > 0, fieldOfView < .pi else { return false }
        case .orthographic(let height):
            return height > 0 && height.isFinite && Self.isRange(near, far)
        case .intrinsic(let k):
            guard Self.isLens(k) else { return false }
        }
        return near > 0 && Self.isRange(near, far)
    }

    /// Whether single precision, which is what the GPU reads, can tell the depths
    /// between the two planes apart. Eight of its steps is what it takes: closer
    /// together, the rounding of the projection alone puts something standing halfway
    /// between them outside the range.
    private static func isRange(_ near: Double, _ far: Double) -> Bool {
        let n = Float(near), f = Float(far)
        return n.isFinite && f.isFinite && f - n >= 8 * max(n.ulp, f.ulp)
    }

    private static func isLens(_ k: CameraIntrinsics) -> Bool {
        k.width > 0 && k.height > 0 && k.fx != 0 && k.fy != 0
            && k.fx.isFinite && k.fy.isFinite && k.cx.isFinite && k.cy.isFinite
    }

    private mutating func repairPose() {
        guard !(eye.isFinite && target.isFinite && up.isFinite) else { return }
        Image.noteOnce("a camera's `eye`, `target`, or `up` holds something that is not a number; the camera looks at the origin from ten units away until it is one.",
                       key: "camera.pose")
        if !target.isFinite { target = .zero }
        if !eye.isFinite { eye = target + Vector3(0, 0, 10) }
        if !up.isFinite { up = .unitY }
    }

    private mutating func repairLens() {
        switch projection {
        case .perspective(let fieldOfView):
            guard !(fieldOfView > 0 && fieldOfView < .pi) else { return }
            // Past a full turn it is no angle in radians at all, and the one thing
            // it can be is degrees: held at the widest lens instead, the scene
            // would be a speck in the middle of the canvas.
            let isDegrees = fieldOfView.isFinite && fieldOfView > Double.tau
            let asked = isDegrees ? fieldOfView * .pi / 180 : fieldOfView
            let held = asked.isFinite ? min(max(asked, 1e-4), .pi - 0.01) : .pi / 3
            Image.noteOnce(isDegrees
                ? "a camera's `fieldOfView` is in radians, and \(fieldOfView) was given; it was read as degrees. Write `.degrees(\(fieldOfView))`."
                : "a camera's `fieldOfView` is an angle in radians between 0 and pi, and \(fieldOfView) was given; \(held) was used.",
                           key: "camera.fieldOfView")
            projection = .perspective(fieldOfView: held)
        case .orthographic(let height):
            guard !(height > 0 && height.isFinite) else { return }
            // Below zero the frame is as tall the other way; at zero it is a
            // frame of almost nothing; and where there is no number at all, the
            // frame a plain lens would give its target.
            let distance = max(eye.distance(to: target), 1e-3)
            let held = height.isFinite ? max(abs(height), 1e-6) : 2 * distance * tan(.pi / 6)
            Image.noteOnce("an orthographic camera frames a `height` above 0, and \(height) was given; \(held) was used.",
                           key: "camera.height")
            projection = .orthographic(height: held)
        case .intrinsic(let k):
            guard !Self.isLens(k) else { return }
            Image.noteOnce("a camera's intrinsics need a picture size above 0 and focal lengths other than 0, and \(k.width) by \(k.height) with fx \(k.fx), fy \(k.fy) was given; a plain lens was used.",
                           key: "camera.intrinsics")
            projection = .perspective(fieldOfView: .pi / 3)
        }
    }

    private mutating func repairClip() {
        let asked = (near, far)
        // Each distance is made one that can be used before the two are compared: a
        // `far` of 0 is a distance that was never meant, not the nearer of the pair.
        if case .orthographic(let height) = projection {
            if far == .infinity { far = endlessFar }
            if near == -.infinity { near = min(far.isFinite ? far : 0, 0) - flatReach(height) }
            if !near.isFinite { near = far.isFinite ? min(0.1, far - 1000) : 0.1 }
            if !far.isFinite { far = near + 1000 }
        } else {
            let hasNear = near > 0 && near.isFinite, hasFar = far > 0
            // A near plane at the eye leaves every depth the same. The one used is
            // a ten-thousandth of the way to the far plane, a hundredth of a unit
            // at most.
            if !hasNear { near = hasFar && far.isFinite ? min(0.01, far * 1e-4) : 0.01 }
            if !hasFar { far = max(near * 1e4, 1000) }
            if far == .infinity { far = endlessFar }
        }
        if near > far { (near, far) = (far, near) }
        if !Self.isRange(near, far) { far = near + max(1000, abs(near)) }
        if asked.1 == .infinity { farIsStandIn = true }
        guard asked.0 != near || asked.1 != far else { return }
        // An unbounded far plane is a request that was met, not a mistake.
        if asked.1 == .infinity, asked.0 == near { return }
        Image.noteOnce("a camera needs `near` below `far`\(isFlat ? "" : ", and above 0"), and \(asked.0) to \(asked.1) was given; \(near) to \(far) was used.",
                       key: "camera.clip")
    }

    /// Where a camera asked for no far plane has its plane all the same.
    ///
    /// A perspective has it farther out than anything is placed. That costs nothing:
    /// the depth that is drawn gives every distance the same share of its steps,
    /// however far the last one is.
    ///
    /// A flat camera has it a thousand times as far out as the frame is tall, or as
    /// the target stands. Its depth steps evenly from one plane to the other, some
    /// sixteen million of them, so a plane farther out than the scene could need takes
    /// the order of two surfaces close together.
    private var endlessFar: Double {
        guard case .orthographic(let height) = projection else { return max(near, 1) * 1e10 }
        return max(near.isFinite ? near : 0, 0) + flatReach(height)
    }
    private func flatReach(_ height: Double) -> Double { 1e3 * max(height, eye.distance(to: target)) }

    /// Whether this camera was asked for no far plane.
    var hasNoFarPlane: Bool { drawable.farIsStandIn }

    /// How far what is *measured* along the view goes: a layer's depth, which is a
    /// share of the way there, and the light marched through the air. It is the far
    /// plane, or for a perspective with none a thousand times as far as its target
    /// stands, since a share of an endless way is nothing and a step along one skips
    /// the scene.
    var measuredFar: Double {
        let camera = drawable
        guard !camera.isFlat, camera.farIsStandIn else { return camera.far }
        let distance = camera.eye.distance(to: camera.target)
        return min(camera.far, camera.near + 1e3 * max(distance > 0 ? distance : 1, camera.near))
    }

    /// Whether this camera has no vanishing point.
    var isFlat: Bool { if case .orthographic = projection { true } else { false } }
}
