@testable import Ollin
import Foundation
import Testing

/// The rig under whatever comes: drivers, moves, framings, and views changed at any
/// frame, on top of one another. The hand-overs go wrong in pairs (an edit on the
/// frame a move begins, a view asked for during a return), and there are more pairs
/// than anyone lists, so these two walk through them from seeds.
@Suite
struct CameraRigSequenceTests {

    private let dt = 1.0 / 60

    private struct Dice {
        var state: UInt64
        mutating func next() -> UInt64 {
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return z ^ (z >> 31)
        }
        mutating func unit() -> Double { Double(next() >> 11) / Double(UInt64(1) << 53) }
        mutating func within(_ low: Double, _ high: Double) -> Double { low + (high - low) * unit() }
        mutating func chance(_ share: Double) -> Bool { unit() < share }
        mutating func pick<T>(_ from: [T]) -> T { from[Int(next() % UInt64(from.count))] }
        mutating func spot(_ reach: Double) -> Vector3 {
            Vector3(within(-reach, reach), within(-reach, reach), within(-reach, reach))
        }
    }

    private struct Shot: CustomStringConvertible {
        var target = Vector3.zero, radius = 10.0, azimuth = 0.0, elevation = 0.3
        var description: String { "\(target) from \(radius) at \(azimuth), \(elevation)" }
    }

    private enum Driver: CaseIterable { case control, turntable, sway, showcase }

    private func turn(_ angle: Double) -> Double { abs(atan2(sin(angle), cos(angle))) }

    private func nobody() -> CameraInput {
        CameraInput(mouseX: 5, mouseY: 5, leftPressed: false, rightPressed: false, modifiers: [], scrollDeltaY: 0)
    }

    /// Where a shot comes to rest is a short rule, however it got there: each part of
    /// the framing that changes is taken, a view takes the angle, a reset takes it
    /// all, and a showcase left alone goes home. The rule is written out here a
    /// second time, with no glide in it, and the rig has to agree with it.
    @Test func aShotRestsWhereItWasLastSent() {
        let timeout = 0.4, back = 0.5
        for seed in 0..<400 {
            var dice = Dice(state: UInt64(seed)), log: [String] = []
            let rig = CameraRig()
            var home = Shot(), rest = Shot(), followsHome = true
            var held = false, returning = false, idle = 0.0, way = 0.0
            var glide: (clock: Double, duration: Double)?, waiting: (CameraView, Double?)?
            var driver = dice.pick(Driver.allCases), last = Shot(), jumps = false

            func takeView(_ view: CameraView, _ duration: Double?) {
                switch view {
                case .reset: rest = home
                case .front: (rest.azimuth, rest.elevation) = (0, 0)
                case .back: (rest.azimuth, rest.elevation) = (.pi, 0)
                case .right: (rest.azimuth, rest.elevation) = (.pi / 2, 0)
                case .left: (rest.azimuth, rest.elevation) = (-.pi / 2, 0)
                case .top: (rest.azimuth, rest.elevation) = (0, .pi / 2)
                case .bottom: (rest.azimuth, rest.elevation) = (0, -.pi / 2)
                case .isometric: (rest.azimuth, rest.elevation) = (.pi / 4, asin(1 / 3.0.squareRoot()))
                }
                followsHome = view == .reset
                if driver == .showcase { (held, returning, idle) = (true, false, 0) }
                glide = duration.map { (0, $0) }
                if duration == nil { jumps = true }
            }

            let busy = 40 + Int(dice.next() % 120)
            for frame in 0..<(busy + 500) {
                let acts = frame < busy
                let before = driver
                if acts, dice.chance(0.05) { driver = dice.pick(Driver.allCases) }
                if acts, dice.chance(0.04) {
                    let view = dice.pick(CameraView.allCases), duration = dice.chance(0.7) ? dice.within(0.1, 0.6) : nil
                    log.append("\(frame): \(view) \(duration.map { "over \($0)" } ?? "at once")")
                    rig.requestView(view, animated: duration != nil, duration: duration ?? 0)
                    if frame == 0 {
                        waiting = (view, duration)
                    } else {
                        let next = driver
                        driver = before                 // asked for before this frame's camera call
                        takeView(view, duration)
                        driver = next
                    }
                }
                if before != driver { log.append("\(frame): \(driver) takes over") }
                let old = home
                if frame == 0 || (acts && dice.chance(0.06)) {
                    if dice.chance(0.5) { home.radius = dice.within(5, 20) }
                    if dice.chance(0.3) { home.target = dice.spot(3) }
                    if dice.chance(0.4) { home.azimuth = dice.within(-3.1, 3.1) }
                    if dice.chance(0.4) { home.elevation = dice.within(-1.4, 1.4) }
                    if frame == 0 { rest = home }
                    log.append("\(frame): framed \(home)")
                }
                func follow() {
                    if home.target != old.target { rest.target = home.target }
                    if home.radius != old.radius { rest.radius = home.radius }
                    if home.azimuth != old.azimuth { rest.azimuth = home.azimuth }
                    if home.elevation != old.elevation { rest.elevation = home.elevation }
                }

                rig.frame(target: home.target, radius: home.radius, azimuth: home.azimuth, elevation: home.elevation, fieldOfView: 0.9)
                switch driver {
                case .control:
                    rig.driver = .control
                    if returning { (returning, held, idle) = (false, true, 0) }
                    if followsHome { follow() }
                    rig.updateControl(input: nobody(), dt: dt, viewportHeight: 1000)
                case .turntable, .sway:
                    rig.driver = .move
                    (held, returning) = (false, false)
                    follow()
                    rig.updateMove(driver == .sway ? .sway(amplitude: 0, period: 4) : .turntable(period: 0), dt: dt)
                case .showcase:
                    rig.driver = .showcase
                    if held {
                        if followsHome { follow() }
                        idle = glide == nil ? idle + dt : 0
                        if idle >= timeout { (rest, followsHome, held, returning, way) = (home, true, false, true, 0) }
                    } else {
                        follow()
                        if returning { way += dt; returning = way < back }
                    }
                    rig.updateInteractiveMove(.turntable(period: 0), input: nobody(), dt: dt, viewportHeight: 1000,
                                              idleTimeout: timeout, returnDuration: back)
                }
                if let (view, duration) = waiting { takeView(view, duration); waiting = nil }
                rig.applyViewSnap(dt: dt)
                if let now = glide {
                    let clock = now.clock + dt
                    glide = clock / now.duration >= 1 ? nil : (clock, now.duration)
                }

                let now = Shot(target: rig.target, radius: rig.radius, azimuth: rig.azimuth, elevation: rig.elevation)
                if frame > 0, !jumps {
                    let cut = abs(now.radius - last.radius) > 4.6 || turn(now.azimuth - last.azimuth) > 1
                        || abs(now.elevation - last.elevation) > 1 || now.target.distance(to: last.target) > 3.2
                    #expect(!cut, "seed \(seed), frame \(frame): \(last), then \(now)\n\(log.joined(separator: "\n"))")
                }
                jumps = false
                last = now
            }
            let isThere = abs(last.radius - rest.radius) < 1e-6 && last.target.distance(to: rest.target) < 1e-6
                && turn(last.azimuth - rest.azimuth) < 1e-6 && abs(last.elevation - rest.elevation) < 1e-6
            #expect(isThere, "seed \(seed) rests at \(last), and was sent to \(rest)\n\(log.joined(separator: "\n"))")
        }
    }

    /// Every kind of move, with the hands on the camera half the time, in perspective
    /// and flat: nothing cuts the shot but a view asked to, and the eye never reaches
    /// the target. A flat view's eye stands where it likes, and does not cut either.
    @Test func nothingCutsTheShot() {
        for seed in 0..<400 {
            var dice = Dice(state: UInt64(seed) &+ 7_000_000), log: [String] = []
            func anyMove() -> CameraMove {
                switch dice.next() % 9 {
                case 0: .turntable(period: dice.within(4, 30))
                case 1: .sway(amplitude: dice.within(0, 0.5), period: dice.within(3, 9))
                case 2: .pushIn(by: dice.within(0.2, 0.9), in: dice.within(0.5, 3))
                case 3: .pullOut(by: dice.within(1.1, 3), in: dice.within(0.5, 3))
                case 4: .tilt(to: dice.within(-1.2, 1.2), in: dice.within(0.5, 3))
                case 5: .orbitAndRise()
                case 6: .reveal(in: dice.within(0.8, 3))
                case 7: .handheld()
                default: .pushIn(by: dice.within(0, 0.1), in: 1, curve: .easeOutBack)
                }
            }
            let rig = CameraRig()
            var home = Shot(), move = anyMove(), driver = dice.next() % 3, hands = false, x = 500.0, y = 500.0
            var last: Shot?, lastEye = 0.0, back = 0.8
            for frame in 0..<600 {
                var cuts = false
                if dice.chance(0.02) { driver = dice.next() % 3; log.append("\(frame): driver \(driver)") }
                if dice.chance(0.02) { move = anyMove(); log.append("\(frame): \(move)") }
                if dice.chance(0.02) {
                    let view = dice.pick(CameraView.allCases), glides = dice.chance(0.7)
                    cuts = !glides
                    rig.requestView(view, animated: glides, duration: dice.within(0.2, 0.6))
                    log.append("\(frame): \(view), glides \(glides)")
                }
                if dice.chance(0.03) { home.radius = dice.within(5, 20); log.append("\(frame): radius \(home.radius)") }
                if dice.chance(0.02) { home.azimuth = dice.within(-3.1, 3.1) }
                if dice.chance(0.02) { home.elevation = dice.within(-1.2, 1.2) }
                if dice.chance(0.02) { home.target = dice.spot(2) }
                if dice.chance(0.02) { hands.toggle(); log.append("\(frame): hands \(hands)") }
                if dice.chance(0.02) { back = dice.within(0.3, 2); log.append("\(frame): the way home takes \(back)") }
                if hands { x += dice.within(-12, 12); y += dice.within(-12, 12) }
                let input = CameraInput(mouseX: x, mouseY: y, leftPressed: hands, rightPressed: false, modifiers: [],
                                        scrollDeltaY: dice.chance(0.02) ? dice.within(-12, 12) : 0)
                rig.frame(target: home.target, radius: home.radius, azimuth: home.azimuth, elevation: home.elevation,
                          fieldOfView: 0.9, orthographic: seed % 2 == 1)
                switch driver {
                case 0: rig.driver = .control; rig.updateControl(input: input, dt: dt, viewportHeight: 1000)
                case 1: rig.driver = .move; rig.updateMove(move, dt: dt)
                default:
                    rig.driver = .showcase
                    rig.updateInteractiveMove(move, input: input, dt: dt, viewportHeight: 1000, idleTimeout: 0.5, returnDuration: back)
                }
                rig.applyViewSnap(dt: dt)
                let now = Shot(target: rig.target, radius: rig.radius, azimuth: rig.azimuth, elevation: rig.elevation)
                #expect(now.radius > 0 && now.radius.isFinite && now.azimuth.isFinite && now.elevation.isFinite && now.target.length.isFinite,
                        "seed \(seed), frame \(frame): \(now)")
                let shown = rig.makeCamera(near: 0.1, far: 1000), eye = shown.eye.distance(to: shown.target)
                #expect(eye > 0 && eye.isFinite, "seed \(seed), frame \(frame): the eye stands at \(eye)")
                if let last, !cuts, frame > 1 {
                    let cut = abs(now.radius - last.radius) > 0.3 * max(last.radius, 3 * home.radius)
                        || abs(eye - lastEye) > 0.25 * max(lastEye, 3 * home.radius)
                        || turn(now.azimuth - last.azimuth) > 0.9 || abs(now.elevation - last.elevation) > 0.9
                    #expect(!cut, "seed \(seed), frame \(frame): \(last), then \(now)\n\(log.suffix(8).joined(separator: "\n"))")
                }
                last = now
                lastEye = eye
            }
        }
    }
}
