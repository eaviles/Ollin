import Foundation

/// The input a `CameraRig` reads to drive the interactive controller, filled by
/// the `Sketch` from its own input fields so the rig stays free of any windowing
/// framework. Mouse coordinates are in canvas units (the same space `viewportHeight`
/// is measured in), so the rotation and pan scalings are unit-consistent.
struct CameraInput {
    var mouseX: Double
    var mouseY: Double
    var leftPressed: Bool
    var rightPressed: Bool
    var modifiers: ModifierKeys
    var scrollDeltaY: Double
    /// The frame's two-finger pinch, as a factor; spreading the fingers dollies in.
    var pinchScale: Double = 1
}

/// A canonical camera angle for inspecting a 3D scene, the way a modeling tool's
/// numpad snaps the viewport to a known orientation.
///
/// `reset` returns to the sketch's framing (the center, distance, and angle its
/// camera call passes); the six axis views look straight down each axis (each flattens the
/// scene to two axes); and `isometric` is the three-quarter view that shows all
/// three axes at once (the angle where they foreshorten equally). The axis and
/// isometric views keep the current center and distance and only swing the orbit
/// angle.
public enum CameraView: String, Sendable, CaseIterable {
    case reset
    case front, back, left, right, top, bottom
    case isometric
}

/// The framing a camera call passes: where the camera looks, from how far, from
/// what angle, and through what lens. The rig keeps the last one it was handed as
/// its home, the view `resetCamera()` and an idle return go back to.
struct CameraFraming: Equatable {
    var target: Vector3
    var radius: Double
    var azimuth: Double
    var elevation: Double
    var fieldOfView: Double
}

/// Owns the canonical orbit pose (target, radius, azimuth, elevation, field of
/// view) that both the interactive controller and the cinematic moves drive, and
/// turns it into a `Camera3D` each frame.
///
/// Internal: the `Sketch` holds one and advances it explicitly from
/// `cameraControl()` / `cameraMove(_:)`, so it never relies on the per-frame
/// reflection pass that auto-advances `@Eased` and stored `Timeline`s. Because
/// both halves write the same pose, framing a shot by hand and then handing off
/// to a cinematic move continues from where the hands left it.
final class CameraRig {
    /// The frame the rig last moved on, so a frame that asks for its camera
    /// more than once moves it once (`Sketch.takesRigStep`).
    var steppedFrame: Int?

    // The canonical pose `Camera3D.orbiting` consumes.
    var target: Vector3 = .zero
    var radius: Double = 10
    var azimuth: Double = 0
    var elevation: Double = 0.3
    var fieldOfView: Double = .pi / 3

    /// Whether `makeCamera` flattens with an orthographic projection instead of
    /// perspective, driven by the axis widget's Ortho|Perspective toggle. The
    /// orthographic framing matches the perspective view at the target distance, so
    /// flipping it leaves the scale put.
    var isOrthographic = false

    /// The measured lens the last camera call handed on, when the authored camera
    /// looks through one: the rig orbits through that lens, its middle wherever it
    /// was, rather than through a plain one of the same height.
    private var lens: CameraIntrinsics?
    /// The lean of the authored camera when it is one eye of a stereo pair.
    private var stereo = (lateral: 0.0, convergence: 1.0)

    /// The projection the last camera call framed the shot with, which the window's
    /// menu opens on. `nil` before the first.
    private(set) var framedOrthographic: Bool?

    private var seeded = false
    /// Whether any driver has taken a step, so the first move opens the shot where
    /// it starts and every later one is come to from where the camera is.
    private var hasStepped = false

    /// The poles: the hands orbit up to straight above and straight below, where
    /// `Camera3D.orbiting` still has a frame, and not over them.
    private let maxElevation = Double.pi / 2

    /// Which half has the pose: the hands (`goal` says where they are taking it), or
    /// a move (`asked(of:)` does). `none` until either takes a step, and after a
    /// view, when `goal` is where the next driver goes on from.
    private enum Mode { case none, control, move }
    private var lastMode: Mode = .none

    /// Which public camera API is driving the rig this frame, set by the `Sketch`
    /// before its per-frame update, so a view knows which motion it lands in.
    enum Driver { case control, move, showcase }
    var driver: Driver = .control

    // MARK: Interactive control state

    // The input-driven goal the smoothed pose eases toward (the damping target).
    private var goal = Pose(target: .zero, radius: 10, azimuth: 0, elevation: 0.3)
    private var lastMouseX = 0.0
    private var lastMouseY = 0.0
    private var wasInteracting = false
    // Release momentum: a smoothed, capped angular velocity (rad/s) carried after an
    // orbit ends, so a flick keeps a little spin before settling.
    private var velAzimuth = 0.0
    private var velElevation = 0.0

    // Tunables (good defaults; reimplemented from the canonical orbit-control model).
    private let orbitSensitivity = 1.0          // a full canvas-height drag is one turn
    private let dollyBase = 0.97                 // radius multiply per scroll unit
    private let minRadius = 0.05                 // how near and far a dolly goes, opened out
    private let maxRadius = 1e6                  // for a shot framed beyond either (`dollied`)
    private let smoothRate = 14.0                // pose-to-goal easing rate (1/s)
    private let momentumDecay = 5.0              // how fast a released spin dies (1/s)
    private let velSmoothingTau = 0.04          // release-velocity EMA time constant (s)
    private let maxSpin = 6.0                   // cap on carried velocity (rad/s)

    // MARK: Cinematic-move state

    private var activeMove: CameraMove?
    /// The move's own clock, which reads the time of the frame being posed: a
    /// move poses from it first and advances it after, the order `time` keeps,
    /// so frame N of an export shows the move at N/fps at any frame rate.
    private var moveClock: Double = 0
    /// The pose the move departs from and plays around.
    private var base = Pose(target: .zero, radius: 10, azimuth: 0, elevation: 0.3)
    /// Added to what the clock has turned, so a period (or a drift's speed) that
    /// changes carries on from the angle it has reached.
    private var phaseShift = 0.0
    /// Where on the move's clock its eased part began: 0, until a finished move
    /// is given somewhere else to go or a view interrupts it.
    private var easedStart = 0.0
    /// What the eased part departs from once it has begun again, in place of the
    /// move's own opening.
    private var easedFrom: (radius: Double, elevation: Double)?
    /// Set when a view lands on a move that is done with a part of the pose: that
    /// part rests where the view put it, and the move no longer says otherwise.
    private var radiusHeld = false
    private var elevationHeld = false
    /// What the move asked for on the last frame it posed, which is the pose on
    /// screen once the gap below has closed.
    private var lastAsked = Pose(target: .zero, radius: 10, azimuth: 0, elevation: 0.3)
    /// What is left of the gap a change left between the pose on screen and the one
    /// the move now asks for: a framing with another number in it, the move's own
    /// numbers, a view landing, a change of driver. The move itself takes the change
    /// at once, and the gap closes at `homeGlideRate`, so nothing cuts the shot, and
    /// what is left when it has closed is the pose an export shows.
    private var gap = PoseGap()
    /// How long ago the move's numbers last changed, which tells a value being
    /// dragged or driven from one set once.
    private var sinceTuned = Double.infinity

    /// A difference between two poses.
    private struct PoseGap {
        var target = Vector3.zero
        var radius = DistanceGap()
        /// The same for the eye of a flat view.
        var eye = DistanceGap()
        var azimuth = 0.0
        var elevation = 0.0
        var isClosed = true
    }

    /// A difference between two distances from the target. A closing one keeps the eye
    /// on its own side of the target, and within reach of what is asked, while the
    /// distance asked for goes on changing under it.
    private struct DistanceGap {
        /// Above 0, how much further out the camera is than asked. Below 0, how much
        /// nearer, as the logarithm of the ratio.
        var open = 0.0
        /// Where the camera stood when the gap opened.
        var stood = 0.0

        init() {}

        init(from asked: Double, to shown: Double) {
            guard shown > 0, asked > 0 else { return }
            open = shown >= asked ? shown - asked : log(shown / asked)
            stood = shown
        }

        /// The distance to show while `asked` is asked for. A push walking in under a
        /// ratio still closing would be shown nearer than where the camera stood and
        /// nearer than where it is going, so it stops at the nearer of the two.
        func applied(to asked: Double) -> Double {
            open > 0 ? asked + open : Swift.max(asked * exp(open), Swift.min(stood, asked))
        }

        func isClosed(scale: Double) -> Bool { open >= -1e-9 && open <= 1e-9 * scale }
    }

    /// A whole pose: the one on screen, the one a move asks for, or the one the
    /// hands are going to.
    private struct Pose {
        var target: Vector3
        var radius: Double
        var azimuth: Double
        var elevation: Double
        /// How many times further out than `radius` the eye of a flat view stands: 1
        /// until the hands zoom one, which changes its height and leaves the eye where
        /// it was. A move that follows walks the eye by its own factor from there, and
        /// home has it at 1. The hands' goal can have it under 1, zoomed wider than the
        /// eye stands; on screen the eye goes out with the shot, to see what is there.
        var stretch = 1.0

        /// How far from the target the eye of a flat view stands.
        var eye: Double {
            get { radius * stretch }
            set { stretch = radius > 0 ? newValue / radius : 1 }
        }
    }

    // MARK: Following a changed framing

    /// The lens a changed `fieldOfView` glides to. The viewer never changes the
    /// lens, so it follows the framing under every driver.
    private var goalFieldOfView: Double?

    /// Whether the controller's pose is still the home it was framed at: true
    /// from the first call and after a reset, false once the viewer moves the
    /// camera or snaps it to another view. While it holds, a changed framing
    /// moves the camera; after that it moves only the home.
    private var restsAtHome = true

    /// How fast a part of the pose follows a changed framing (1/s), under a
    /// percent off in about 0.6 s, the length of a `cameraView` glide. It is an
    /// exponential approach rather than an eased glide because a parameter
    /// dragged in the inspector changes the framing every frame, and an eased
    /// glide that restarts every frame never leaves its flat start.
    private let homeGlideRate = 8.0

    /// A private smooth field for the handheld drift, seeded independently of the
    /// sketch's `noise()` so a handheld move neither reads nor disturbs it.
    private let breath = PerlinNoise(seed: 0x0A11_0CA3_CA3E_0B07)

    // MARK: Interactive-move state

    /// `updateInteractiveMove` is a small state machine over the two halves above:
    /// the move plays (`driving`) until the viewer touches the camera (`manual`),
    /// and after an idle stretch it eases back to the home framing (`returning`).
    private enum InteractivePhase { case driving, manual, returning }
    private var interactivePhase: InteractivePhase = .driving
    private var idleClock = 0.0
    private var returnClock = 0.0
    private var returnFrom = Pose(target: .zero, radius: 10, azimuth: 0, elevation: 0.3)
    /// How long the return was to take at its last step. One given another length on
    /// the way keeps the share of it that is done.
    private var returnSpan = 0.0
    /// The blend's continuously unwrapped azimuth destination. The move keeps
    /// orbiting underneath the return, so the destination must be tracked by its
    /// per-frame increments: re-wrapping the shortest arc each frame against the
    /// moving azimuth flips sign when it crosses the antipode mid-blend (a
    /// half-turn pop). `nil` until the first return frame establishes it.
    private var returnToAzimuth: Double?
    private var returnMoveAzimuth = 0.0

    /// The framing the sketch's last camera call passed: where a reset and the
    /// idle return go back to, rather than wherever the viewer left the camera.
    private(set) var home = CameraFraming(target: .zero, radius: 10, azimuth: 0,
                                          elevation: 0.3, fieldOfView: .pi / 3)

    /// The home as the last step took it. A step takes what has changed since, once
    /// it knows which driver the frame belongs to: taken as the call comes in, an
    /// edit made on the frame another move begins went to the one that was ending.
    private var steppedHome = CameraFraming(target: .zero, radius: 10, azimuth: 0,
                                            elevation: 0.3, fieldOfView: .pi / 3)

    /// Take this frame's framing from the camera call. The first call opens the
    /// shot on it. After that it is the rig's home, and an argument that changed
    /// moves the home there: a running move's base glides after it, a controller
    /// the viewer has not moved glides after it, and a controller the viewer has
    /// moved stays where the viewer left it (the next reset goes to the new
    /// home). Arguments that stay the same change nothing, so a sketch passing
    /// constants every frame sees no difference. `orthographic` sets the
    /// projection's starting state (an authored ortho camera opens flat); the
    /// axis widget's toggle owns it from then on.
    func frame(_ framing: CameraFraming, orthographic: Bool = false, lens: CameraIntrinsics? = nil,
               stereo: (lateral: Double, convergence: Double) = (0, 1)) {
        self.lens = lens
        if orthographic != framedOrthographic {
            framedOrthographic = orthographic
            isOrthographic = orthographic
        }
        home = framing
        home.fieldOfView = Self.drawnAngle(framing.fieldOfView)
        self.stereo = stereo
        guard !seeded else { return }
        seeded = true
        steppedHome = home
        goal = Pose(target: framing.target, radius: framing.radius,
                    azimuth: framing.azimuth, elevation: framing.elevation)
        pose = goal
        fieldOfView = home.fieldOfView
    }

    /// The angle a camera draws when it is given this one: the same, or the one read in
    /// its place when that is no angle a lens has. The framing keeps the drawn one, so
    /// 60 and a third of pi are one lens and nothing glides from the one to the other.
    private static func drawnAngle(_ fieldOfView: Double) -> Double {
        guard !(fieldOfView > 0 && fieldOfView < .pi),
              case .perspective(let drawn) = Camera3D.perspective(eye: Vector3(0, 0, 1), fieldOfView: fieldOfView).drawable.projection
        else { return fieldOfView }
        return drawn
    }

    /// What the framing was at the last step, where that differs from what it is now.
    /// Taking it counts as taking the change.
    private func takeFramingChange() -> CameraFraming? {
        guard steppedHome != home else { return nil }
        defer { steppedHome = home }
        if home.fieldOfView != steppedHome.fieldOfView { goalFieldOfView = home.fieldOfView }
        return steppedHome
    }

    /// `pose` with each part of the framing that is not what it was in `old` put
    /// where the framing has it now. Only those: a move that departed from a
    /// hand-framed pose keeps the angle the hands left when the distance is edited.
    private func following(_ pose: Pose, from old: CameraFraming?) -> Pose {
        guard let old else { return pose }
        var pose = pose
        if home.target != old.target { pose.target = home.target }
        if home.radius != old.radius { pose.radius = home.radius }
        // The same angle by the short way around from where the camera is, so one
        // that passes from a half turn to minus a half turn goes on as it was going.
        if home.azimuth != old.azimuth { pose.azimuth = nearest(home.azimuth, to: azimuth) }
        if home.elevation != old.elevation { pose.elevation = home.elevation }
        return pose
    }

    /// The labeled form of `frame(_:orthographic:)`, the shape the camera calls
    /// pass their arguments in.
    func frame(target: Vector3, radius: Double, azimuth: Double = 0,
               elevation: Double, fieldOfView: Double, orthographic: Bool = false,
               lens: CameraIntrinsics? = nil, stereo: (lateral: Double, convergence: Double) = (0, 1)) {
        frame(CameraFraming(target: target, radius: radius, azimuth: azimuth,
                            elevation: elevation, fieldOfView: fieldOfView),
              orthographic: orthographic, lens: lens, stereo: stereo)
    }

    /// Take the projection the window's menu asks for. `nil` is a menu nobody has
    /// touched, and the shot keeps the projection it was framed with.
    func takeProjection(orthographic choice: Bool?) {
        if let choice { isOrthographic = choice }
    }

    /// Move the lens toward the goal a changed framing set, landing exactly and
    /// clearing the goal once it is within a hair, so a settled glide leaves the
    /// very value an export framed with.
    private func follow(_ value: inout Double, _ goal: inout Double?, _ f: Double) {
        guard let g = goal else { return }
        value += (g - value) * f
        if abs(g - value) <= 1e-9 * Swift.max(1, abs(g)) { value = g; goal = nil }
    }

    /// The share of the way to a changed framing one frame of `dt` covers.
    private func followShare(_ dt: Double) -> Double { 1 - exp(-homeGlideRate * dt) }

    // MARK: Interactive control

    /// Drive the pose from this frame's `input` with damped orbit / dolly / pan.
    func updateControl(input: CameraInput, dt: Double, viewportHeight: Double) {
        // Taking over (from a move, after a view, or on the first frame), the hands
        // go on to where the camera was going, and a fresh drag won't jump.
        if lastMode != .control {
            handsDollied = false
            goal = destination
            goal.azimuth = nearest(goal.azimuth, to: azimuth)
            velAzimuth = 0
            velElevation = 0
            lastMouseX = input.mouseX
            lastMouseY = input.mouseY
            wasInteracting = false
            // A showcase on its way home is in the hands from here.
            if interactivePhase == .returning {
                interactivePhase = .manual
                idleClock = 0
            }
        }
        lastMode = .control
        hasStepped = true
        // A changed framing carries the shot along until the viewer has moved it.
        let change = takeFramingChange()
        if restsAtHome { goal = following(goal, from: change) }

        let panModifier = input.modifiers.contains(.shift) || input.modifiers.contains(.option)
        let isOrbit = input.leftPressed && !panModifier
        let isPan = input.rightPressed || (input.leftPressed && panModifier)
        let interacting = isOrbit || isPan
        if interacting || input.scrollDeltaY != 0 || input.pinchScale != 1 { restsAtHome = false }
        follow(&fieldOfView, &goalFieldOfView, followShare(dt))

        // Seed the reference point when a drag starts, so the first frame has no
        // delta (otherwise an earlier hover position would snap the camera), and a
        // fresh orbit starts from rest.
        if interacting && !wasInteracting {
            lastMouseX = input.mouseX
            lastMouseY = input.mouseY
            if isOrbit { velAzimuth = 0; velElevation = 0 }
        }
        let dx = input.mouseX - lastMouseX
        let dy = input.mouseY - lastMouseY
        lastMouseX = input.mouseX
        lastMouseY = input.mouseY
        wasInteracting = interacting

        let height = Swift.max(viewportHeight, 1)

        if isOrbit {
            let rot = Double.tau / height * orbitSensitivity
            goal.azimuth -= dx * rot
            goal.elevation += dy * rot
            // Track a smoothed, capped velocity for the release flick. The EMA blend
            // derives from a time constant so the same physical flick carries the same
            // momentum at any frame rate (a fixed per-frame factor lags more at 30fps
            // than at 120fps).
            let instAz = (-dx * rot) / Swift.max(dt, 1e-4)
            let instEl = (dy * rot) / Swift.max(dt, 1e-4)
            let blend = 1 - exp(-dt / velSmoothingTau)
            velAzimuth = clampSpin(velAzimuth + (instAz - velAzimuth) * blend)
            velElevation = clampSpin(velElevation + (instEl - velElevation) * blend)
        } else if isPan {
            velAzimuth = 0   // a deliberate pan cancels any carried orbit spin
            velElevation = 0
        } else {
            // Idle: coast on the released orbit's momentum, decaying to rest. The
            // ground covered is the decaying speed summed over the whole frame, so
            // a flick carries the same way at any frame rate.
            let decay = exp(-momentumDecay * dt)
            goal.azimuth += velAzimuth * (1 - decay) / momentumDecay
            goal.elevation += velElevation * (1 - decay) / momentumDecay
            velAzimuth *= decay
            velElevation *= decay
        }

        if isPan {
            // Move the target across the focal plane so it tracks the cursor.
            let scale = panScale(viewportHeight: height)
            let basis = orbitBasis(azimuth: goal.azimuth, elevation: clampedElevation(goal.elevation))
            goal.target = goal.target - basis.right * (dx * scale.x) + basis.up * (dy * scale.y)
        }

        let undollied = goal
        if input.scrollDeltaY != 0 || input.pinchScale != 1 {
            handsDollied = true
            goal.radius = dollied(goal.radius, by: pow(dollyBase, input.scrollDeltaY) / input.pinchScale)
        }
        // A dolly still on its way stops at the near plane the camera has now.
        if handsDollied { goal.radius = Swift.max(goal.radius, Swift.min(radius, nearestDolly)) }
        // A flat view the hands dolly is zoomed by its height, the eye staying put. In
        // perspective the dolly moves the eye, and a flat view after it starts from there.
        if goal.radius != undollied.radius { goal.eye = isOrthographic ? undollied.eye : goal.radius }

        goal.elevation = clampedElevation(goal.elevation)

        // Ease the actual pose toward the goal, frame-rate-independently.
        let f = 1 - exp(-smoothRate * dt)
        pose = between(pose, goal, f)
        stretch = Swift.max(stretch, 1)
    }

    /// World units per canvas unit at the target, each way: the frame's own size
    /// there over the canvas's, read from the lens the shot is drawn through (a
    /// measured one fitted into the canvas, an angle given in degrees and read so).
    private func panScale(viewportHeight height: Double) -> Vector2 {
        if let lens, !isOrthographic, viewport.x > 0, viewport.y > 0 {
            var camera = Camera3D.orbiting(radius: 1)
            camera.projection = .intrinsic(lens)
            let terms = camera.drawable.lensTerms(aspect: viewport.x / viewport.y)
            return Vector2(2 * goal.radius / (terms.scaleX * viewport.x), 2 * goal.radius / (terms.scaleY * viewport.y))
        }
        let scale = 2 * goal.radius * tan(fieldOfView / 2) / (viewport.y > 0 ? viewport.y : height)
        return Vector2(scale, scale)
    }

    /// `asked`, stopped where a dolly has to stop. The stops hold the camera from
    /// going on past them and never push it back: a shot framed beyond one stays
    /// there, and a wheel turned in never moves the camera out. They are measured
    /// from the camera rather than from where an earlier scroll was sending it, so a
    /// near plane moved meanwhile is the one it stops at. A small model is approached
    /// to a two-hundredth of its framing, and a camera that has a near plane stops
    /// before the target passes behind it.
    private func dollied(_ radius: Double, by factor: Double) -> Double {
        let asked = radius * factor, shown = self.radius
        if factor < 1 {
            return Swift.max(asked, Swift.min(shown, nearestDolly))
        }
        return Swift.min(asked, Swift.max(shown, maxRadius, home.radius * 100))
    }

    /// The nearest a dolly takes the camera: a two-hundredth of the framing, and ahead
    /// of the near plane where there is a vanishing point.
    private var nearestDolly: Double {
        let stop = Swift.min(minRadius, home.radius / 200)
        return isOrthographic ? stop : Swift.max(stop, nearPlane * 1.01)
    }

    /// Whether the hands have dollied since they took the camera.
    private var handsDollied = false

    /// The `Pose.stretch` on screen, never under 1.
    private var stretch = 1.0

    /// The near distance the shot is drawn with, and the canvas it is drawn on.
    private var nearPlane = 0.0
    private var viewport = Vector2.zero

    /// Say what the shot is about to be drawn with, ahead of the step, so the first
    /// scroll and the first pan already know it.
    func take(near: Double, far: Double, viewport: Vector2) {
        takeNear(near, far: far)
        self.viewport = viewport
    }

    private func takeNear(_ near: Double, far: Double) {
        nearPlane = Camera3D.perspective(eye: Vector3(0, 0, 1), near: near, far: far).drawable.near
    }

    /// Where the camera is going: the pose the running move asks for, or the one the
    /// hands are taking it to. Whatever drives next goes on toward this from the pose
    /// on screen, so nothing that was on its way is lost when the driver changes.
    private var destination: Pose { lastMode == .move ? lastAsked : goal }

    private func clampSpin(_ v: Double) -> Double {
        Swift.min(Swift.max(v, -maxSpin), maxSpin)
    }

    // MARK: Cinematic moves

    /// Pose the active cinematic `move` at its clock, then advance the clock by
    /// `dt` seconds. A move handed in fresh starts its clock at zero, so its first
    /// frame shows it at its start. Another kind of move, or any move taking over
    /// from the controller, departs from the current pose (so moves chain smoothly,
    /// and framing by hand between two runs of the same move is kept). The same
    /// kind with other numbers is the same move being tuned (`retune(to:)`).
    func updateMove(_ move: CameraMove, dt: Double) {
        // A showcase let go of on its way home: the move under it has been running
        // all along, and the camera goes on to it from where it is.
        let shown = interactivePhase == .returning ? pose : nil
        interactivePhase = .driving
        advanceMove(move, dt: dt, from: shown)
    }

    /// Pose `move` for this frame. The step is taken in one order whatever changed:
    /// where the camera is and where it is going, then the framing and the move this
    /// frame was handed, then the gap between the two poses, and the gap closes.
    /// `shown` is the pose on screen where that is not the move's own.
    private func advanceMove(_ move: CameraMove, dt: Double, from shown: Pose? = nil) {
        let change = takeFramingChange()
        if lastMode == .move, let active = activeMove, active.isSameKind(as: move) {
            if change != nil || move != active || shown != nil {
                let before = shown ?? (snapActive ? pose : withGap(asked(of: active)))
                base = following(base, from: change)
                // Under a view's glide the move waits at the pose the view gave it, and
                // eases on from there rather than from wherever the glide has reached.
                if move != active { retune(to: move, from: snapActive ? lastAsked : before) }
                openGap(from: asked(of: move), to: before)
            }
        } else {
            let before = pose
            start(move, from: following(destination, from: change))
            // The first shot of all opens where the move does.
            if hasStepped { openGap(from: asked(of: move), to: before) }
        }
        lastMode = .move
        hasStepped = true
        follow(&fieldOfView, &goalFieldOfView, followShare(dt))
        closeGap(dt)
        lastAsked = asked(of: move)
        pose = withGap(lastAsked)
        // A move waits for a view to land, and goes on from there.
        if !snapActive { moveClock += dt }
        sinceTuned += dt
    }

    /// Begin a move that departs from `base`.
    private func start(_ move: CameraMove, from base: Pose) {
        activeMove = move
        self.base = base
        self.base.stretch = Swift.max(base.stretch, 1)
        restartClock()
        gap = PoseGap()
        lastAsked = asked(of: move)
    }

    private func restartClock() {
        moveClock = 0
        phaseShift = 0
        easedStart = 0
        easedFrom = nil
        radiusHeld = false
        elevationHeld = false
        sinceTuned = .infinity
    }

    /// Go on with the running move through other numbers, the way a parameter
    /// dragged in the inspector hands them in: the clock, the angle it has reached,
    /// and the pose it departed from all stay, and what the new numbers move closes
    /// smoothly. Left alone, it rests where it would have been with these numbers
    /// from the start, which is what an export shows.
    ///
    /// A finished move handed one new destination eases there over its own
    /// duration, so one tilt after another is two tilts. Handed a new one every
    /// moment, it follows. `before` is where this frame would have been.
    ///
    /// A part a view or a reset took from the move (`radiusHeld`, `elevationHeld`)
    /// is the move's again when the move's own numbers send it somewhere else. A
    /// framing that changes is not that: a shot resting at home after a reset goes
    /// where home goes, and does not fall back to the end of a push long finished.
    private func retune(to move: CameraMove, from before: Pose) {
        guard let old = activeMove else { return }
        phaseShift += moveClock * (old.speed - move.speed)
        if let duration = old.easedDuration, let next = move.easedDuration, moveClock - easedStart >= duration {
            let from = end(of: old), to = end(of: move)
            easedStart = moveClock - next            // finished, and stays finished
            if from != to {
                if sinceTuned > 0.25 {
                    easedStart = moveClock
                    easedFrom = (before.radius, before.elevation)
                }
                if from.x != to.x { radiusHeld = false }
                if from.y != to.y { elevationHeld = false }
            }
        }
        activeMove = move
        sinceTuned = 0
    }

    /// The pose the rig shows.
    private var pose: Pose {
        get { Pose(target: target, radius: radius, azimuth: azimuth, elevation: elevation, stretch: stretch) }
        set {
            target = newValue.target
            radius = newValue.radius
            azimuth = newValue.azimuth
            elevation = newValue.elevation
            stretch = newValue.stretch
        }
    }

    /// Leave the distance between the pose on screen and the one asked for to close.
    private func openGap(from asked: Pose, to shown: Pose) {
        gap = PoseGap(target: shown.target - asked.target,
                      radius: DistanceGap(from: asked.radius, to: shown.radius),
                      eye: DistanceGap(from: asked.eye, to: shown.eye),
                      azimuth: shortestArc(shown.azimuth - asked.azimuth),
                      elevation: shown.elevation - asked.elevation, isClosed: false)
        settleGap()
    }

    private func withGap(_ asked: Pose) -> Pose {
        guard !gap.isClosed else { return asked }
        var pose = Pose(target: asked.target + gap.target, radius: gap.radius.applied(to: asked.radius),
                        azimuth: asked.azimuth + gap.azimuth, elevation: asked.elevation + gap.elevation)
        pose.eye = Swift.max(gap.eye.applied(to: asked.eye), pose.radius)
        return pose
    }

    private func closeGap(_ dt: Double) {
        guard !gap.isClosed else { return }
        let left = exp(-homeGlideRate * dt)
        gap.target = gap.target * left
        gap.radius.open *= left
        gap.eye.open *= left
        gap.azimuth *= left
        gap.elevation *= left
        settleGap()
    }

    private func settleGap() {
        let scale = Swift.max(1, abs(base.radius))
        // Only a flat view shows an eye apart from the radius, so only there is it waited for.
        if gap.target.length <= 1e-9 * scale, gap.radius.isClosed(scale: scale),
           !isOrthographic || gap.eye.isClosed(scale: scale),
           abs(gap.azimuth) <= 1e-9, abs(gap.elevation) <= 1e-9 { gap = PoseGap() }
    }

    /// A finite move's eased value at `clock`: `from` until it starts, `to` once
    /// its `duration` has run.
    private func eased(_ from: Double, _ to: Double, _ duration: Double,
                       _ curve: Easing, _ clock: Double) -> Double {
        guard duration > 0 else { return to }
        if clock <= 0 { return from }
        if clock >= duration { return to }
        return Double.lerp(from, to, curve(clock / duration))
    }

    /// Where a finite move's eased part ends, read from the base.
    private func end(of move: CameraMove) -> SIMD2<Double> {
        switch move.kind {
        case let .pushIn(factor, _, _), let .pullOut(factor, _, _):
            return SIMD2(base.radius * factor, base.elevation)
        case let .tilt(to, _, _):
            return SIMD2(base.radius, to)
        case let .orbitAndRise(_, rise, _):
            return SIMD2(base.radius, base.elevation + rise)
        case .reveal, .turntable, .sway, .handheld:
            return SIMD2(base.radius, base.elevation)
        }
    }

    /// The pose `move` asks for at its clock. Read from the base every frame, so a
    /// base that glides after a changed framing carries the whole move with it.
    private func asked(of move: CameraMove) -> Pose {
        var asked = base

        let end = end(of: move), clock = moveClock - easedStart
        switch move.kind {
        case let .pushIn(_, duration, curve), let .pullOut(_, duration, curve):
            if !radiusHeld {
                asked.radius = shortOfTheTarget(eased(easedFrom?.radius ?? base.radius, end.x, duration, curve, clock), end: end.x)
            }
        case let .tilt(_, duration, curve):
            if !elevationHeld {
                asked.elevation = eased(easedFrom?.elevation ?? base.elevation, end.y, duration, curve, clock)
            }
        case let .orbitAndRise(_, _, duration):
            if !elevationHeld {
                asked.elevation = eased(easedFrom?.elevation ?? base.elevation, end.y, duration, .easeInOut, clock)
            }
        case let .reveal(duration, curve):
            if !radiusHeld {
                asked.radius = shortOfTheTarget(eased(easedFrom?.radius ?? base.radius * 0.45, end.x, duration, curve, clock), end: end.x)
            }
            if !elevationHeld {
                let low = Swift.max(0.05, base.elevation * 0.35)
                asked.elevation = eased(easedFrom?.elevation ?? low, end.y, duration, curve, clock)
            }
        case .turntable, .sway, .handheld:
            break
        }

        // What the clock has turned so far, with what a tuned speed left to add.
        let phase = phaseShift + moveClock * move.speed
        switch move.kind {
        case .turntable, .orbitAndRise:
            asked.azimuth = base.azimuth + phase
        case let .sway(amplitude, _):
            asked.azimuth = base.azimuth + amplitude * sin(phase)
        case let .handheld(amount, _):
            // Three stretches of the one line, far enough apart never to meet
            // within the field's period of 256.
            asked.azimuth = base.azimuth + breath.signedValue(phase) * amount
            asked.elevation = base.elevation + breath.signedValue(phase + 64) * amount
            asked.radius = base.radius * (1 + breath.signedValue(phase + 128) * amount)
        case .pushIn, .pullOut, .tilt, .reveal:
            break   // radius / elevation already taken from the eased part
        }
        return asked
    }

    /// A push goes toward the target and not onto it or out the other side. One whose
    /// curve overshoots that far stops a billionth of the way out (further, around a
    /// target so far from the origin that a billionth is lost in its coordinates), or
    /// where the move ends when that is nearer still. That leaves a direction to look in. Any
    /// distance the curve reaches on this side of the target is the move's own.
    private func shortOfTheTarget(_ radius: Double, end: Double) -> Double {
        let least = Swift.max(base.radius * 1e-9, base.target.length.ulp * 100)
        return Swift.max(radius, end > 0 ? Swift.min(least, end) : least)
    }

    // MARK: Interactive move (auto-orbit the viewer can take over)

    /// Play `move` as an auto-orbit the viewer can grab. A drag / dolly / pan hands
    /// off to the interactive controller; after `idleTimeout` seconds of no input the
    /// pose eases back over `returnDuration` seconds to the home framing and the
    /// move resumes. Reuses `updateMove` and `updateControl` for the two halves, so
    /// it adds only the phase bookkeeping and the return blend.
    func updateInteractiveMove(_ move: CameraMove, input: CameraInput, dt: Double,
                               viewportHeight: Double, idleTimeout: Double,
                               returnDuration: Double) {
        // Any fresh touch (in driving or returning) hands off to the controller this
        // very frame, so the input that started it (a scroll tick included) lands.
        let interacting = isInteracting(input)
        if interacting && interactivePhase != .manual {
            if interactivePhase == .returning {          // the hands take the pose on screen
                goal = pose
                lastMode = .none
                restsAtHome = false
            }
            interactivePhase = .manual
            idleClock = 0
        }

        switch interactivePhase {
        case .driving:
            advanceMove(move, dt: dt)

        case .manual:
            updateControl(input: input, dt: dt, viewportHeight: viewportHeight)
            if interacting || snapActive {
                idleClock = 0
            } else {
                idleClock += dt
                if idleClock >= idleTimeout { beginReturn(to: move) }
            }

        case .returning:
            advanceReturn(move, dt: dt, returnDuration: returnDuration)
        }
    }

    /// Whether this frame's input is the viewer driving the camera: an orbit drag, a
    /// pan (right-drag or modifier-drag), or a scroll or pinch dolly.
    private func isInteracting(_ input: CameraInput) -> Bool {
        let panModifier = input.modifiers.contains(.shift) || input.modifiers.contains(.option)
        let isOrbit = input.leftPressed && !panModifier
        let isPan = input.rightPressed || (input.leftPressed && panModifier)
        return isOrbit || isPan || input.scrollDeltaY != 0 || input.pinchScale != 1
    }

    /// Snapshot the viewer's pose, restart the move from the *home* framing (so the
    /// blend's destination is the sketch's own shot, still orbiting), then hold the
    /// displayed pose at the viewer's pose; the return blends in from there.
    private func beginReturn(to move: CameraMove) {
        returnFrom = pose
        returnSpan = 0

        // The move runs from the home framing, clock 0, under the viewer's pose.
        start(move, from: Pose(target: home.target, radius: home.radius,
                               azimuth: home.azimuth, elevation: home.elevation))
        lastMode = .move
        restsAtHome = true

        returnClock = 0
        returnToAzimuth = nil
        interactivePhase = .returning
    }

    /// Ease from the viewer's pose toward the home framing's orbit; when the blend
    /// completes the move owns the pose again. The move keeps advancing underneath,
    /// so the destination is a live orbit, not a frozen frame.
    private func advanceReturn(_ move: CameraMove, dt: Double, returnDuration: Double) {
        // Another kind of move chosen on the way: it starts at home too, and the
        // way there starts again from here.
        if let active = activeMove, !active.isSameKind(as: move) { beginReturn(to: move) }
        if returnSpan > 0, returnDuration != returnSpan { returnClock *= returnDuration / returnSpan }
        returnSpan = returnDuration
        returnClock += dt
        let t = returnDuration > 0 ? Swift.min(returnClock / returnDuration, 1) : 1
        let e = easeInOut(t)

        advanceMove(move, dt: dt)         // the home framing's pose, still orbiting
        let move = pose

        // Wrap the destination onto the viewer's winding once, then follow the
        // move's own increments (small per frame, so they never wrap); see
        // `returnToAzimuth`. At the end the blend lands on the move's azimuth
        // modulo a full turn, which is the same pose.
        if let unwrapped = returnToAzimuth {
            returnToAzimuth = unwrapped + shortestArc(move.azimuth - returnMoveAzimuth)
        } else {
            returnToAzimuth = returnFrom.azimuth + shortestArc(move.azimuth - returnFrom.azimuth)
        }
        returnMoveAzimuth = move.azimuth

        var onTheWay = move
        onTheWay.azimuth = returnToAzimuth!
        pose = between(returnFrom, onTheWay, e)

        if returnClock >= returnDuration { interactivePhase = .driving }
    }

    /// The pose `share` of the way from one to another. All the way is the other one
    /// itself: what is left of a subtraction from a far larger distance is not.
    private func between(_ a: Pose, _ b: Pose, _ share: Double) -> Pose {
        guard share < 1 else { return b }
        var pose = Pose(target: a.target.lerp(to: b.target, share),
                        radius: a.radius + (b.radius - a.radius) * share,
                        azimuth: a.azimuth + (b.azimuth - a.azimuth) * share,
                        elevation: a.elevation + (b.elevation - a.elevation) * share)
        pose.eye = a.eye + (b.eye - a.eye) * share
        return pose
    }

    /// Hermite smoothstep (flat slope at both ends), so the return ramps in and out
    /// smoothly (the orbit's angular velocity rises from rest to full).
    private func easeInOut(_ t: Double) -> Double { t * t * (3 - 2 * t) }

    /// `angle`, or the same direction some whole turns away when that is nearer to
    /// `other`.
    private func nearest(_ angle: Double, to other: Double) -> Double {
        abs(angle - other) <= .pi ? angle : other + shortestArc(angle - other)
    }

    /// The signed angular difference wrapped to (-π, π], the shortest way around.
    private func shortestArc(_ angle: Double) -> Double {
        var diff = angle.truncatingRemainder(dividingBy: .tau)
        if diff > .pi { diff -= .tau }
        if diff < -.pi { diff += .tau }
        return diff
    }

    // MARK: View snap (the scene-inspection standard views)

    /// An in-progress snap toward a canonical angle, eased over `snapDuration`.
    /// While active it overrides whatever the per-frame motion produced, so the
    /// camera glides to the view regardless of which driver is running.
    private var snapActive = false
    private var snapClock = 0.0
    private var snapDuration = 0.0
    private var snapFrom = Pose(target: .zero, radius: 10, azimuth: 0, elevation: 0.3)
    private var snapTo = Pose(target: .zero, radius: 10, azimuth: 0, elevation: 0.3)
    /// A view asked for before the first camera call framed the shot.
    private var viewWhenFramed: (view: CameraView, animated: Bool, duration: Double)?

    /// The isometric three-quarter elevation: tilted so the three axes foreshorten
    /// equally (45° around, `asin(1/√3)` up).
    private static let isoElevation = asin(1.0 / sqrt(3.0))

    /// Begin a snap to a canonical inspection angle. `reset` restores the home
    /// framing (target, radius, and angle); the others keep the current target and
    /// radius and only swing the orbit angle. `animated: false` (or a non-positive
    /// `duration`) cuts instantly.
    func requestView(_ view: CameraView, animated: Bool, duration: Double) {
        // Asked before there is a shot to look at (in `setup()`, or ahead of the
        // first camera call), it waits for the one that frames it.
        guard seeded else {
            viewWhenFramed = (view, animated, duration)
            return
        }
        // The view takes the angle (a reset, the whole pose) of where the camera was
        // going, and the center and distance still on their way arrive with it.
        var to = destination
        switch view {
        case .reset:
            to = Pose(target: home.target, radius: home.radius, azimuth: home.azimuth, elevation: home.elevation)
        case .front:  to.azimuth = 0;          to.elevation = 0
        case .back:   to.azimuth = .pi;        to.elevation = 0
        case .right:  to.azimuth = .pi / 2;    to.elevation = 0
        case .left:   to.azimuth = -.pi / 2;   to.elevation = 0
        case .top:    to.azimuth = 0;          to.elevation = maxElevation
        case .bottom: to.azimuth = 0;          to.elevation = -maxElevation
        case .isometric: to.azimuth = .pi / 4; to.elevation = CameraRig.isoElevation
        }
        to.elevation = clampedElevation(to.elevation)
        to.azimuth = azimuth + shortestArc(to.azimuth - azimuth)
        restsAtHome = view == .reset

        // Where the camera is going changes now, and the glide is only how it gets
        // there: a driver that changes on the way, or a framing edited on the way,
        // finds the view already in the pose it goes on from.
        if lastMode == .move, driver == .move, let move = activeMove {
            settle(move, into: to, home: view == .reset)
        } else {
            // A showcase holds the view, and goes home after it has been left alone.
            if driver == .showcase {
                interactivePhase = .manual
                idleClock = 0
            }
            goal = to
            lastMode = .none
        }

        // The hands keep where they left a flat view's eye, zoomed wider than it stands.
        // The view lands on what is shown of that.
        snapFrom = pose
        snapTo = to
        snapTo.stretch = Swift.max(to.stretch, 1)
        snapClock = 0
        snapDuration = duration
        snapActive = animated && duration > 0
        if !snapActive { land(on: snapTo) }
    }

    /// While a snap is in progress, override this frame's pose with the eased blend
    /// toward the canonical angle. Called by the `Sketch` after its per-frame update
    /// and before `makeCamera`. Returns whether the snap owned the pose this frame.
    @discardableResult
    func applyViewSnap(dt: Double) -> Bool {
        // A view that waited for the first frame starts now, with the shot framed
        // and its driver running, so it is handed back like any other.
        if seeded, let waiting = viewWhenFramed {
            viewWhenFramed = nil
            requestView(waiting.view, animated: waiting.animated, duration: waiting.duration)
        }
        guard snapActive else { return false }
        snapClock += dt
        let t = snapDuration > 0 ? Swift.min(snapClock / snapDuration, 1) : 1
        let e = easeInOut(t)
        if t < 1 {
            pose = between(snapFrom, snapTo, e)
        } else {
            snapActive = false
            land(on: snapTo)
        }
        return true
    }

    /// Stand on the view. The driver has it already, so what is left to close is only
    /// what changed while the camera was on its way there.
    private func land(on view: Pose) {
        pose = view
        if lastMode == .move, let move = activeMove {
            openGap(from: asked(of: move), to: view)
        } else {
            // An angle edited on the way was taken near to where the camera was then.
            goal.azimuth = nearest(goal.azimuth, to: view.azimuth)
        }
    }

    /// The move takes the angle of a view as its own and goes on from it. The
    /// distance and the center a view does not touch stay the move's (a reset takes
    /// the home's, as the last camera call framed it), so a push keeps going where it
    /// was going and a framing changed meanwhile still arrives.
    private func settle(_ move: CameraMove, into view: Pose, home goesHome: Bool) {
        let finished = move.easedDuration.map { moveClock - easedStart >= $0 } ?? false

        if goesHome {
            base.target = view.target
            base.radius = view.radius
            base.stretch = view.stretch
        }
        base.azimuth = view.azimuth
        base.elevation = view.elevation

        switch move.kind {
        case .turntable, .sway, .handheld:
            restartClock()
        case .orbitAndRise where finished:
            // The rise (the move's finite intro) already played. The endless orbit
            // goes on, its base put back by what the clock has turned so it passes
            // through this pose, and the height is the view's.
            base.azimuth -= phaseShift + moveClock * move.speed
            elevationHeld = true
        case .orbitAndRise:
            restartClock()
        case .pushIn, .pullOut, .tilt, .reveal:
            if finished || isReveal(move), goesHome {
                // Home is where the shot rests from now on; nothing replays.
                radiusHeld = true
                elevationHeld = true
            } else if goesHome {
                restartClock()
            } else if finished {
                elevationHeld = true
            } else {
                // Interrupted: the distance carries on to where it was going from
                // here, and so does a tilt. A reveal leaves the height to the view.
                easedStart = moveClock
                easedFrom = (view.radius, view.elevation)
                elevationHeld = isReveal(move)
            }
        }
        lastAsked = asked(of: move)
    }

    private func isReveal(_ move: CameraMove) -> Bool {
        if case .reveal = move.kind { true } else { false }
    }

    // MARK: Pose

    private func clampedElevation(_ e: Double) -> Double {
        Swift.min(Swift.max(e, -maxElevation), maxElevation)
    }

    /// The camera's right and up at a pose, used to pan the target across the focal
    /// plane.
    private func orbitBasis(azimuth: Double, elevation: Double) -> (right: Vector3, up: Vector3) {
        let basis = Camera3D.orbiting(radius: 1, azimuth: azimuth, elevation: elevation).basis
        return (basis.right, basis.up)
    }

    /// The current pose as a `Camera3D` orbiting the target, perspective by
    /// default, orthographic when `isOrthographic` is set. The orthographic framing
    /// is the perspective view's height at the target distance, so flipping
    /// projection doesn't jump the scale.
    ///
    /// A flat view the hands zoom is zoomed by its height alone: the eye stays as far
    /// out as it was, since walking it in would change nothing about the picture but
    /// what its near plane cuts off.
    func makeCamera(near: Double, far: Double) -> Camera3D {
        takeNear(near, far: far)
        let e = clampedElevation(elevation)
        guard isOrthographic else {
            var camera = Camera3D.orbiting(target: target, radius: radius, azimuth: azimuth,
                                           elevation: e, fieldOfView: fieldOfView,
                                           near: near, far: far)
            if let lens { camera.projection = .intrinsic(lens) }
            (camera.stereoLateral, camera.stereoConvergence) = stereo
            return camera
        }
        var camera = Camera3D.orbiting(target: target, radius: pose.eye,
                                       azimuth: azimuth, elevation: e, near: near, far: far)
        camera.projection = .orthographic(height: 2 * radius * tan(fieldOfView / 2))
        (camera.stereoLateral, camera.stereoConvergence) = stereo
        return camera
    }
}
