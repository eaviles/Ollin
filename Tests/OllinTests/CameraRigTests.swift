@testable import Ollin
import simd
import Testing

/// Pure CPU checks on `CameraRig`: the interactive controller's orbit / dolly /
/// pan responses and damping, and the cinematic-move pose, driven by synthetic
/// `CameraInput` rather than real events. No Metal, so these run everywhere.
@Suite
struct CameraRigTests {

    private let dt = 1.0 / 60
    private let height = 1000.0

    private func input(x: Double = 500, y: Double = 500, left: Bool = false, right: Bool = false,
                       mods: ModifierKeys = [], scroll: Double = 0) -> CameraInput {
        CameraInput(mouseX: x, mouseY: y, leftPressed: left, rightPressed: right,
                    modifiers: mods, scrollDeltaY: scroll)
    }

    private func fresh(radius: Double = 10, elevation: Double = 0.3) -> CameraRig {
        let rig = CameraRig()
        rig.frame(target: .zero, radius: radius, elevation: elevation, fieldOfView: .pi / 3)
        return rig
    }

    /// The first framing opens the shot; a later, different one moves the home
    /// without snapping the pose, so a reset goes to the latest framing.
    @Test func laterFramingMovesTheHomeNotThePose() {
        let rig = CameraRig()
        rig.frame(target: Vector3(1, 2, 3), radius: 8, azimuth: 0.5, elevation: 0.4, fieldOfView: .pi / 3)
        #expect(rig.radius == 8)
        #expect(rig.azimuth == 0.5)
        rig.frame(target: .zero, radius: 99, elevation: 0, fieldOfView: .pi / 4)
        #expect(rig.radius == 8)
        #expect(rig.home.radius == 99)
        rig.requestView(.reset, animated: false, duration: 0)
        #expect(rig.radius == 99)
        #expect(rig.target == .zero)
    }

    /// A turntable move advances the azimuth a full turn over its period.
    @Test func turntableSpins() {
        let rig = fresh(radius: 6)
        let start = rig.azimuth
        for _ in 0..<60 { rig.updateMove(.turntable(period: 4), dt: dt) }   // 1s of a 4s turn
        #expect(abs((rig.azimuth - start) - Double.tau * 0.25) < 0.05)
    }

    /// A rightward left-drag turns the azimuth and then settles to rest.
    @Test func orbitDragTurnsAndSettles() {
        let rig = fresh()
        rig.updateControl(input: input(left: true), dt: dt, viewportHeight: height)
        var x = 500.0
        for _ in 0..<40 { x += 5; rig.updateControl(input: input(x: x, left: true), dt: dt, viewportHeight: height) }
        for _ in 0..<400 { rig.updateControl(input: input(x: x), dt: dt, viewportHeight: height) }
        #expect(rig.azimuth < -1.0)                       // dragged right -> azimuth decreased

        let before = rig.azimuth                          // and it has settled
        rig.updateControl(input: input(x: x), dt: dt, viewportHeight: height)
        #expect(abs(rig.azimuth - before) < 1e-4)
    }

    /// A vertical drag changes the elevation.
    @Test func dragChangesElevation() {
        let rig = fresh()
        rig.updateControl(input: input(left: true), dt: dt, viewportHeight: height)
        var y = 500.0
        for _ in 0..<40 { y += 5; rig.updateControl(input: input(y: y, left: true), dt: dt, viewportHeight: height) }
        for _ in 0..<200 { rig.updateControl(input: input(y: y), dt: dt, viewportHeight: height) }
        #expect(abs(rig.elevation - 0.3) > 0.2)
    }

    /// Scrolling up dollies in (radius shrinks) and settles.
    @Test func scrollDolliesIn() {
        let rig = fresh(radius: 10)
        for _ in 0..<10 { rig.updateControl(input: input(scroll: 3), dt: dt, viewportHeight: height) }
        for _ in 0..<200 { rig.updateControl(input: input(), dt: dt, viewportHeight: height) }
        #expect(rig.radius < 9)
        #expect(rig.radius > 0)
    }

    /// A right-drag pans the target off the origin without orbiting.
    @Test func rightDragPans() {
        let rig = fresh()
        rig.updateControl(input: input(right: true), dt: dt, viewportHeight: height)
        var x = 500.0
        for _ in 0..<30 { x += 6; rig.updateControl(input: input(x: x, right: true), dt: dt, viewportHeight: height) }
        for _ in 0..<200 { rig.updateControl(input: input(x: x), dt: dt, viewportHeight: height) }
        #expect(rig.target.distance(to: .zero) > 0.1)
        #expect(abs(rig.azimuth) < 0.05)
    }

    /// A shift+left-drag pans too (the modifier route), not orbits.
    @Test func modifierDragPans() {
        let rig = fresh()
        rig.updateControl(input: input(left: true, mods: [.shift]), dt: dt, viewportHeight: height)
        var x = 500.0
        for _ in 0..<30 { x += 6; rig.updateControl(input: input(x: x, left: true, mods: [.shift]), dt: dt, viewportHeight: height) }
        for _ in 0..<200 { rig.updateControl(input: input(x: x), dt: dt, viewportHeight: height) }
        #expect(rig.target.distance(to: .zero) > 0.1)
        #expect(abs(rig.azimuth) < 0.05)
    }

    /// Even a hard vertical drag never tips the elevation past the pole.
    @Test func elevationStaysOffPole() {
        let rig = fresh()
        rig.updateControl(input: input(left: true), dt: dt, viewportHeight: height)
        var y = 500.0
        for _ in 0..<400 { y -= 20; rig.updateControl(input: input(y: y, left: true), dt: dt, viewportHeight: height) }
        for _ in 0..<100 { rig.updateControl(input: input(y: y), dt: dt, viewportHeight: height) }
        #expect(abs(rig.elevation) < Double.pi / 2)
        #expect(rig.makeCamera(near: 0.1, far: 100).eye.length.isFinite)
    }

    /// Frame a shot by hand, then a cinematic move departs from that pose.
    @Test func moveContinuesFromFramedPose() {
        let rig = fresh()
        rig.updateControl(input: input(left: true), dt: dt, viewportHeight: height)
        var x = 500.0
        for _ in 0..<30 { x += 5; rig.updateControl(input: input(x: x, left: true), dt: dt, viewportHeight: height) }
        for _ in 0..<120 { rig.updateControl(input: input(x: x), dt: dt, viewportHeight: height) }
        let framed = rig.azimuth
        rig.updateMove(.turntable(period: 100), dt: dt)   // slow, so frame 1 barely moves
        #expect(abs(rig.azimuth - framed) < 0.05)
    }

    /// Frame, drift, frame again, drift again: a move resumed after the hands
    /// departs from where the hands left the camera, not from where it first
    /// started, even when it is the same move.
    @Test func aResumedMoveDepartsFromTheHandsAgain() {
        let rig = fresh()
        let breathe = CameraMove.handheld(amount: 0)              // holds its base exactly
        for _ in 0..<10 { rig.updateMove(breathe, dt: dt) }
        rig.updateControl(input: input(left: true), dt: dt, viewportHeight: height)
        var x = 500.0
        for _ in 0..<30 { x += 5; rig.updateControl(input: input(x: x, left: true), dt: dt, viewportHeight: height) }
        for _ in 0..<300 { rig.updateControl(input: input(x: x), dt: dt, viewportHeight: height) }
        let framed = rig.azimuth
        #expect(abs(framed) > 0.5)
        rig.updateMove(breathe, dt: dt)
        #expect(abs(rig.azimuth - framed) < 1e-9)                 // what is left of the drag's coast
    }

    // MARK: Interactive move (auto-orbit the viewer can take over)

    private let move = CameraMove.turntable(period: 8)

    private func interactive(_ rig: CameraRig, _ inp: CameraInput,
                             idleTimeout: Double = 10, returnDuration: Double = 4) {
        rig.updateInteractiveMove(move, input: inp, dt: dt, viewportHeight: height,
                                  idleTimeout: idleTimeout, returnDuration: returnDuration)
    }

    /// While no one touches it, the auto-orbit just spins (the move drives).
    @Test func interactiveMoveSpinsWhenIdle() {
        let rig = fresh(radius: 6)
        let start = rig.azimuth
        for _ in 0..<60 { interactive(rig, input()) }     // 1s of a period-8 turn
        #expect(abs((rig.azimuth - start) - Double.tau / 8) < 0.05)
    }

    /// A drag hands off to the controller: the turntable stops advancing, and once
    /// released (still well within the idle window) the pose settles to rest rather
    /// than spinning on at the move's rate.
    @Test func dragInterruptsTheAutoOrbit() {
        let rig = fresh(radius: 6)
        for _ in 0..<30 { interactive(rig, input()) }     // let it spin a bit
        interactive(rig, input(left: true))
        var x = 500.0
        for _ in 0..<30 { x -= 6; interactive(rig, input(x: x, left: true)) }
        for _ in 0..<120 { interactive(rig, input(x: x)) }   // 2s idle (< 10), settles
        let a1 = rig.azimuth
        interactive(rig, input(x: x))
        // If the turntable were still active it would advance ~tau/8/60 ≈ 0.013 rad.
        #expect(abs(rig.azimuth - a1) < 1e-3)
    }

    /// After the idle timeout the camera glides back to the *opening* framing: a
    /// viewer who dollied in and tilted away ends up at the seeded radius/elevation.
    @Test func idleReturnsToOpeningFraming() {
        let rig = fresh(radius: 6, elevation: 0.3)
        func step(_ inp: CameraInput) { interactive(rig, inp, idleTimeout: 1, returnDuration: 1) }
        for _ in 0..<10 { step(input(scroll: 3)) }        // dolly in, away from radius 6
        step(input(left: true)); var y = 500.0
        for _ in 0..<30 { y += 6; step(input(y: y, left: true)) }   // tilt away from 0.3
        for _ in 0..<30 { step(input(y: y)) }             // 0.5s settle (< idle 1)
        #expect(rig.radius < 5.5)
        #expect(abs(rig.elevation - 0.3) > 0.1)
        for _ in 0..<300 { step(input()) }                // idle past timeout + full return
        #expect(abs(rig.radius - 6) < 0.05)
        #expect(abs(rig.elevation - 0.3) < 0.05)
    }

    /// No discontinuity at the manual→returning seam: the pose is held at the
    /// viewer's pose when the return begins and blends in from there.
    @Test func returnStartsWithoutAJump() {
        let rig = fresh(radius: 6)
        func step(_ inp: CameraInput) { interactive(rig, inp, idleTimeout: 1, returnDuration: 4) }
        step(input(left: true)); var x = 500.0
        for _ in 0..<20 { x += 4; step(input(x: x, left: true)) }
        var prev = rig.azimuth
        var maxJump = 0.0
        for _ in 0..<120 {                                // 2s, crosses the 1s seam at 60
            step(input(x: x))
            maxJump = Swift.max(maxJump, abs(rig.azimuth - prev))
            prev = rig.azimuth
        }
        #expect(maxJump < 0.1)                            // a seam jump would be far larger
    }

    /// Grabbing the camera again mid-return cancels it: the new input drives the
    /// pose instead of snapping back to the opening shot.
    @Test func interactionCancelsReturn() {
        let rig = fresh(radius: 6)
        func step(_ inp: CameraInput) { interactive(rig, inp, idleTimeout: 1, returnDuration: 4) }
        for _ in 0..<10 { step(input(scroll: 3)) }        // dolly in
        for _ in 0..<90 { step(input()) }                 // 1.5s: into the (4s) return
        let midReturn = rig.radius
        #expect(midReturn < 5.9)                          // not yet back at 6
        for _ in 0..<10 { step(input(scroll: 3)) }        // grab again, dolly further
        for _ in 0..<30 { step(input()) }                 // 0.5s settle (< idle 1)
        #expect(rig.radius < midReturn)                   // followed the new dolly, not the return
    }

    // MARK: Scene inspection views

    /// The true isometric elevation, `asin(1/√3)`, which `.isometric` snaps to.
    private let isoElevation = 0.6154797086703873

    /// A cut (animated: false) snaps the orbit angle to the canonical view at once,
    /// keeping the current center and distance.
    @Test func viewCutsToAxisAngle() {
        let rig = fresh(radius: 7)
        rig.requestView(.front, animated: false, duration: 0)
        #expect(abs(rig.azimuth) < 1e-9)
        #expect(abs(rig.elevation) < 1e-9)
        #expect(rig.radius == 7)                          // distance unchanged

        rig.requestView(.right, animated: false, duration: 0)
        #expect(abs(rig.azimuth - .pi / 2) < 1e-9)

        rig.requestView(.top, animated: false, duration: 0)
        #expect(rig.elevation == .pi / 2)                 // straight down, and the frame still holds
        #expect(abs(simd_determinant(rig.makeCamera(near: 0.1, far: 100).viewMatrix) - 1) < 1e-5)
    }

    /// `.isometric` is the three-quarter angle (45° around, `asin(1/√3)` up).
    @Test func theIsometricViewIsTheThreeQuarterAngle() {
        let rig = fresh()
        rig.requestView(.isometric, animated: false, duration: 0)
        #expect(abs(rig.azimuth - .pi / 4) < 1e-9)
        #expect(abs(rig.elevation - isoElevation) < 1e-9)
    }

    /// An animated snap glides to the target angle over its duration: partway it is
    /// between the start and the destination, and by the end it has arrived.
    @Test func viewGlidesToAngle() {
        let rig = fresh()
        rig.requestView(.right, animated: true, duration: 0.5)
        for _ in 0..<15 { rig.applyViewSnap(dt: dt) }     // 0.25s of 0.5
        #expect(rig.azimuth > 0.1 && rig.azimuth < .pi / 2 - 0.1)
        for _ in 0..<30 { rig.applyViewSnap(dt: dt) }     // finish
        #expect(abs(rig.azimuth - .pi / 2) < 1e-6)
    }

    /// `.reset` restores the full opening framing (target, radius, and angle), even
    /// after the viewer has dollied and panned away.
    @Test func resetRestoresOpeningFraming() {
        let rig = fresh(radius: 6, elevation: 0.3)
        for _ in 0..<10 { rig.updateControl(input: input(scroll: 3), dt: dt, viewportHeight: height) }
        rig.updateControl(input: input(right: true), dt: dt, viewportHeight: height)
        var x = 500.0
        for _ in 0..<30 { x += 6; rig.updateControl(input: input(x: x, right: true), dt: dt, viewportHeight: height) }
        for _ in 0..<60 { rig.updateControl(input: input(x: x), dt: dt, viewportHeight: height) }
        #expect(rig.radius < 5.5 || rig.target.distance(to: .zero) > 0.1)   // drifted away

        rig.requestView(.reset, animated: false, duration: 0)
        #expect(abs(rig.radius - 6) < 1e-9)
        #expect(abs(rig.elevation - 0.3) < 1e-9)
        #expect(abs(rig.azimuth) < 1e-9)
        #expect(rig.target.distance(to: .zero) < 1e-9)
    }

    /// Once an `orbitAndRise` has finished its rise, a view snap hands the pose back
    /// to the continuing orbit without replaying the rise: the elevation holds at the
    /// snapped angle (instead of climbing by another rise after every snap) while the
    /// azimuth keeps turning through the snapped pose.
    @Test func orbitAndRiseHoldsElevationAfterSnap() {
        let rig = fresh(elevation: 0.3)
        rig.driver = .move
        let move = CameraMove.orbitAndRise(period: 8, rise: 0.4, in: 1)
        for _ in 0..<120 { rig.updateMove(move, dt: dt) }        // 2s: the 1s rise has played
        #expect(abs(rig.elevation - 0.7) < 1e-6)

        rig.requestView(.front, animated: false, duration: 0)    // snaps elevation to 0
        let snapped = rig.azimuth
        for _ in 0..<60 { rig.updateMove(move, dt: dt) }         // 1s more of the orbit
        #expect(abs(rig.elevation) < 1e-6)                       // held, not risen again
        #expect(abs((rig.azimuth - snapped) - Double.tau / 8) < 0.05)   // still turning, no jump
    }

    /// After a snap, interactive control resumes from the snapped pose with no jump
    /// (the hand-back resyncs the controller's goal to it).
    @Test func controlResumesFromSnappedPose() {
        let rig = fresh(radius: 6)
        rig.requestView(.right, animated: false, duration: 0)   // driver defaults to .control
        let snapped = rig.azimuth
        for _ in 0..<60 { rig.updateControl(input: input(), dt: dt, viewportHeight: height) }
        #expect(abs(rig.azimuth - snapped) < 1e-3)              // held, not drifted
    }

    /// The axis widget's Ortho|Perspective toggle drives `isOrthographic`: the rig
    /// builds a perspective camera by default and an orthographic one when set, with
    /// the orthographic height matching the perspective frustum at the target
    /// distance (2·radius·tan(fov/2)) so flipping projection leaves the scale put.
    @Test func orthographicToggleMatchesFramedScale() {
        let rig = fresh(radius: 10)
        guard case .perspective = rig.makeCamera(near: 0.1, far: 100).projection else {
            Issue.record("default projection should be perspective"); return
        }
        rig.isOrthographic = true
        guard case .orthographic(let h) = rig.makeCamera(near: 0.1, far: 100).projection else {
            Issue.record("isOrthographic should produce an orthographic projection"); return
        }
        #expect(abs(h - 2 * 10 * tan((.pi / 3) / 2)) < 1e-9)
    }

    // MARK: Seeding from an authored camera

    /// The orbit decomposition inverts `Camera3D.orbiting` exactly: an orbit
    /// camera comes back as the parameters that built it.
    @Test func orbitPoseRoundTripsAnOrbitingCamera() {
        let cam = Camera3D.orbiting(target: Vector3(1, 2, 3), radius: 8,
                                    azimuth: 0.7, elevation: 0.4,
                                    fieldOfView: 1.1)
        let pose = cam.orbitPose
        #expect((pose.target - Vector3(1, 2, 3)).length < 1e-9)
        #expect(abs(pose.radius - 8) < 1e-9)
        #expect(abs(pose.azimuth - 0.7) < 1e-9)
        #expect(abs(pose.elevation - 0.4) < 1e-9)
        #expect(abs(pose.fieldOfView - 1.1) < 1e-12)
        #expect(!pose.orthographic)
    }

    /// Seeding the rig from an arbitrary authored camera reproduces its shot:
    /// `makeCamera` lands on the same eye and view axis (up snaps to y-up, the
    /// rig's one convention).
    @Test func seededRigReproducesAnAuthoredCamera() {
        let cam = Camera3D.perspective(eye: Vector3(4, 3, -2), target: Vector3(0.5, 1, 0),
                                       fieldOfView: 0.9, near: 0.25, far: 60)
        let pose = cam.orbitPose
        let rig = CameraRig()
        rig.frame(target: pose.target, radius: pose.radius, azimuth: pose.azimuth,
                 elevation: pose.elevation, fieldOfView: pose.fieldOfView,
                 orthographic: pose.orthographic)
        let made = rig.makeCamera(near: cam.near, far: cam.far)
        #expect((made.eye - cam.eye).length < 1e-9)
        #expect((made.target - cam.target).length < 1e-9)
        #expect(made.near == cam.near)
        #expect(made.far == cam.far)
        guard case .perspective(let fov) = made.projection else {
            Issue.record("expected a perspective projection"); return
        }
        #expect(abs(fov - 0.9) < 1e-12)
    }

    /// An authored orthographic camera opens the rig flat, its frame height
    /// mapped to the field of view at the target distance so the seeded shot
    /// shows the authored extent, and toggling projections holds the scale.
    @Test func orthographicCameraSeedsAnOrthographicRig() {
        let cam = Camera3D.orthographic(eye: Vector3(0, 0, 10), target: .zero, height: 5)
        let pose = cam.orbitPose
        #expect(pose.orthographic)
        let rig = CameraRig()
        rig.frame(target: pose.target, radius: pose.radius, azimuth: pose.azimuth,
                 elevation: pose.elevation, fieldOfView: pose.fieldOfView,
                 orthographic: pose.orthographic)
        guard case .orthographic(let h) = rig.makeCamera(near: 0.1, far: 100).projection else {
            Issue.record("expected an orthographic projection"); return
        }
        #expect(abs(h - 5) < 1e-9)

    }

    /// The menu's toggle has the last word while the sketch goes on framing the
    /// shot the same way, a toggle nobody touched says nothing, and a sketch that
    /// frames the shot the other way is followed.
    @Test func theProjectionIsTheShotsUntilTheViewerPicksOne() {
        let rig = CameraRig()
        func shot(flat: Bool) {
            rig.frame(target: .zero, radius: 10, elevation: 0.3, fieldOfView: .pi / 3, orthographic: flat)
        }
        rig.takeProjection(orthographic: nil)
        shot(flat: true)
        rig.takeProjection(orthographic: nil)
        shot(flat: true)
        #expect(rig.isOrthographic, "an untouched toggle turned a flat shot into a perspective one")
        rig.takeProjection(orthographic: false)
        shot(flat: true)
        #expect(!rig.isOrthographic, "the sketch's framing undid the viewer's toggle")
        rig.takeProjection(orthographic: true)
        shot(flat: false)
        #expect(!rig.isOrthographic, "the sketch framed the shot in perspective and was not followed")
        #expect(rig.framedOrthographic == false)
    }

    // MARK: The framing follows the call's arguments

    /// Hand `rig` the framing for one frame, `radius` and `fieldOfView` the parts
    /// a test changes.
    private func frame(_ rig: CameraRig, radius: Double = 10, elevation: Double = 0.3,
                       fieldOfView: Double = .pi / 3) {
        rig.frame(target: .zero, radius: radius, elevation: elevation, fieldOfView: fieldOfView)
    }

    /// The same framing every frame changes nothing: under every move, a rig
    /// handed its framing on every frame poses exactly as one handed it once.
    @Test func aConstantFramingMovesNothing() {
        let moves: [CameraMove] = [.turntable(period: 8), .pushIn(), .tilt(to: 0.9),
                                   .orbitAndRise(), .reveal(), .handheld(), .sway()]
        for move in moves {
            let everyFrame = fresh(), once = fresh()
            for _ in 0..<200 {
                frame(everyFrame)
                everyFrame.updateMove(move, dt: dt)
                once.updateMove(move, dt: dt)
                #expect(everyFrame.azimuth == once.azimuth)
                #expect(everyFrame.elevation == once.elevation)
                #expect(everyFrame.radius == once.radius)
                #expect(everyFrame.fieldOfView == once.fieldOfView)
            }
        }
    }

    /// Each move's pose at four frames, as (frame, radius, azimuth, elevation), taken
    /// from the rig before its state was reworked.
    nonisolated private static let posesOfRecord: [(CameraMove, [(Int, Double, Double, Double)])] = [
        (.turntable(period: 12), [
            (0, 10.0, 0.7, 0.4),
            (35, 10.0, 1.0054326190990077, 0.4),
            (120, 10.0, 1.7471975511965965, 0.4),
            (240, 10.0, 2.7943951023931906, 0.4),
        ]),
        (.sway(amplitude: 0.4, period: 5), [
            (0, 10.0, 0.7, 0.4),
            (35, 10.0, 0.9676522425435433, 0.4),
            (120, 10.0, 0.9351141009169901, 0.4),
            (240, 10.0, 0.31957739348193703, 0.4),
        ]),
        (.pushIn(by: 0.45, in: 2), [
            (0, 10.0, 0.7, 0.4),
            (35, 9.454137731481481, 0.7, 0.4),
            (120, 4.5, 0.7, 0.4),
            (240, 4.5, 0.7, 0.4),
        ]),
        (.pushIn(by: 0.09125, in: 1, curve: .easeOutBack), [
            (0, 10.0, 0.7, 0.4),
            (35, 0.003873585792822709, 0.7, 0.4),
            (120, 0.9125, 0.7, 0.4),
            (240, 0.9125, 0.7, 0.4),
        ]),
        (.pullOut(by: 1.8, in: 2), [
            (0, 10.0, 0.7, 0.4),
            (35, 10.793981481481483, 0.7, 0.4),
            (120, 18.0, 0.7, 0.4),
            (240, 18.0, 0.7, 0.4),
        ]),
        (.tilt(to: 1.1, in: 2), [
            (0, 10.0, 0.7, 0.4),
            (35, 10.0, 0.7, 0.4694733796296297),
            (120, 10.0, 0.7, 1.1),
            (240, 10.0, 0.7, 1.1),
        ]),
        (.orbitAndRise(), [
            (0, 10.0, 0.7, 0.4),
            (35, 10.0, 1.0054326190990077, 0.401837920096022),
            (120, 10.0, 1.7471975511965965, 0.47407407407407387),
            (240, 10.0, 2.7943951023931906, 0.8259259259259248),
        ]),
        (.reveal(), [
            (0, 4.5, 0.7, 0.13999999999999999),
            (35, 7.124924982853225, 0.7, 0.2640873628257888),
            (120, 9.796296296296294, 0.7, 0.39037037037037026),
            (240, 10.0, 0.7, 0.4),
        ]),
        (.handheld(), [
            (0, 10.0, 0.7, 0.4),
            (35, 10.056037808641982, 0.6943962191358024, 0.40560378086419724),
            (120, 10.0, 0.7000000000000003, 0.4),
            (240, 10.0, 0.7000000000000006, 0.3999999999999989),
        ]),
        (.autoOrbit(), [
            (0, 10.0, 0.7, 0.4),
            (35, 10.0, 0.8527163095495038, 0.4),
            (120, 10.0, 1.2235987755982982, 0.4),
            (240, 10.0, 1.7471975511965951, 0.4),
        ]),
    ]

    /// With constant arguments and nobody at the mouse, every move is where it has
    /// always been, played plainly and as a showcase, in perspective and flat.
    @Test func everyMoveIsWhereItWas() {
        let nobody = CameraInput(mouseX: 5, mouseY: 5, leftPressed: false, rightPressed: false, modifiers: [], scrollDeltaY: 0)
        for (move, poses) in Self.posesOfRecord {
            for showcase in [false, true] {
                for flat in [false, true] {
                    let rig = CameraRig()
                    var due = poses
                    for n in 0...240 {
                        rig.frame(target: Vector3(1, 2, 3), radius: 10, azimuth: 0.7, elevation: 0.4, fieldOfView: 0.9, orthographic: flat)
                        if showcase {
                            rig.updateInteractiveMove(move, input: nobody, dt: dt, viewportHeight: 1000, idleTimeout: 10, returnDuration: 4)
                        } else {
                            rig.updateMove(move, dt: dt)
                        }
                        guard let pose = due.first, pose.0 == n else { continue }
                        due.removeFirst()
                        let eye = rig.makeCamera(near: 0.1, far: 100).eye
                        let far = eye.distance(to: Vector3(1, 2, 3))
                        #expect(abs(rig.radius - pose.1) < 1e-12 && abs(rig.azimuth - pose.2) < 1e-12 && abs(rig.elevation - pose.3) < 1e-12
                                && abs(far - pose.1) < 1e-9, "\(move), showcase \(showcase), flat \(flat), frame \(n)")
                    }
                }
            }
        }
    }

    /// Under a move, a changed radius glides the move's base there and lands on
    /// it exactly, while the turn the move adds keeps time with a rig that was
    /// framed at that radius all along.
    @Test func aMoveGlidesToAChangedRadius() {
        let move = CameraMove.turntable(period: 8)
        let tuned = fresh(radius: 10), framedThere = fresh(radius: 14)
        for n in 0..<240 {
            frame(tuned, radius: n < 30 ? 10 : 14)
            tuned.updateMove(move, dt: dt)
            framedThere.updateMove(move, dt: dt)
            if n == 30 { #expect(tuned.radius > 10 && tuned.radius < 11) }   // gliding, not cut
            if n == 66 { #expect(tuned.radius > 13.8 && tuned.radius < 14) }  // most of the way at 0.6 s
        }
        #expect(tuned.radius == 14)
        #expect(tuned.azimuth == framedThere.azimuth)
        #expect(tuned.elevation == framedThere.elevation)
        #expect(tuned.home.radius == 14)
    }

    /// A finite move's eased part rides on the gliding base: a push-in retuned
    /// mid-move ends at the new radius times its factor, as a push-in framed
    /// there from the start does.
    @Test func aPushInFollowsItsRetunedBase() {
        let move = CameraMove.pushIn(by: 0.5, in: 2)
        let tuned = fresh(radius: 10), framedThere = fresh(radius: 6)
        for n in 0..<300 {
            frame(tuned, radius: n < 20 ? 10 : 6)
            tuned.updateMove(move, dt: dt)
            framedThere.updateMove(move, dt: dt)
        }
        #expect(tuned.radius == 3)
        #expect(framedThere.radius == 3)
    }

    /// Only the parts whose argument changed glide: a move that departed from a
    /// hand-framed angle keeps that angle when only the distance is retuned.
    @Test func onlyAChangedPartGlides() {
        let rig = fresh(radius: 10)
        rig.updateControl(input: input(left: true), dt: dt, viewportHeight: height)
        var x = 500.0
        for _ in 0..<30 { x += 5; rig.updateControl(input: input(x: x, left: true), dt: dt, viewportHeight: height) }
        for _ in 0..<300 { rig.updateControl(input: input(x: x), dt: dt, viewportHeight: height) }
        let handAngle = rig.azimuth
        #expect(abs(handAngle) > 0.5)

        let still = CameraMove.turntable(period: 0)              // a move that adds no turn
        for n in 0..<240 {
            frame(rig, radius: n < 10 ? 10 : 12)
            rig.updateMove(still, dt: dt)
        }
        #expect(rig.radius == 12)
        #expect(abs(rig.azimuth - handAngle) < 1e-9)              // what is left of the drag's coast
    }

    /// Under the controller, a changed framing moves the camera while it still
    /// rests at home; once the viewer has moved it, the change moves only the
    /// home (the pose stays exactly where a rig whose framing never changed
    /// keeps it), and a reset goes there.
    @Test func theControllerFollowsUntilTheViewerTakesIt() {
        let rig = fresh(radius: 10)
        for n in 0..<180 {
            frame(rig, radius: n < 10 ? 10 : 12)
            rig.updateControl(input: input(), dt: dt, viewportHeight: height)
        }
        #expect(abs(rig.radius - 12) < 1e-6)

        let twin = fresh(radius: 12)
        for r in [rig, twin] {
            for _ in 0..<5 { frame(r, radius: 12); r.updateControl(input: input(scroll: 3), dt: dt, viewportHeight: height) }
        }
        for _ in 0..<180 {
            frame(rig, radius: 20)
            rig.updateControl(input: input(), dt: dt, viewportHeight: height)
            frame(twin, radius: 12)
            twin.updateControl(input: input(), dt: dt, viewportHeight: height)
        }
        #expect(rig.radius < 11.5)                               // dollied in
        #expect(abs(rig.radius - twin.radius) < 1e-6)            // and held there
        rig.requestView(.reset, animated: false, duration: 0)
        #expect(rig.radius == 20)                                 // the home moved
    }

    /// The viewer never changes the lens, so a changed field of view glides there
    /// under the controller even after the viewer has taken the camera.
    @Test func theLensFollowsUnderEveryDriver() {
        let rig = fresh(radius: 10)
        for _ in 0..<5 { frame(rig); rig.updateControl(input: input(scroll: 3), dt: dt, viewportHeight: height) }
        for _ in 0..<240 {
            frame(rig, fieldOfView: .pi / 4)
            rig.updateControl(input: input(), dt: dt, viewportHeight: height)
        }
        #expect(rig.fieldOfView == .pi / 4)
    }

    /// The showcase: a changed framing glides the auto-orbit while it drives;
    /// while the viewer holds the camera it moves only where the idle return
    /// goes, and the return lands on the new framing's orbit.
    @Test func theShowcaseReturnsToTheLatestFraming() {
        let rig = fresh(radius: 10), twin = fresh(radius: 12)
        func step(_ r: CameraRig, _ inp: CameraInput, radius: Double) {
            frame(r, radius: radius)
            interactive(r, inp, idleTimeout: 1, returnDuration: 1)
        }
        for n in 0..<180 {
            step(rig, input(), radius: n < 10 ? 10 : 12)
            step(twin, input(), radius: 12)
        }
        #expect(rig.radius == 12)                                 // the orbit followed

        for _ in 0..<5 {                                          // the viewer takes both
            step(rig, input(scroll: 3), radius: 12)
            step(twin, input(scroll: 3), radius: 12)
        }
        for _ in 0..<50 {                                         // within the idle wait
            step(rig, input(), radius: 16)
            step(twin, input(), radius: 12)
        }
        #expect(abs(rig.radius - twin.radius) < 1e-6)            // the viewer's pose holds
        for _ in 0..<240 { step(rig, input(), radius: 16) }       // the wait, then the return
        #expect(abs(rig.radius - 16) < 1e-9)
    }
}
