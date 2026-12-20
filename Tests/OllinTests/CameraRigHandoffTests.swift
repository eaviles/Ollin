@testable import Ollin
import Foundation
import Testing

/// The rig keeps the shot whole while its inputs change under it: a move whose
/// numbers are tuned stays the same move, a camera handed from one driver to
/// another starts where the last one left it, and a framing changed at any
/// moment arrives.
@Suite
struct CameraRigHandoffTests {

    private let dt = 1.0 / 60

    private func input(x: Double = 500, y: Double = 500, left: Bool = false,
                       scroll: Double = 0, pinch: Double = 1) -> CameraInput {
        CameraInput(mouseX: x, mouseY: y, leftPressed: left, rightPressed: false,
                    modifiers: [], scrollDeltaY: scroll, pinchScale: pinch)
    }

    private func frame(_ rig: CameraRig, radius: Double = 10, azimuth: Double = 0, elevation: Double = 0.3) {
        rig.frame(target: .zero, radius: radius, azimuth: azimuth, elevation: elevation, fieldOfView: .pi / 3)
    }

    private func fresh(radius: Double = 10, elevation: Double = 0.3) -> CameraRig {
        let rig = CameraRig()
        frame(rig, radius: radius, elevation: elevation)
        return rig
    }

    private func control(_ rig: CameraRig, _ inp: CameraInput? = nil) {
        rig.driver = .control
        rig.updateControl(input: inp ?? input(), dt: dt, viewportHeight: 1000)
        rig.applyViewSnap(dt: dt)
    }

    private func play(_ rig: CameraRig, _ move: CameraMove) {
        rig.driver = .move
        rig.updateMove(move, dt: dt)
        rig.applyViewSnap(dt: dt)
    }

    private func showcase(_ rig: CameraRig, _ move: CameraMove, _ inp: CameraInput? = nil) {
        rig.driver = .showcase
        rig.updateInteractiveMove(move, input: inp ?? input(), dt: dt, viewportHeight: 1000,
                                  idleTimeout: 1, returnDuration: 1)
        rig.applyViewSnap(dt: dt)
    }

    /// How far the eye went since `last`, as a share of its distance.
    private func jump(_ rig: CameraRig, from last: Camera3D) -> Double {
        let camera = rig.makeCamera(near: 0.1, far: 1000)
        return (camera.eye - last.eye).length / (last.eye - last.target).length
    }

    private func camera(_ rig: CameraRig) -> Camera3D { rig.makeCamera(near: 0.1, far: 1000) }

    // MARK: A move whose numbers change

    /// A turntable keeps turning while its period is tuned, at the speed the
    /// period says at each moment.
    @Test func aTurntableTurnsWhileItsPeriodIsTuned() {
        let rig = fresh()
        var expected = 0.0
        for n in 0...60 {
            let period = 8 + Double(n) / 60
            play(rig, .turntable(period: period))
            if n < 60 { expected += Double.tau / period * dt }
        }
        #expect(abs(rig.azimuth - expected) < 0.01, "turned \(rig.azimuth), not \(expected)")
    }

    /// Tuned and then left alone, a move rests where it would have been with
    /// its last numbers all along, the picture an export makes.
    @Test func aTunedMoveEndsWhereItsLastNumbersSay() {
        func settle(_ tuning: @escaping (Double) -> CameraMove) -> (tuned: CameraRig, steady: CameraRig) {
            let tuned = fresh(), steady = fresh()
            for n in 0..<600 {
                play(tuned, tuning(min(Double(n) / 60, 1)))
                play(steady, tuning(1))
            }
            return (tuned, steady)
        }
        let tunings: [(String, (Double) -> CameraMove)] = [
            ("push in", { .pushIn(by: 0.5 + 0.1 * $0, in: 1) }),
            ("pull out", { .pullOut(by: 2 + $0, in: 2) }),
            ("tilt", { .tilt(to: 0.6 + 0.3 * $0, in: 1.5) }),
            ("rise", { .orbitAndRise(period: 0, rise: 0.2 + 0.3 * $0, in: 2) }),
            ("reveal", { .reveal(in: 2 + $0) }),
            ("handheld", { .handheld(amount: 0.02 + 0.05 * $0, speed: 1) }),
            ("sway's width", { .sway(amplitude: 0.3 + 0.2 * $0, period: 4) }),
        ]
        for (name, tuning) in tunings {
            let (tuned, steady) = settle(tuning)
            #expect(abs(tuned.radius - steady.radius) < 1e-6, "\(name): \(tuned.radius), not \(steady.radius)")
            #expect(abs(tuned.elevation - steady.elevation) < 1e-6, "\(name): \(tuned.elevation), not \(steady.elevation)")
            #expect(abs(tuned.azimuth - steady.azimuth) < 1e-6, "\(name): \(tuned.azimuth), not \(steady.azimuth)")
        }
    }

    /// A finished push tuned afterwards goes to the new factor of the same
    /// distance, not to a factor of where the last one ended.
    @Test func aFinishedPushIsTunedNotRepeated() {
        let rig = fresh()
        for _ in 0..<120 { play(rig, .pushIn(by: 0.5, in: 1)) }
        #expect(abs(rig.radius - 5) < 1e-9)
        for _ in 0..<240 { play(rig, .pushIn(by: 0.6, in: 1)) }
        #expect(abs(rig.radius - 6) < 1e-6)
    }

    /// One tilt after another is two tilts: the second takes the time it asks for.
    @Test func aSecondTiltTakesItsOwnTime() {
        let rig = fresh()
        for _ in 0..<120 { play(rig, .tilt(to: 0.2, in: 1)) }
        #expect(abs(rig.elevation - 0.2) < 1e-9)
        for _ in 0..<31 { play(rig, .tilt(to: 0.8, in: 1)) }      // half way through
        #expect(abs(rig.elevation - 0.5) < 0.02, "at \(rig.elevation) half way")
        for _ in 0..<60 { play(rig, .tilt(to: 0.8, in: 1)) }
        #expect(abs(rig.elevation - 0.8) < 1e-9)
    }

    /// Tuning never jumps: from frame to frame the eye moves as it moves anyway.
    @Test func tuningAMoveNeverJumps() {
        let tunings: [(String, (Int) -> CameraMove)] = [
            ("sway", { .sway(amplitude: $0 < 150 ? 0.5 : 0.9, period: $0 < 250 ? 4 : 7) }),
            ("push", { .pushIn(by: $0 < 40 ? 0.5 : 0.8, in: $0 < 60 ? 2 : 3) }),
            ("rise", { .orbitAndRise(period: $0 < 100 ? 12 : 8, rise: $0 < 60 ? 0.5 : 0.2, in: 3) }),
            ("reveal", { .reveal(in: $0 < 60 ? 3 : 5) }),
            ("handheld", { .handheld(amount: $0 < 80 ? 0.04 : 0.1, speed: $0 < 200 ? 1 : 2) }),
        ]
        for (name, tuning) in tunings {
            let rig = fresh()
            play(rig, tuning(0))
            for n in 1..<400 {
                let last = camera(rig)
                play(rig, tuning(n))
                let moved = jump(rig, from: last)
                #expect(moved < 0.09, "\(name): \(moved) at frame \(n)")
            }
        }
    }

    /// Two moves through different curves are different moves.
    @Test func aMovesCurveIsPartOfIt() {
        #expect(CameraMove.pushIn(curve: .linear) != .pushIn(curve: .easeOut))
        #expect(CameraMove.tilt(to: 1, curve: .linear) != .tilt(to: 1, curve: .easeOut))
        #expect(CameraMove.reveal(curve: .linear) != .reveal(curve: .easeOut))
        #expect(CameraMove.pullOut(curve: .linear) == .pullOut(curve: .linear))
    }

    /// No push, and no curve that overshoots, carries the camera onto its
    /// subject or out the other side.
    @Test func aPushNeverPassesThroughItsSubject() {
        for move in [CameraMove.pushIn(by: 0, in: 1), .pushIn(by: 0.05, in: 1, curve: .easeOutBack),
                     .pushIn(by: -1, in: 1)] {
            let rig = fresh()
            let side = camera(rig).eye.normalized
            for _ in 0..<120 {
                play(rig, move)
                let eye = camera(rig).eye
                #expect(eye.length > 0)
                #expect(eye.normalized.dot(side) > 0.999, "the camera is on the other side, at \(eye)")
            }
        }
    }

    // MARK: From one driver to another

    /// A view asked for in the middle of a move leaves the picture where the
    /// view put it, and the move goes on from there.
    @Test func aViewDuringAMoveLandsWithoutACut() {
        for (name, move) in [("reveal", CameraMove.reveal(in: 3)), ("push", .pushIn(in: 3)),
                             ("pull", .pullOut(in: 3)), ("tilt", .tilt(to: 0.9, in: 3)),
                             ("rise", .orbitAndRise(in: 3)), ("turn", .turntable(period: 12)),
                             ("sway", .sway()), ("handheld", .handheld())] {
            let rig = fresh()
            for _ in 0..<30 { play(rig, move) }
            rig.requestView(.right, animated: true, duration: 0.6)
            for n in 0..<400 {
                let last = camera(rig)
                play(rig, move)
                let moved = jump(rig, from: last)
                #expect(moved < 0.12, "\(name): \(moved) at frame \(n)")
            }
        }
    }

    /// The opening shot interrupted by a view still opens to its full distance.
    @Test func aRevealInterruptedByAViewStillOpens() {
        let rig = fresh()
        for _ in 0..<30 { play(rig, .reveal(in: 3)) }
        rig.requestView(.right, animated: true, duration: 0.6)
        for _ in 0..<400 { play(rig, .reveal(in: 3)) }
        #expect(abs(rig.radius - 10) < 1e-6, "it stopped at \(rig.radius)")
        #expect(abs(rig.azimuth - .pi / 2) < 1e-6)
        #expect(abs(rig.elevation) < 1e-6)
    }

    /// Letting go of the showcase for the plain move, or the other way around,
    /// while the camera is still on its way home is not a cut.
    @Test func changingDriversOnTheWayHomeIsNotACut() {
        let move = CameraMove.turntable(period: 12)
        let hops: [(String, (Int) -> Bool)] = [("to the move and back", { $0 == 100 }), ("to the move", { $0 >= 100 })]
        for (name, hop) in hops {
            let rig = fresh()
            for _ in 0..<40 { showcase(rig, move, input(scroll: 2)) }       // dollied well in
            for n in 0..<600 {
                let last = camera(rig)
                if hop(n) { play(rig, move) } else { showcase(rig, move) }
                let moved = jump(rig, from: last)
                #expect(moved < 0.2, "\(name): \(moved) at frame \(n)")
            }
            #expect(abs(rig.radius - 10) < 1e-6, "\(name): it rests at \(rig.radius)")
        }
    }

    /// Another move chosen while the camera glides home still arrives home.
    @Test func anotherMoveChosenOnTheWayHomeStillArrives() {
        let rig = fresh()
        for _ in 0..<40 { showcase(rig, .turntable(period: 12), input(scroll: 2)) }
        for n in 0..<700 {
            let last = camera(rig)
            showcase(rig, n < 90 ? .turntable(period: 12) : .sway(amplitude: 0.2, period: 10))
            let moved = jump(rig, from: last)
            #expect(moved < 0.2, "\(moved) at frame \(n)")
        }
        #expect(abs(rig.radius - 10) < 1e-6, "it rests at \(rig.radius)")
        #expect(abs(rig.elevation - 0.3) < 1e-6)
    }

    // MARK: Around the back

    /// An angle that passes from one half turn to the other is the same angle,
    /// and the camera goes the short way under every driver.
    @Test func theBackOfTheCircleIsNotASeam() {
        let steps: [(String, (CameraRig) -> Void)] = [
            ("control", { self.control($0) }), ("move", { self.play($0, .turntable(period: 0)) }),
        ]
        for (name, step) in steps {
            let rig = CameraRig()
            frame(rig, azimuth: .pi - 0.02)
            step(rig)
            for n in 0..<200 {
                var azimuth = Double.pi - 0.02 + Double(n) * 0.001
                if azimuth > .pi { azimuth -= .tau }
                frame(rig, azimuth: azimuth)
                let last = camera(rig)
                step(rig)
                let moved = jump(rig, from: last)
                #expect(moved < 0.01, "\(name): \(moved) at frame \(n)")
            }
        }
    }

    // MARK: A framing changed at an awkward moment

    @Test func aFramingChangedWhileAResetGlidesArrives() {
        let steps: [(String, (CameraRig) -> Void)] = [
            ("control", { self.control($0) }), ("move", { self.play($0, .turntable(period: 0)) }),
        ]
        for (name, step) in steps {
            let rig = fresh()
            for _ in 0..<30 { step(rig) }
            rig.requestView(.reset, animated: true, duration: 0.6)
            for n in 0..<400 {
                frame(rig, radius: n < 15 ? 10 : 18)
                let last = camera(rig)
                step(rig)
                #expect(jump(rig, from: last) < 0.2, "\(name) at frame \(n)")
            }
            #expect(abs(rig.radius - 18) < 1e-6, "\(name): it rests at \(rig.radius)")
        }
    }

    @Test func aFramingChangedAsTheDriverChangesArrives() {
        let turn = CameraMove.turntable(period: 12), sway = CameraMove.sway()
        let drivers: [(String, (CameraRig) -> Void, (CameraRig) -> Void)] = [
            ("control to a move", { self.control($0) }, { self.play($0, sway) }),
            ("a move to control", { self.play($0, turn) }, { self.control($0) }),
            ("one move to another", { self.play($0, turn) }, { self.play($0, sway) }),
            ("a move to the showcase", { self.play($0, turn) }, { self.showcase($0, sway) }),
        ]
        for (name, before, after) in drivers {
            for early in [0, 3] {                     // on the very frame, or still on its way
                let rig = fresh()
                for n in 0..<600 {
                    frame(rig, radius: n < 60 - early ? 10 : 18)
                    if n < 60 { before(rig) } else { after(rig) }
                }
                #expect(abs(rig.radius - 18) < 1e-6, "\(name), \(early) frames early: it rests at \(rig.radius)")
            }
        }
    }

    // MARK: The ends of a zoom

    /// A wheel turned one way never moves the camera the other, wherever the
    /// shot was opened.
    @Test func aScrollNeverGoesTheOtherWay() {
        for opened in [0.02, 0.2, 10, 2e6] {
            let rig = CameraRig()
            frame(rig, radius: opened)
            control(rig)
            control(rig, input(scroll: 1))
            for _ in 0..<120 { control(rig) }
            #expect(rig.radius <= opened, "opened at \(opened), one tick in went to \(rig.radius)")
            let there = rig.radius
            control(rig, input(scroll: -1))
            for _ in 0..<120 { control(rig) }
            #expect(rig.radius >= there, "opened at \(opened), one tick out went to \(rig.radius)")
        }
        let small = CameraRig()
        frame(small, radius: 0.04)
        for _ in 0..<5 { control(small, input(scroll: 1)) }
        for _ in 0..<120 { control(small) }
        #expect(abs(small.radius - 0.04 * 0.8587340257) < 1e-5, "a small model can be walked around: \(small.radius)")
    }

    /// Scrolled in as far as it goes, the subject is still in the picture.
    @Test func theSubjectStaysInFrontOfTheNearPlane() {
        let rig = fresh()
        for _ in 0..<400 {
            control(rig, input(scroll: 1))
            let made = camera(rig)
            #expect((made.eye - made.target).length > made.near)
        }
    }

    // MARK: The hands

    /// A flick carries as far whatever the frame rate.
    @Test func aFlickCoastsTheSameAtAnyFrameRate() {
        func turned(_ fps: Double) -> Double {
            let rig = CameraRig()
            rig.frame(target: .zero, radius: 10, elevation: 0.2, fieldOfView: .pi / 3)
            let dt = 1 / fps
            func hand(_ x: Double, _ down: Bool) {
                rig.updateControl(input: .init(mouseX: x, mouseY: 400, leftPressed: down, rightPressed: false,
                                               modifiers: [], scrollDeltaY: 0), dt: dt, viewportHeight: 800)
            }
            hand(400, true)
            var x = 400.0
            for _ in 0..<Int(fps) { x += 300 * dt; hand(x, true) }       // 300 points a second, for one
            for _ in 0..<Int(fps * 6) { hand(x, false) }
            return abs(rig.azimuth)
        }
        // The hand covers the same ground in both, so what differs is the coast.
        let at30 = turned(30), at120 = turned(120)
        #expect(at120 > 300 * Double.tau / 800, "the flick did not carry")
        #expect(abs(at30 - at120) < 0.002 * at120, "\(at30) at 30 frames a second, \(at120) at 120")
    }

    /// A flat view is zoomed by its height. Its eye stays back, so nothing near the
    /// camera is cut away as the picture grows.
    @Test func zoomingAFlatViewCutsNothing() throws {
        let rig = CameraRig()
        func hold(_ scroll: Double) {
            rig.frame(target: .zero, radius: 10, elevation: 0.3, fieldOfView: .pi / 3, orthographic: true)
            rig.updateControl(input: .init(mouseX: 400, mouseY: 400, leftPressed: false, rightPressed: false,
                                           modifiers: [], scrollDeltaY: scroll), dt: 1.0 / 60, viewportHeight: 800)
        }
        hold(0)
        let before = rig.makeCamera(near: 0.1, far: 100)
        for _ in 0..<200 { hold(60) }
        for _ in 0..<200 { hold(0) }
        let after = rig.makeCamera(near: 0.1, far: 100)
        guard case .orthographic(let tall) = before.projection, case .orthographic(let short) = after.projection else {
            Issue.record("the view is not flat"); return
        }
        #expect(short < tall * 0.2, "the zoom did not happen: \(tall) to \(short)")
        #expect(after.eye.distance(to: .zero) >= 10 - 1e-9, "the eye came in to \(after.eye.distance(to: .zero))")
    }

    /// A shot framed through a measured lens is orbited through that lens.
    @MainActor @Test func aMeasuredLensStaysTheLens() throws {
        let lens = CameraIntrinsics(fx: 500, fy: 500, cx: 260, cy: 200, width: 640, height: 480)
        var camera = Camera3D.intrinsic(lens)
        camera.eye = Vector3(0, 1, 6); camera.target = .zero
        let sketch = Sketch()
        sketch.width = 800; sketch.height = 400
        sketch.cameraControl(from: camera)
        let held = try #require(sketch.activeCamera)
        let size = Vector2(800, 400)
        for point in [Vector3.zero, Vector3(1, 0.5, -1), Vector3(-1, -0.6, 2)] {
            let before = try #require(camera.canvasPoint(of: point, in: size))
            let after = try #require(held.canvasPoint(of: point, in: size))
            #expect(before.distance(to: after) < 1e-6, "\(before) became \(after)")
        }
    }

    /// A view asked for before the first camera call opens the shot, or glides from
    /// it, under every driver. One that cuts is there in the first frame.
    @Test func aViewAskedForBeforeTheFirstFrameIsKept() {
        let steps: [(String, (CameraRig) -> Void)] = [
            ("control", { self.control($0) }),
            ("turntable", { self.play($0, .turntable(period: 0)) }),
            ("reveal", { self.play($0, .reveal(in: 1)) }),
            ("showcase", { self.showcase($0, .turntable(period: 0)) }),
        ]
        for (name, step) in steps {
            for animated in [false, true] {
                let rig = CameraRig()
                rig.requestView(.top, animated: animated, duration: 0.5)
                for n in 0..<45 {                       // a showcase goes home after a second
                    frame(rig)                          // every camera call frames the rig before it steps it
                    step(rig)
                    if n == 0, !animated {
                        #expect(abs(rig.elevation - .pi / 2) < 1e-9, "\(name) opened at elevation \(rig.elevation)")
                    }
                }
                #expect(abs(rig.elevation - .pi / 2) < 1e-6, "\(name), animated \(animated): elevation \(rig.elevation)")
            }
        }
    }

    /// A showcase that turns stands still on a view asked for before its first frame,
    /// and goes home once it has been left alone.
    @Test func aShowcaseHoldsAnOpeningView() {
        for animated in [false, true] {
            let rig = CameraRig()
            rig.requestView(.top, animated: animated, duration: 0.5)
            for _ in 0..<40 { frame(rig); showcase(rig, .turntable(period: 4)) }
            let held = rig.azimuth
            for _ in 0..<15 { frame(rig); showcase(rig, .turntable(period: 4)) }
            #expect(rig.azimuth == held && abs(rig.elevation - .pi / 2) < 1e-9, "animated \(animated): it turned to \(rig.azimuth)")
            for _ in 0..<240 { frame(rig); showcase(rig, .turntable(period: 4)) }
            #expect(abs(rig.elevation - 0.3) < 1e-9 && rig.azimuth != held, "animated \(animated): elevation \(rig.elevation)")
        }
    }

    // MARK: One change on top of another

    /// A push stays on its own side of the target however it is tuned on the way,
    /// and two shots that end in the same place stay near it between them.
    @Test func aPushTunedOnTheWayStaysInFrontOfItsTarget() {
        let rig = fresh()
        for n in 0..<120 {
            play(rig, .pushIn(by: 0.05, in: n < 9 ? 0.2 : 0.3, curve: .linear))
            #expect(rig.radius > 0.4, "frame \(n) stands at \(rig.radius)")
        }
        #expect(abs(rig.radius - 0.5) < 1e-6)

        let both = fresh()
        for n in 0..<200 {
            frame(both, radius: n < 40 ? 10 : 1)
            play(both, .pushIn(by: n < 40 ? 0.05 : 0.5, in: 0))
            #expect(both.radius > 0.4 && both.radius < (n == 0 ? 10.1 : 0.6), "frame \(n) stands at \(both.radius)")
        }
    }

    /// A shot that ends very near its subject, because it was told to, ends there.
    @Test func aPushEndsWhereItWasToldTo() {
        let rig = fresh(radius: 1000)
        for _ in 0..<120 { play(rig, .pushIn(by: 0.0005, in: 1)) }
        #expect(abs(rig.radius - 0.5) < 1e-9)
    }

    /// What a reset or a view took from a finished move, the move has again once it
    /// is sent somewhere else.
    @Test func aMoveSentSomewhereElseAfterAViewGoesThere() {
        let push = fresh()
        for _ in 0..<60 { play(push, .pushIn(by: 0.5, in: 0.2)) }
        push.requestView(.reset, animated: false, duration: 0)
        for _ in 0..<60 { play(push, .pushIn(by: 0.5, in: 0.2)) }
        #expect(abs(push.radius - 10) < 1e-6, "home, it stays home")
        for _ in 0..<300 { play(push, .pushIn(by: 0.6, in: 0.2)) }
        #expect(abs(push.radius - 6) < 1e-6, "it rests at \(push.radius)")

        let tilt = fresh()
        for _ in 0..<60 { play(tilt, .tilt(to: 0.6, in: 0.2)) }
        tilt.requestView(.right, animated: false, duration: 0)
        for _ in 0..<60 { play(tilt, .tilt(to: 0.6, in: 0.2)) }
        #expect(abs(tilt.elevation) < 1e-6, "the view keeps its height")
        for _ in 0..<300 { play(tilt, .tilt(to: 0.9, in: 0.2)) }
        #expect(abs(tilt.elevation - 0.9) < 1e-6, "it rests at \(tilt.elevation)")
    }

    /// A view cut to under the hands is where the move that takes over departs from,
    /// the one that ran before them included.
    @Test func aCutUnderTheHandsIsWhereTheMoveGoesOn() {
        let still = CameraMove.turntable(period: 0)
        let rig = fresh()
        for _ in 0..<10 { play(rig, still) }
        control(rig)
        rig.requestView(.right, animated: false, duration: 0)
        for _ in 0..<60 { play(rig, still) }
        #expect(abs(rig.azimuth - .pi / 2) < 1e-9 && abs(rig.elevation) < 1e-9,
                "back at \(rig.azimuth), \(rig.elevation)")
    }

    /// A framing changed while a reset glides arrives when another driver takes over
    /// the frame after it lands.
    @Test func aFramingChangedDuringAResetOutlivesAHandOver() {
        let still = CameraMove.turntable(period: 0)
        let next: [(String, (CameraRig) -> Void)] = [
            ("control", { self.control($0) }), ("another move", { self.play($0, .sway(amplitude: 0, period: 4)) }),
        ]
        // The reset lands on its twelfth frame or the one after, so the hand-over is
        // tried on every frame around it: still gliding, just landed, and settling.
        for (name, step) in next {
            for played in 10...16 {
                let rig = fresh()
                for _ in 0..<10 { frame(rig); play(rig, still) }
                rig.requestView(.reset, animated: true, duration: 0.2)
                for n in 0..<played { frame(rig, radius: n < 4 ? 10 : 18); play(rig, still) }
                for _ in 0..<300 { frame(rig, radius: 18); step(rig) }
                #expect(abs(rig.radius - 18) < 1e-6, "\(name) after \(played) frames: it rests at \(rig.radius)")
            }
        }
    }

    /// Two quick changes of angle: the second goes the short way from where the
    /// camera is, not from where the first was sending it.
    @Test func twoQuickAnglesTakeTheShortWay() {
        let drivers: [(String, (CameraRig) -> Void)] = [
            ("control", { self.control($0) }), ("move", { self.play($0, .turntable(period: 0)) }),
        ]
        for (name, step) in drivers {
            let rig = fresh()
            step(rig)
            frame(rig, azimuth: 170 * .pi / 180); step(rig)
            var last = rig.azimuth, turned = 0.0
            for _ in 0..<300 {
                frame(rig, azimuth: -20 * .pi / 180); step(rig)
                turned += abs(atan2(sin(rig.azimuth - last), cos(rig.azimuth - last)))
                last = rig.azimuth
            }
            #expect(turned < .pi, "\(name) turned \(turned * 180 / .pi) degrees")
            #expect(abs(sin(rig.azimuth + 20 * .pi / 180)) < 1e-6 && cos(rig.azimuth + 20 * .pi / 180) > 0, "\(name)")
        }
    }

    // MARK: The lens under the hands

    /// The first scroll of a shot already knows its near plane, and a shot framed
    /// just outside it is not let through.
    @Test func theFirstScrollKnowsTheNearPlane() {
        for (radius, near, scroll) in [(10.0, 1.0, 100.0), (0.1005, 0.1, 1.0)] {
            let rig = CameraRig()
            frame(rig, radius: radius)
            rig.take(near: near, far: 1000, viewport: Vector2(1000, 1000))
            for n in 0..<240 { control(rig, input(scroll: n == 0 ? scroll : 0)) }
            #expect(rig.radius >= Swift.min(radius, near * 1.01) - 1e-9, "near \(near): it stands at \(rig.radius)")
        }
    }

    /// A pan keeps the point that was grabbed under the cursor, through a measured
    /// lens fitted into a canvas of another shape too.
    @MainActor @Test func aPanFollowsTheCursorThroughAMeasuredLens() throws {
        let lens = CameraIntrinsics(fx: 500, fy: 500, cx: 320, cy: 240, width: 640, height: 480)
        for size in [Vector2(200, 500), Vector2(900, 300), Vector2(640, 480)] {
            for measured in [lens, nil] {
                let rig = CameraRig()
                rig.frame(target: .zero, radius: 5, elevation: 0, fieldOfView: 0.8, lens: measured)
                rig.take(near: 0.1, far: 100, viewport: size)
                let before = try #require(camera(rig).canvasPoint(of: .zero, in: size))
                func step(_ x: Double, _ y: Double) {
                    let held = CameraInput(mouseX: x, mouseY: y, leftPressed: false, rightPressed: true, modifiers: [], scrollDeltaY: 0)
                    rig.updateControl(input: held, dt: dt, viewportHeight: size.y)
                }
                step(100, 100)
                for _ in 0..<200 { step(140, 125) }
                let after = try #require(camera(rig).canvasPoint(of: .zero, in: size))
                #expect((after - before).distance(to: Vector2(40, 25)) < 0.01,
                        "\(size), measured \(measured != nil): moved \(after - before)")
            }
        }
    }

    /// The same two through the calls a sketch makes: the first frame's scroll knows
    /// the near plane, and a pan moves the picture by the cursor's own distance on
    /// the canvas and in a layer of another shape.
    @MainActor @Test func theCameraCallsTellTheRigWhatItIsDrawnWith() throws {
        let scrolled = Sketch()
        scrolled.width = 800; scrolled.height = 400; scrolled.deltaTime = dt
        for n in 0..<240 {
            scrolled.frameCount = n; scrolled.scrollDeltaY = n == 0 ? 100 : 0
            scrolled.cameraControl(radius: 10, near: 1)
        }
        let camera = try #require(scrolled.activeCamera)
        #expect(camera.eye.distance(to: camera.target) > 1, "it stands at \(camera.eye.distance(to: camera.target))")

        let lens = Camera3D.intrinsic(CameraIntrinsics(fx: 500, fy: 500, cx: 320, cy: 240, width: 640, height: 480))
        for (name, shot) in [("plain", Camera3D.perspective(eye: Vector3(0, 0, 5))), ("measured", lens),
                             ("in degrees", .perspective(eye: Vector3(0, 0, 5), fieldOfView: 60))] {
            for inLayer in [false, true] {
                let sketch = Sketch()
                sketch.width = 800; sketch.height = 400; sketch.deltaTime = dt
                let layer = inLayer ? sketch.makeRenderTarget(width: 200, height: 500) : nil
                let size = inLayer ? Vector2(200, 500) : Vector2(800, 400)
                var first: Vector2?, last: Vector2?
                sketch.rightMouseIsPressed = true
                for n in 0..<240 {
                    sketch.frameCount = n; sketch.mouseX = n < 2 ? 100 : 140
                    func ask() {
                        sketch.cameraControl(from: shot)
                        last = sketch.activeCamera?.canvasPoint(of: shot.target, in: size)
                    }
                    if let layer { sketch.withTarget(layer) { ask() } } else { ask() }
                    if n == 0 { first = last }
                }
                let moved = try #require(last).x - (try #require(first)).x
                #expect(abs(moved - 40) < 0.01, "\(name), in a layer \(inLayer): moved \(moved)")
            }
        }
    }

    /// A near plane moved while the camera dollies in is the one it stops at.
    @Test func aDollyStopsAtANearPlaneThatMoved() {
        let rig = fresh()
        rig.take(near: 0.1, far: 1000, viewport: Vector2(1000, 1000))
        control(rig, input(scroll: 100))
        rig.take(near: 1, far: 1000, viewport: Vector2(1000, 1000))
        control(rig, input(scroll: 1))
        for _ in 0..<240 { control(rig); #expect(rig.radius > 1) }
    }

    /// A push whose curve overshoots keeps every distance on this side of the target,
    /// and a flat one walks its eye in with it. Only the hands hold a flat eye back.
    @Test func anOvershootOnThisSideIsTheMovesOwn() {
        let rig = CameraRig()
        var nearest = Double.infinity
        for _ in 0..<60 {
            rig.frame(target: .zero, radius: 1000, elevation: 0.3, fieldOfView: 1)
            play(rig, .pushIn(by: 0.09125, in: 1, curve: .easeOutBack)); nearest = Swift.min(nearest, rig.radius)
        }
        #expect(nearest > 0 && nearest < 0.5, "came no nearer than \(nearest)")

        let flat = CameraRig()
        for _ in 0..<90 {
            flat.frame(target: .zero, radius: 10, elevation: 0.3, fieldOfView: 1, orthographic: true)
            play(flat, .pushIn(by: 0.5, in: 1))
        }
        #expect(abs(camera(flat).eye.length - 5) < 1e-9, "the eye stands at \(camera(flat).eye.length)")
    }

    /// A move given other numbers while a view glides goes on from the view, at
    /// whatever frame of the glide that was.
    @Test func numbersChangedDuringAViewDepartFromTheView() {
        for wait in [0, 15, 30, 59] {
            let rig = fresh()
            for _ in 0..<90 { play(rig, .tilt(to: 0.8, in: 1)) }
            rig.requestView(.right, animated: true, duration: 1)
            for _ in 0..<wait { play(rig, .tilt(to: 0.8, in: 1)) }
            play(rig, .tilt(to: 0.4, in: 1))
            for _ in 0..<300 { play(rig, .turntable(period: 0)) }
            #expect(abs(rig.elevation) < 1e-9, "tuned \(wait) frames in, it rests at \(rig.elevation)")
        }
    }

    /// The eye of a flat view the hands zoomed walks in with the move that follows,
    /// and comes home without a cut.
    @Test func aZoomedFlatEyeGoesOnWithTheMove() {
        let push = CameraMove.pushIn(by: 0.5, in: 1)
        func flat(_ rig: CameraRig) { rig.frame(target: .zero, radius: 10, elevation: 0.3, fieldOfView: 1, orthographic: true) }
        let rig = CameraRig()
        for n in 0..<240 { flat(rig); rig.driver = .control; control(rig, input(pinch: n == 1 ? 2 : 1)) }
        #expect(abs(camera(rig).eye.length - 10) < 1e-9 && abs(rig.radius - 5) < 1e-6)
        for _ in 0..<240 { flat(rig); rig.driver = .move; play(rig, push) }
        #expect(abs(camera(rig).eye.length - 5) < 1e-6, "the eye stands at \(camera(rig).eye.length)")

        let shown = CameraRig()
        var last = 10.0
        for n in 0..<400 {
            flat(shown)
            shown.driver = .showcase
            shown.updateInteractiveMove(push, input: input(pinch: n == 1 ? 2 : 1), dt: dt, viewportHeight: 1000, idleTimeout: 0.5, returnDuration: 2)
            let eye = camera(shown).eye.length
            #expect(abs(eye - last) < 0.2, "frame \(n): \(last), then \(eye)")
            last = eye
        }
        #expect(abs(last - 5) < 1e-9)
    }

    /// The eye of a flat view goes where the shot is sent: a wheel turned during a reset
    /// leaves it where the reset puts it, and a camera taken over on its way home does
    /// not carry the zoom it had out past home.
    @Test func aFlatEyeGoesWhereTheShotGoes() {
        func flat(_ rig: CameraRig, _ radius: Double) {
            rig.frame(target: .zero, radius: radius, elevation: 0.3, fieldOfView: 1, orthographic: true)
        }
        let rig = CameraRig()
        for n in 0..<240 { flat(rig, 10); rig.driver = .control; control(rig, input(pinch: n == 1 ? 2 : 1)) }
        var last = camera(rig).eye.length
        for n in 0..<240 {
            flat(rig, 20)
            if n == 1 { rig.requestView(.reset, animated: true, duration: 0.5) }
            control(rig, input(pinch: n == 15 ? 1.2 : 1))
            let eye = camera(rig).eye.length
            #expect(abs(eye - last) < 0.6, "frame \(n): \(last), then \(eye)")
            last = eye
        }
        #expect(abs(last - 20) < 1e-6, "the eye stands at \(last)")
        #expect(abs(rig.radius - 20 / 1.2) < 1e-6, "the wheel turned on the way left the view at \(rig.radius)")

        let shown = CameraRig()
        for n in 0..<400 {
            flat(shown, 10)
            if n < 90 {
                shown.driver = .showcase
                shown.updateInteractiveMove(.turntable(period: 20), input: input(pinch: n == 1 ? 8 : 1), dt: dt,
                                            viewportHeight: 1000, idleTimeout: 0.5, returnDuration: 2)
            } else {
                shown.driver = .control
                control(shown)
            }
            last = camera(shown).eye.length
            #expect(abs(last - 10) < 0.001, "frame \(n): the eye stands at \(last)")
        }
        #expect(abs(last - 10) < 1e-6 && abs(shown.radius - 10) < 1e-6)
    }

    /// A push that takes over while the hands are still on their way out shows nothing
    /// nearer than where the camera stood and where the push ends, flat or not: a near
    /// plane between the two would cut the subject open on the way.
    @Test(arguments: [false, true]) func aPushTakenOverOnTheWayOutDoesNotDip(flat: Bool) {
        func shot(_ rig: CameraRig) { rig.frame(target: .zero, radius: 10, elevation: 0.3, fieldOfView: 1, orthographic: flat) }
        let rig = CameraRig()
        if flat { for n in 0..<240 { shot(rig); control(rig, input(pinch: n == 1 ? 2 : 1)) } }
        shot(rig)
        control(rig, input(pinch: flat ? 0.25 : 0.5))
        for n in 0..<240 {
            shot(rig)
            play(rig, .pushIn(by: 0.5, in: 0.2))
            let eye = camera(rig).eye.length
            #expect(eye > 10 - 1e-6, "frame \(n): the eye stands at \(eye)")
        }
        #expect(abs(camera(rig).eye.length - 10) < 1e-3)
    }

    /// Only a flat view is zoomed with its eye held. A dolly in perspective moves the eye,
    /// and a view made flat after it stands there, whatever was zoomed flat before.
    @Test func aFlatEyeStandsWhereTheLastPerspectiveDollyLeftIt() {
        // Each zoom, how the view is drawn during it, and where a flat view's eye then stands.
        let sequences: [[(pinch: Double, flat: Bool, eye: Double)]] = [
            [(2, false, 5), (1, true, 5)],
            [(0.5, true, 20), (2, false, 10), (2, true, 10)],
            [(2, true, 10), (0.5, false, 10), (2, true, 10), (0.5, false, 10), (1, true, 10)],
        ]
        for steps in sequences {
            let rig = CameraRig()
            for (index, step) in steps.enumerated() {
                for n in 0..<240 {
                    rig.frame(target: .zero, radius: 10, elevation: 0.3, fieldOfView: 1, orthographic: step.flat)
                    control(rig, input(pinch: n == 1 ? step.pinch : 1))
                }
                let eye = camera(rig).eye.length
                #expect(abs(eye - step.eye) < 1e-6, "step \(index) of \(steps): the eye stands at \(eye)")
            }
        }
    }

    /// What is left of a flat view's eye holds up nothing in perspective, where it is not
    /// shown: two shots standing in one place, one of them zoomed flat before, play a push
    /// the same to the last frame.
    @Test func aPerspectiveShotDoesNotWaitForAFlatEye() {
        func pushed(zoomedFlat: Bool) -> [Double] {
            let rig = CameraRig()
            return (0..<450).map { n in
                rig.take(near: 0.1, far: 2e9, viewport: Vector2(1000, 1000))
                rig.frame(target: .zero, radius: n < 240 ? 1e9 : 4e8, elevation: 0.3, fieldOfView: 1, orthographic: zoomedFlat && n < 240)
                if n < 240 { control(rig, input(pinch: n == 1 ? 2 : 1)) } else { play(rig, .pushIn(by: 0, in: 1)) }
                return rig.radius
            }
        }
        #expect(pushed(zoomedFlat: true) == pushed(zoomedFlat: false))
    }

    /// A flat view zoomed wider than its eye stands brings the eye back as it is zoomed
    /// in again, with a view asked for in between or without one.
    @Test(arguments: [nil, CameraView.front]) func aViewKeepsWhereAWideZoomLeftTheEye(view: CameraView?) {
        let rig = CameraRig()
        for n in 0..<700 {
            rig.frame(target: .zero, radius: 10, elevation: 0.3, fieldOfView: 1, orthographic: true)
            if n == 240, let view { rig.requestView(view, animated: true, duration: 0.5) }
            control(rig, input(pinch: n == 1 ? 0.5 : n == 400 ? 2 : 1))
            if (240..<400).contains(n) {
                let eye = camera(rig).eye.length
                #expect(abs(rig.radius - 20) < 1e-6 && abs(eye - 20) < 1e-6, "frame \(n): \(rig.radius), the eye at \(eye)")
            }
        }
        #expect(abs(rig.radius - 10) < 1e-6 && abs(camera(rig).eye.length - 10) < 1e-6, "the eye stands at \(camera(rig).eye.length)")
    }

    /// A return from a billion units out to a fraction of one lands on the pose itself,
    /// not on what a subtraction between the two leaves of it.
    @Test func aReturnFromFarOutLandsOnThePose() {
        let rig = CameraRig()
        for n in 0..<120 {
            rig.take(near: 1e-8, far: 2e9, viewport: Vector2(1000, 1000))
            rig.frame(target: .zero, radius: n < 2 ? 1e9 : 50, elevation: 0.3, fieldOfView: 1, orthographic: true)
            rig.driver = .showcase
            rig.updateInteractiveMove(.pushIn(by: 0, in: 0.5), input: input(pinch: n == 1 ? 2 : 1), dt: dt, viewportHeight: 1000,
                                      idleTimeout: 0.5, returnDuration: 1)
            let shown = rig.makeCamera(near: 1e-8, far: 2e9)
            #expect(shown.eye.distance(to: shown.target) > 1e-8, "frame \(n): the eye reached the target")
        }
    }

    /// A dolly on its way in stops at a near plane moved up under it, with nobody
    /// touching the wheel again.
    @Test func aDollyOnItsWayStopsAtANearPlaneThatMoved() {
        let rig = fresh()
        rig.take(near: 0.1, far: 1000, viewport: Vector2(1000, 1000))
        control(rig, input(scroll: 100))
        rig.take(near: 1, far: 1000, viewport: Vector2(1000, 1000))
        for _ in 0..<240 { control(rig); #expect(rig.radius > 1) }
    }

    /// A push tuned as its curve touches the target stays within the shot it had:
    /// what is left of the change is a distance that closes, not a factor on one that
    /// grows again.
    @Test func aPushTunedAsItTouchesTheTargetStaysInReach() {
        for tuned in 40..<60 {
            let rig = fresh()
            var farthest = 0.0
            for n in 0..<240 {
                play(rig, .pushIn(by: n < tuned ? 0.5 : 0.01, in: 1, curve: .easeOutBack))
                farthest = Swift.max(farthest, rig.radius)
            }
            #expect(farthest <= 10.001, "tuned on frame \(tuned), it went out to \(farthest)")
        }
    }

    /// 60 and a third of pi are one lens, so going from the one to the other is
    /// nothing to glide through.
    @Test func oneLensWrittenTwoWaysDoesNotGlide() {
        let rig = CameraRig()
        for n in 0..<120 {
            rig.frame(target: .zero, radius: 10, elevation: 0.3, fieldOfView: n < 2 ? 60 : .pi / 3)
            control(rig)
            #expect(abs(rig.fieldOfView - .pi / 3) < 1e-12, "frame \(n) draws \(rig.fieldOfView)")
        }
    }

    /// A return given another length on the way keeps the share that is done.
    @Test func aReturnGivenAnotherLengthDoesNotCut() {
        let rig = CameraRig()
        func show(_ back: Double) {
            frame(rig)
            rig.driver = .showcase
            rig.updateInteractiveMove(.turntable(period: 0), input: input(), dt: dt, viewportHeight: 1000, idleTimeout: 0.5, returnDuration: back)
        }
        show(4)
        rig.requestView(.back, animated: false, duration: 0)
        var last = rig.azimuth
        for n in 0..<400 {
            show(n < 92 ? 4 : 0.5)
            #expect(abs(rig.azimuth - last) < 0.2, "frame \(n): \(last), then \(rig.azimuth)")
            last = rig.azimuth
        }
        #expect(abs(last) < 1e-9)
    }

    /// One eye of a pair, handed to a camera call, is drawn as that eye.
    @MainActor @Test func anAuthoredEyeStaysAnEye() throws {
        for middle in [Camera3D.perspective(eye: Vector3(0, 0, 5)), .orthographic(eye: Vector3(0, 0, 5), height: 6)] {
            let eye = middle.stereoEye(.right, interocular: 0.2, convergence: 5)
            let sketch = Sketch()
            sketch.width = 600; sketch.height = 600; sketch.deltaTime = dt
            sketch.cameraControl(from: eye)
            let place = try #require(sketch.project(.zero)), authored = try #require(eye.canvasPoint(of: .zero, in: Vector2(600, 600)))
            #expect(place.distance(to: authored) < 1e-6, "\(place), authored at \(authored)")
        }
    }

    /// Zoomed wider, a flat view's eye goes out to show what is there, and it is back
    /// where it stood once the zoom is.
    @Test func aFlatEyeComesBackFromAWiderZoom() {
        let rig = CameraRig()
        func zoom(_ pinch: Double) -> Double {
            for n in 0..<200 {
                rig.frame(target: .zero, radius: 10, elevation: 0.3, fieldOfView: 1, orthographic: true)
                control(rig, input(pinch: n == 1 ? pinch : 1))
            }
            return camera(rig).eye.length
        }
        #expect(abs(zoom(0.5) - 20) < 1e-6)
        #expect(abs(zoom(2) - 10) < 1e-6)
        #expect(abs(zoom(2) - 10) < 1e-6)
    }

    /// A push through a target a billion units out stops where its coordinates can
    /// still say which way the camera looks.
    @Test func aPushFarFromTheOriginKeepsItsDirection() {
        let rig = CameraRig(), away = Vector3(1e9, 1e9, 1e9)
        for _ in 0..<120 {
            rig.frame(target: away, radius: 10, azimuth: 0.4, elevation: 0.3, fieldOfView: 1)
            play(rig, .pushIn(by: 0, in: 1))
        }
        let back = Vector3(cos(0.3) * sin(0.4), sin(0.3), cos(0.3) * cos(0.4))
        #expect(camera(rig).basis.back.dot(back) > 0.999, "it looks along \(camera(rig).basis.back)")
    }
}
