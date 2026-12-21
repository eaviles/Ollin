import Foundation
import simd
import COllinShaders

/// A camera for 3D drawing: an eye looking at a target, plus how it flattens
/// space onto the canvas (perspective or orthographic).
///
/// 2D is Ollin's default, and a 2D sketch never makes one of these. Setting a
/// camera — `camera(...)`, `perspective(...)`, or `ortho(...)` on a `Sketch` —
/// is what puts a frame into 3D: the renderer then allocates a depth buffer and
/// draws 3D geometry (a point cloud today) through this camera's view and
/// projection. Omit the camera and nothing changes; the 2D path is untouched.
///
/// World space is right-handed with **y up**: x runs right, y up, and the camera
/// looks down its local −z. Distances are in world units — whatever the geometry
/// uses (meters for a depth cloud, say). This is a different convention from the
/// 2D canvas (top-left origin, y-down, points); 3D geometry lives in its own
/// world space and reaches the screen through the camera, not the 2D mapping.
public struct Camera3D: Equatable, Sendable {

    /// How the camera flattens space onto the canvas.
    public enum Projection: Equatable, Sendable {
        /// Perspective: nearer is bigger, framed by a vertical field of view in
        /// radians (the full top-to-bottom angle).
        case perspective(fieldOfView: Double)
        /// Orthographic: no foreshortening, framing `height` world units tall.
        case orthographic(height: Double)
        /// A real camera's pinhole calibration: an off-axis perspective frustum
        /// built straight from `CameraIntrinsics` (focal length and principal
        /// point), so a depth feed's own lens drives the projection. This is what
        /// lets a drawn point cloud and a depth scene share one *metric* space — a
        /// point made by `CameraIntrinsics.unproject` reprojects to its own pixel.
        /// The intrinsics carry the picture's size, and that picture is fitted into
        /// the viewport with its proportion kept, so a canvas of another shape shows
        /// more of the scene at its sides or its top and bottom rather than
        /// stretching it. Build it with `Camera3D.intrinsic(_:)`.
        case intrinsic(CameraIntrinsics)
    }

    /// The camera position — where you look *from*.
    public var eye: Vector3
    /// The point the camera looks *at*.
    public var target: Vector3
    /// Which way is up for the camera (usually `.unitY`). When the camera looks
    /// straight along it there is nothing to take the picture's turn from, and the
    /// far side (−z) is drawn at the top looking down, the near side (+z) looking
    /// up, the way an orbit arrives there.
    public var up: Vector3
    /// The near clip distance; geometry nearer than this is cut away. Above 0 for
    /// a perspective camera; an orthographic one can stand in the middle of what it
    /// draws, with a near plane behind it.
    public var near: Double
    /// The far clip distance; geometry beyond this is cut away. `.infinity` cuts
    /// nothing a perspective camera can see.
    public var far: Double { didSet { farIsStandIn = false } }
    /// Perspective or orthographic, with its parameter.
    public var projection: Projection

    /// The thin-lens aperture radius in world units: 0 (the default) is a pinhole
    /// and everything is sharp; larger values blur away from the focus plane. Read
    /// by the path-traced export (`--path-traced`) and by `depthOfField()`, which
    /// blurs the raster frame by its depth through this lens; without that call the
    /// live view stays pinhole-sharp.
    public var aperture: Double = 0
    /// How many blades the iris has, which decides the shape of the opening light
    /// passes through: `0` (the default) is a round iris, and 5 to 11 is what a
    /// real lens carries. It shapes anything that draws the opening rather than a
    /// point of light: the out-of-focus highlights the path-traced export renders
    /// through `aperture`, every ghost `lensFlare()` puts on the frame, and the
    /// highlights of a scene defocused by its own depth in the live view
    /// (`depthOfField()`, and `.defocus` unless the call names a blade count
    /// itself). One setting drives them all, so they cannot disagree about what
    /// lens this is.
    public var apertureBlades: Int = 0
    /// The distance from the camera at which the lens focuses, along the view
    /// axis, for the path-traced export and `depthOfField()`. `nil` (the default)
    /// focuses on the `target`, so an orbiting camera keeps its subject sharp with
    /// no extra bookkeeping. A distance inside the near plane focuses at the near
    /// plane, and `.infinity` focuses at infinity, where everything blurs by its
    /// own distance alone.
    public var focusDistance: Double? = nil

    /// The distance both lenses focus at (the canvas blur and the traced one):
    /// `focusDistance`, or the distance to the `target`, held between a hair past
    /// the near plane (`nearestFocus`) and ten thousand times the far plane's
    /// distance. Nothing nearer than the near plane is drawn, and a lens focused
    /// at the eye itself blurs everything without limit; that far past the far
    /// plane, everything drawn blurs as it does focused at infinity, to a part in
    /// ten thousand, and the number still fits the shaders' arithmetic. `nil` when
    /// the distance is not a number, which no lens can focus at.
    var lensFocus: Double? {
        let focus = focusDistance ?? eye.distance(to: target)
        guard !focus.isNaN else { return nil }
        let farthest = max(nearestFocus, min(max(far, 1) * 1e4, 1e30))
        return min(max(focus, nearestFocus), farthest)
    }

    /// The nearest distance a lens can focus at: a hair past the near plane, and
    /// never at or behind the eye (an orthographic camera's near plane can be).
    /// The hair is a thousandth of a unit, or a hundredth of the near distance for
    /// a scene small enough that a thousandth is not one.
    var nearestFocus: Double { near > 0 ? near + min(1e-3, near * 1e-2) : 1e-3 }

    /// How far this camera has already stepped sideways off the center line of a
    /// stereo pair, in world units, and the distance at which the two eyes agree.
    /// Zero for every ordinary camera, which is what leaves the projection of one
    /// untouched. Set by `stereoEye(_:interocular:convergence:)`; see `Stereo.swift`.
    var stereoLateral: Double = 0
    var stereoConvergence: Double = 1

    /// Whether `far` is the plane this camera was given for none (`far: .infinity`).
    /// Set by the repair, and kept by a copy and by a camera moved whole.
    var farIsStandIn = false

    public init(eye: Vector3, target: Vector3, up: Vector3 = .unitY,
                near: Double = 0.1, far: Double = 1000,
                projection: Projection = .perspective(fieldOfView: .pi / 3)) {
        self.eye = eye
        self.target = target
        self.up = up
        self.near = near
        self.far = far
        self.projection = projection
    }
}

public extension Camera3D {
    /// A perspective camera at `eye` looking at `target`.
    static func perspective(eye: Vector3, target: Vector3 = .zero, up: Vector3 = .unitY,
                            fieldOfView: Double = .pi / 3,
                            near: Double = 0.1, far: Double = 1000) -> Camera3D {
        Camera3D(eye: eye, target: target, up: up, near: near, far: far,
                 projection: .perspective(fieldOfView: fieldOfView))
    }

    /// An orthographic camera at `eye` looking at `target`, framing `height`
    /// world units from top to bottom.
    static func orthographic(eye: Vector3, target: Vector3 = .zero, up: Vector3 = .unitY,
                             height: Double, near: Double = 0.1, far: Double = 1000) -> Camera3D {
        Camera3D(eye: eye, target: target, up: up, near: near, far: far,
                 projection: .orthographic(height: height))
    }

    /// A camera built from a depth frame's pinhole `intrinsics`, placed at the
    /// origin looking down −z — exactly where `CameraIntrinsics.unproject` puts the
    /// points it lifts. So a point cloud unprojected from the frame, a 2D mark
    /// placed with `depth(at:)`, and a metric `drawDepthScene` all share one metric
    /// world space (meters), and an object placed at true world coordinates lands
    /// inside the depth feed with correct occlusion.
    ///
    /// `near`/`far` are the metric clip range in meters — the depth scene maps its
    /// metric depth into the same range, so keep them spanning the scene's depths
    /// (the defaults, 1 cm … 100 m, cover an indoor LiDAR feed). Move `eye`/`target`
    /// afterward to orbit a *drawn* cloud; the default pose is the one that aligns
    /// with a depth-scene backdrop.
    static func intrinsic(_ intrinsics: CameraIntrinsics,
                               near: Double = 0.01, far: Double = 100) -> Camera3D {
        Camera3D(eye: .zero, target: Vector3(0, 0, -1), up: .unitY,
                 near: near, far: far, projection: .intrinsic(intrinsics))
    }

    /// A perspective camera orbiting `target` on a sphere of `radius`, at
    /// `azimuth` (turn around the up axis: 0 puts the eye on +z looking back
    /// toward −z, π/2 puts it on +x) and `elevation` (tilt above the
    /// horizontal, positive looking down), both in radians. The easy way to
    /// spin a camera around a scene from a sketch.
    ///
    /// Both angles turn all the way around: an `elevation` that passes π/2 carries
    /// the camera over the top and down the far side, the picture turning with it.
    static func orbiting(target: Vector3 = .zero, radius: Double,
                         azimuth: Double = 0, elevation: Double = 0,
                         fieldOfView: Double = .pi / 3,
                         near: Double = 0.1, far: Double = 1000) -> Camera3D {
        let eye = target + Camera3D.orbitOffset(radius: radius, azimuth: azimuth, elevation: elevation)
        return Camera3D(eye: eye, target: target, up: orbitUp(azimuth: azimuth, elevation: elevation),
                        near: near, far: far,
                        projection: .perspective(fieldOfView: fieldOfView))
    }
}

// MARK: - Orbits (internal; the camera rig seeds from an authored camera)

extension Camera3D {
    /// The calibration this camera looks through, when it has one.
    var measuredLens: CameraIntrinsics? {
        if case .intrinsic(let lens) = projection { lens } else { nil }
    }

    /// Where an orbit's eye stands from its target.
    static func orbitOffset(radius: Double, azimuth: Double, elevation: Double) -> Vector3 {
        let ce = cos(elevation)
        return Vector3(radius * ce * sin(azimuth), radius * sin(elevation), radius * ce * cos(azimuth))
    }

    /// Which way is up on an orbit: the world's own up, which says the turn of the
    /// picture everywhere but at the poles. From a hair before a pole and all the
    /// way down the far side it is the way the camera itself is climbing, the same
    /// turn as the world's up gives where both do, so the picture carries over the
    /// pole instead of swapping ends there.
    static func orbitUp(azimuth: Double, elevation: Double) -> Vector3 {
        let ce = cos(elevation)
        guard ce < 1e-3 else { return .unitY }
        let se = sin(elevation)
        return Vector3(-se * sin(azimuth), ce, -se * cos(azimuth))
    }

    /// This camera's pose as the rig's orbit parameters: the target as the
    /// pivot, the eye's offset split into radius / azimuth / elevation, and a
    /// vertical field of view. An orthographic camera maps its frame height to
    /// the equivalent field of view at the target distance, so the rig's
    /// projection toggle holds the scale; an intrinsic one keeps its lens
    /// angle. The rig orbits y-up, so an authored roll is dropped, except straight
    /// above or below the target, where a roll is the same thing as an azimuth.
    var orbitPose: (target: Vector3, radius: Double, azimuth: Double,
                    elevation: Double, fieldOfView: Double, orthographic: Bool) {
        let offset = eye - target
        let distance = offset.length
        // A camera standing on its target has no angle to read and no distance to
        // orbit at; it opens level, a thousandth of a unit out.
        let radius = distance > 0 ? distance : 1e-3
        let elevation = distance > 0 ? asin(Swift.min(Swift.max(offset.y / distance, -1), 1)) : 0
        let azimuth: Double
        let flat = (offset.x * offset.x + offset.z * offset.z).squareRoot()
        if flat > distance * 1e-9 {
            azimuth = atan2(offset.x, offset.z)
        } else if distance > 0 {
            // Straight above or below: the turn of the picture is the azimuth.
            let up = basis.up
            azimuth = offset.y > 0 ? atan2(-up.x, -up.z) : atan2(up.x, up.z)
        } else {
            azimuth = 0
        }
        switch projection {
        case .perspective(let fov):
            return (target, radius, azimuth, elevation, fov, false)
        case .orthographic(let height):
            // The field of view that frames `height` at the target distance,
            // so the seeded pose shows the extent the authored camera did.
            let fov = 2 * atan(Swift.max(height, 1e-6) / (2 * radius))
            return (target, radius, azimuth, elevation, fov, true)
        case .intrinsic(let k):
            let fov = k.height > 0 && k.fy > 0
                ? 2 * atan(Double(k.height) / (2 * k.fy)) : .pi / 3
            return (target, radius, azimuth, elevation, fov, false)
        }
    }
}

// MARK: - Matrices (the renderer consumes these; a kernel can too)

public extension Camera3D {
    /// The view matrix (world → camera space), column-major for Metal: multiply a
    /// world point (as a `SIMD4<Float>` with w = 1) by it to land in camera space,
    /// where the camera sits at the origin looking down −z. Public so a compute
    /// kernel or a shader of your own can project through the sketch's camera;
    /// `ComputeParams.append(camera:aspect:)` packs it with the projection.
    var viewMatrix: simd_float4x4 {
        let (x, y, z) = basis
        return simd_float4x4(columns: (
            SIMD4<Float>(Float(x.x), Float(y.x), Float(z.x), 0),
            SIMD4<Float>(Float(x.y), Float(y.y), Float(z.y), 0),
            SIMD4<Float>(Float(x.z), Float(y.z), Float(z.z), 0),
            SIMD4<Float>(Float(-x.dot(eye)), Float(-y.dot(eye)), Float(-z.dot(eye)), 1)
        ))
    }

    /// The projection matrix (camera → clip space) for the given viewport
    /// `aspect` ratio (width ÷ height), column-major, with Metal's clip-space
    /// z ∈ [0, 1].
    ///
    /// An eye of a stereo pair carries one extra term. Having stepped sideways by
    /// `stereoLateral`, it must lean back in so both eyes agree at
    /// `stereoConvergence`, and the lean is a single entry: `[2][0]`, the term that
    /// mixes view-space z into clip-space x. That one entry covers all three
    /// projections, for two reasons that meet in the same place. A perspective (or
    /// intrinsic) frustum's clip w is the view distance, so premultiplying a
    /// constant shift of the flattened image lands entirely in `[2][0]`, which is
    /// exactly the asymmetric frustum a parallel stereo rig is defined by. An
    /// orthographic camera has no such w, and moving it sideways slides the whole
    /// image with no parallax at all, so what it needs is a shear: disparity
    /// proportional to depth. That is the same entry, and working the convergence
    /// condition through gives it the same value.
    func projectionMatrix(aspect: Double) -> simd_float4x4 {
        let camera = drawable
        let lens = camera.lensTerms(aspect: aspect)
        let near = camera.near, far = camera.far, range = near - far
        return simd_float4x4(columns: (
            SIMD4<Float>(Float(lens.scaleX), 0, 0, 0),
            SIMD4<Float>(0, Float(lens.scaleY), 0, 0),
            SIMD4<Float>(Float(lens.slideX), Float(lens.slideY),
                         Float((lens.isFlat ? 1 : far) / range), lens.isFlat ? 0 : -1),
            SIMD4<Float>(0, 0, Float((lens.isFlat ? near : near * far) / range), lens.isFlat ? 1 : 0)
        ))
    }

    /// `projection · view` for the given viewport aspect — multiply a world-space
    /// point (as a `float4` with w = 1) by this to land it in clip space.
    func viewProjectionMatrix(aspect: Double) -> simd_float4x4 {
        projectionMatrix(aspect: aspect) * viewMatrix
    }

    /// The projection the renderer draws through: `projectionMatrix(aspect:)` with
    /// its depth turned around, 1 at the near plane and 0 at the far one (exactly one
    /// less the other matrix's depth, so x, y, and w are the same).
    ///
    /// A floating-point number is finest close to 0, and a perspective packs nearly
    /// all of a scene's distance into one end of its depth. Put at the 0 end, the two
    /// even out: the smallest step the buffer can tell stays near a ten-millionth of
    /// the distance wherever a surface stands, instead of growing with the square of
    /// it, so two surfaces close together far away keep their order. What reads that
    /// buffer goes by `CameraDepth` here and the `ollin_depth_…` helpers on the GPU.
    /// The matrix a sketch is handed keeps the usual direction.
    internal func drawnProjection(aspect: Double) -> simd_float4x4 {
        var matrix = projectionMatrix(aspect: aspect)
        let camera = drawable
        let near = camera.near, far = camera.far, range = far - near
        matrix.columns.2.z = Float((camera.isFlat ? 1 : near) / range)
        matrix.columns.3.z = Float((camera.isFlat ? far : near * far) / range)
        return matrix
    }

    /// `drawnProjection · view`, the world straight to the clip space the renderer
    /// draws in.
    internal func drawnViewProjection(aspect: Double) -> simd_float4x4 {
        drawnProjection(aspect: aspect) * viewMatrix
    }

    /// Both matrices as the shared `OllinCameraMatrices` a compute kernel reads
    /// (`ollin_project` in the shader library takes one). `aspect` is the canvas
    /// width over its height.
    func matrices(aspect: Double) -> OllinCameraMatrices {
        OllinCameraMatrices(view: viewMatrix, projection: projectionMatrix(aspect: aspect))
    }

    /// The camera's own axes in world space, the frame `viewMatrix` turns into:
    /// `right` is the view's +x, `up` its +y (the `up` hint squared off against the
    /// way it looks), and `back` its +z, pointing from the target toward the eye
    /// (the camera looks down −z). The picture, a light that stands with the
    /// camera, a place projected, and a ray cast back all read this one frame.
    ///
    /// Every camera has one. A camera standing on its own target looks down −z, and
    /// one looking straight along its `up` (or given none) takes the turn an orbit
    /// arrives at a pole with.
    var basis: (right: Vector3, up: Vector3, back: Vector3) {
        let toEye = eye - target
        let distance = toEye.length
        let back = distance > 0 && distance.isFinite ? toEye / distance : .unitZ
        var side = up.cross(back)
        if !(side.length > up.length * 1e-9) {
            side = (abs(back.y) > 0.9 ? Vector3(0, 0, back.y > 0 ? -1 : 1) : .unitY).cross(back)
        }
        let right = side.normalized
        return (right, back.cross(right), back)
    }

    /// Right-handed look-at: world → camera space, camera looking down −z.
    /// Column-major (Metal). Written from the standard formula. For the views light
    /// is cast from, whose `up` is picked to suit; a camera's own view is `viewMatrix`.
    internal static func lookAt(eye: SIMD3<Float>, center: SIMD3<Float>, up: SIMD3<Float>) -> simd_float4x4 {
        let z = simd_normalize(eye - center)        // +z points back toward the eye
        let x = simd_normalize(simd_cross(up, z))   // camera right
        let y = simd_cross(z, x)                     // camera up (re-orthogonalized)
        return simd_float4x4(columns: (
            SIMD4<Float>(x.x, y.x, z.x, 0),
            SIMD4<Float>(x.y, y.y, z.y, 0),
            SIMD4<Float>(x.z, y.z, z.z, 0),
            SIMD4<Float>(-simd_dot(x, eye), -simd_dot(y, eye), -simd_dot(z, eye), 1)
        ))
    }

    /// Right-handed perspective with Metal's z ∈ [0, 1] clip range (near → 0,
    /// far → 1). `fovY` is the full vertical field of view in radians.
    internal static func perspective(fovY: Float, aspect: Float, near: Float, far: Float) -> simd_float4x4 {
        let f = 1 / tan(fovY / 2)
        let zRange = near - far
        return simd_float4x4(columns: (
            SIMD4<Float>(f / aspect, 0, 0, 0),
            SIMD4<Float>(0, f, 0, 0),
            SIMD4<Float>(0, 0, far / zRange, -1),
            SIMD4<Float>(0, 0, (near * far) / zRange, 0)
        ))
    }

    /// Right-handed off-axis perspective built from a pinhole camera's intrinsics,
    /// with Metal's z ∈ [0, 1] clip range (near → 0, far → 1). The principal point
    /// (`cx`, `cy`) need not be centered, and `fx`/`fy` may differ — so the frustum
    /// is asymmetric, matching the lens the depth was captured with.
    ///
    /// Derived from `CameraIntrinsics.unproject`'s exact convention (top-left pixel
    /// origin, camera looking down −z, so metric depth maps to −z): a camera-space
    /// point projects back to the pixel it came from, and NDC spans the full image
    /// (col 0…W → x −1…1, row 0…H → y +1…−1). It collapses to the symmetric
    /// `perspective(fovY:...)` when `cx = W/2`, `cy = H/2`, `fx = fy`.
    internal static func perspective(intrinsics k: CameraIntrinsics, near: Float, far: Float) -> simd_float4x4 {
        let w = Float(k.width), h = Float(k.height)
        guard w > 0, h > 0 else { return matrix_identity_float4x4 }
        let fx = Float(k.fx), fy = Float(k.fy), cx = Float(k.cx), cy = Float(k.cy)
        let zRange = near - far
        // clip.x = (2fx/W)·X + (1 − 2cx/W)·Z   clip.y = (2fy/H)·Y + (2cy/H − 1)·Z
        // clip.z = far/zRange·Z + near·far/zRange   clip.w = −Z   (w = metric depth)
        return simd_float4x4(columns: (
            SIMD4<Float>(2 * fx / w, 0, 0, 0),
            SIMD4<Float>(0, 2 * fy / h, 0, 0),
            SIMD4<Float>(1 - 2 * cx / w, 2 * cy / h - 1, far / zRange, -1),
            SIMD4<Float>(0, 0, (near * far) / zRange, 0)
        ))
    }

    /// Right-handed orthographic with Metal's z ∈ [0, 1] clip range, centered,
    /// framing `height` world units tall and `height · aspect` wide.
    internal static func orthographic(height: Float, aspect: Float, near: Float, far: Float) -> simd_float4x4 {
        let w = height * aspect
        let zRange = near - far
        return simd_float4x4(columns: (
            SIMD4<Float>(2 / w, 0, 0, 0),
            SIMD4<Float>(0, 2 / height, 0, 0),
            SIMD4<Float>(0, 0, 1 / zRange, 0),
            SIMD4<Float>(0, 0, near / zRange, 1)
        ))
    }
}

extension Vector3 {
    /// This vector as a single-precision SIMD triple (for the GPU/matrix side).
    var simd3: SIMD3<Float> { SIMD3<Float>(Float(x), Float(y), Float(z)) }
}
