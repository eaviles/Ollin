import Foundation

/// A named, ready-to-use camera motion you hand to `cameraMove(_:)` instead of
/// keyframing the camera by hand.
///
/// Every move is a way to *look at an object* on a turntable: it modulates the
/// orbit pose (the azimuth, elevation, and radius around a centered target), so
/// it suits the kind of scene Ollin draws most (a transforming solid, a particle
/// system, a point cloud) rather than flying a camera through an architectural
/// space. Angles are in radians, matching the rest of the camera API.
///
/// ```swift
/// override func draw() {
///     cameraMove(.turntable(period: 12), radius: 6)   // a slow product-shot spin
///     drawBox(size: 2)
/// }
/// ```
///
/// A move composes over the pose it starts from, so framing a shot by hand with
/// `cameraControl()` first and then switching to a move lets it drift on from
/// where you left it. The finite moves (`pushIn`, `tilt`, `reveal`, …) ease over
/// a duration and then hold; the cyclic ones (`turntable`, `sway`, `handheld`)
/// run continuously.
///
/// The same move with other numbers is the same move, tuned: it carries on from
/// where it is, so a `@Param` can drive a period or a factor while the move plays,
/// and it rests where those numbers would have taken it all along. Another kind of
/// move departs from the pose the last one left.
public struct CameraMove: Sendable, Equatable {
    /// The motion and its parameters. Internal; build a move through the static
    /// factories below.
    enum Kind: Sendable, Equatable {
        case turntable(period: Double)
        case sway(amplitude: Double, period: Double)
        case pushIn(factor: Double, duration: Double, curve: Easing)
        case pullOut(factor: Double, duration: Double, curve: Easing)
        case tilt(to: Double, duration: Double, curve: Easing)
        case orbitAndRise(period: Double, rise: Double, duration: Double)
        case reveal(duration: Double, curve: Easing)
        case handheld(amount: Double, speed: Double)
    }

    let kind: Kind

    /// How long the part of the move that arrives somewhere takes, or `nil` for the
    /// kinds that only run on. An `orbitAndRise` has both: a rise that arrives, and
    /// a turn that goes on.
    var easedDuration: Double? {
        switch kind {
        case let .pushIn(_, duration, _), let .pullOut(_, duration, _),
             let .tilt(_, duration, _), let .reveal(duration, _),
             let .orbitAndRise(_, _, duration):
            return duration
        case .turntable, .sway, .handheld:
            return nil
        }
    }

    /// How fast the part of the move that runs on goes: radians of its cycle a
    /// second, or a drift's own speed. 0 for a move with no such part, and for a
    /// period of 0, which stands still.
    var speed: Double {
        switch kind {
        case let .turntable(period), let .sway(_, period), let .orbitAndRise(period, _, _):
            return period != 0 ? Double.tau / period : 0
        case let .handheld(_, speed):
            return speed
        case .pushIn, .pullOut, .tilt, .reveal:
            return 0
        }
    }

    /// Whether `other` is this kind of move, with whatever numbers. The rig goes on
    /// with a move whose numbers changed and starts afresh on another kind.
    func isSameKind(as other: CameraMove) -> Bool {
        switch (kind, other.kind) {
        case (.turntable, .turntable), (.sway, .sway), (.pushIn, .pushIn), (.pullOut, .pullOut),
             (.tilt, .tilt), (.orbitAndRise, .orbitAndRise), (.reveal, .reveal), (.handheld, .handheld):
            return true
        default:
            return false
        }
    }

    /// A continuous turntable spin around the object, one full turn every `period`
    /// seconds. Positive turns one way, negative the other.
    public static func turntable(period: Double) -> CameraMove {
        CameraMove(kind: .turntable(period: period))
    }

    /// A gentle azimuth rock back and forth by `amplitude` radians, one full cycle
    /// every `period` seconds, so the object is seen from a range of angles without
    /// a full spin.
    public static func sway(amplitude: Double = .pi / 6, period: Double = 8) -> CameraMove {
        CameraMove(kind: .sway(amplitude: amplitude, period: period))
    }

    /// Dolly closer, scaling the radius by `factor` (below 1 zooms in) over
    /// `duration` seconds, then holds.
    public static func pushIn(by factor: Double = 0.5, in duration: Double = 2,
                              curve: Easing = .easeInOut) -> CameraMove {
        CameraMove(kind: .pushIn(factor: factor, duration: duration, curve: curve))
    }

    /// Dolly away, scaling the radius by `factor` (above 1 zooms out) over
    /// `duration` seconds, then holds.
    public static func pullOut(by factor: Double = 2, in duration: Double = 2,
                               curve: Easing = .easeInOut) -> CameraMove {
        CameraMove(kind: .pullOut(factor: factor, duration: duration, curve: curve))
    }

    /// Sweep the elevation to `elevation` radians (rise to look down on the object,
    /// drop to look up at it) over `duration` seconds, then holds.
    public static func tilt(to elevation: Double, in duration: Double = 2,
                            curve: Easing = .easeInOut) -> CameraMove {
        CameraMove(kind: .tilt(to: elevation, duration: duration, curve: curve))
    }

    /// The spiral beauty pass: turn continuously (one revolution every `period`
    /// seconds) while the elevation rises by `rise` radians over `duration`, then
    /// keeps turning at the lifted height.
    public static func orbitAndRise(period: Double = 12, rise: Double = 0.5,
                                    in duration: Double = 6) -> CameraMove {
        CameraMove(kind: .orbitAndRise(period: period, rise: rise, duration: duration))
    }

    /// An opening shot: start close and low, then pull back out to the framed radius
    /// and rise to the framed elevation over `duration` seconds, then holds.
    public static func reveal(in duration: Double = 3, curve: Easing = .easeOut) -> CameraMove {
        CameraMove(kind: .reveal(duration: duration, curve: curve))
    }

    /// Subtle operator breathing: small continuous drift on the azimuth, elevation,
    /// and radius (from a smooth noise field) so a held shot reads as alive rather
    /// than locked. `amount` scales the wobble, `speed` how fast it wanders.
    public static func handheld(amount: Double = 0.04, speed: Double = 1) -> CameraMove {
        CameraMove(kind: .handheld(amount: amount, speed: speed))
    }

    /// The curated default motion for `cameraShowcase(_:)`: a gentle, slow product-shot
    /// turntable, one revolution every `period` seconds. A calm orbit that showcases
    /// the object without drawing attention to the camera. (A `.turntable` under the
    /// hood, so `cameraShowcase` lets the viewer take it over and eases back when idle.)
    public static func autoOrbit(period: Double = 24) -> CameraMove {
        CameraMove(kind: .turntable(period: period))
    }
}
