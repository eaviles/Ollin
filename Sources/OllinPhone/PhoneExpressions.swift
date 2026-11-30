import Foundation
import Ollin
import os

/// Something a face does that a sketch can wait on: a blink, an open mouth, a
/// smile. It is a reading of the face's blendshapes brought to one number,
/// `0` (not at all) to `1`, with the level at which it counts as begun and the
/// level under which it counts as over.
///
/// The ones most sketches want are here by name (`.blink`, `.mouthOpen`,
/// `.smile`, …). Any blendshape is one too (`PhoneExpression(.jawLeft)`), and
/// so is a reading of several:
///
/// ```swift
/// let surprise = PhoneExpression(named: "surprise", of: [.jawOpen, .browInnerUp],
///                                begins: 0.45)
/// device.expressions.watched.append(surprise)
/// ```
///
/// Two levels and not one, because a face held near a single level would
/// cross it again and again: an expression begins at `begins` and is over only
/// once it has fallen under `ends`, so a mouth that hovers half open is open
/// once.
///
/// An expression is known by its `name`: two with one name are the same
/// expression to a list, a comparison, and an event.
public struct PhoneExpression: Hashable, Sendable, CustomStringConvertible {

    /// How several blendshapes become one number.
    public enum Reading: Sendable {
        /// The least of them: all of them have to be on (both eyes, for a blink).
        case least
        /// Their average: a lopsided smile still counts for something.
        case mean
        /// The greatest of them: any one of them is enough.
        case greatest
    }

    /// What the expression is called, and what it is known by.
    public let name: String
    /// The blendshapes it reads.
    public let shapes: [PhoneBlendShape]
    /// How they become one number.
    public let reading: Reading
    /// Blendshapes that have to be at rest: the number is scaled down by the
    /// strongest of them, so a wink (one eye shut, the other open) is not also
    /// a blink's first half.
    public let unless: [PhoneBlendShape]
    /// The level at which the expression begins, `0…1`.
    public let begins: Double
    /// The level under which it is over, at or below `begins`.
    public let ends: Double

    /// An expression read from `shapes`. `ends` defaults to two thirds of
    /// `begins`.
    public init(named name: String, of shapes: [PhoneBlendShape], reading: Reading = .least,
                unless: [PhoneBlendShape] = [], begins: Double = 0.5, ends: Double? = nil) {
        self.name = name
        self.shapes = shapes
        self.reading = reading
        self.unless = unless
        let on = min(max(begins, 0), 1)
        self.begins = on
        self.ends = min(max(ends ?? on * 2 / 3, 0), on)
    }

    /// One blendshape as an expression, named for the shape.
    public init(_ shape: PhoneBlendShape, begins: Double = 0.5, ends: Double? = nil) {
        self.init(named: "\(shape)", of: [shape], begins: begins, ends: ends)
    }

    /// The same expression with other levels.
    public func with(begins: Double, ends: Double? = nil) -> PhoneExpression {
        PhoneExpression(named: name, of: shapes, reading: reading, unless: unless,
                        begins: begins, ends: ends)
    }

    public var description: String { name }

    public static func == (a: PhoneExpression, b: PhoneExpression) -> Bool { a.name == b.name }
    public func hash(into hasher: inout Hasher) { hasher.combine(name) }

    /// The expression's number for a set of blendshape values.
    func value(_ level: (PhoneBlendShape) -> Double) -> Double {
        guard !shapes.isEmpty else { return 0 }
        let levels = shapes.map { min(max(level($0), 0), 1) }
        var value: Double
        switch reading {
        case .least: value = levels.min() ?? 0
        case .mean: value = levels.reduce(0, +) / Double(levels.count)
        case .greatest: value = levels.max() ?? 0
        }
        if let resting = unless.map({ min(max(level($0), 0), 1) }).max() { value *= 1 - resting }
        return value
    }

    // MARK: The ones most sketches want

    /// Both eyes shut. A closed eye reads high and a lowered gaze reads
    /// partway, so this begins late and is over early.
    public static let blink = PhoneExpression(named: "blink", of: [.eyeBlinkLeft, .eyeBlinkRight],
                                              begins: 0.6, ends: 0.4)
    /// The eye the stream calls the left shut while the other is open.
    public static let winkLeft = PhoneExpression(named: "winkLeft", of: [.eyeBlinkLeft],
                                                 unless: [.eyeBlinkRight], begins: 0.5, ends: 0.3)
    /// The eye the stream calls the right shut while the other is open.
    public static let winkRight = PhoneExpression(named: "winkRight", of: [.eyeBlinkRight],
                                                  unless: [.eyeBlinkLeft], begins: 0.5, ends: 0.3)
    /// The jaw dropped.
    public static let mouthOpen = PhoneExpression(named: "mouthOpen", of: [.jawOpen],
                                                  begins: 0.35, ends: 0.2)
    /// The corners of the mouth up, read as the average of the two.
    public static let smile = PhoneExpression(named: "smile", of: [.mouthSmileLeft, .mouthSmileRight],
                                              reading: .mean, begins: 0.5, ends: 0.3)
    /// The brows lifted.
    public static let browsRaised = PhoneExpression(
        named: "browsRaised", of: [.browInnerUp, .browOuterUpLeft, .browOuterUpRight],
        reading: .mean, begins: 0.5, ends: 0.3)
    /// The lips pushed forward, as for a kiss.
    public static let pucker = PhoneExpression(named: "pucker", of: [.mouthPucker],
                                               begins: 0.6, ends: 0.4)
    /// The cheeks blown out.
    public static let cheeksPuffed = PhoneExpression(named: "cheeksPuffed", of: [.cheekPuff],
                                                     begins: 0.5, ends: 0.3)
    /// The tongue out.
    public static let tongueOut = PhoneExpression(named: "tongueOut", of: [.tongueOut],
                                                  begins: 0.5, ends: 0.3)

    /// The ones above, which is what a device watches for until told
    /// otherwise.
    public static let common: [PhoneExpression] = [
        .blink, .winkLeft, .winkRight, .mouthOpen, .smile, .browsRaised, .pucker,
        .cheeksPuffed, .tongueOut,
    ]
}

/// An expression beginning on a face.
public struct PhoneExpressionEvent: Sendable {
    /// Which expression began.
    public let expression: PhoneExpression
    /// How far it was showing on the reading where it began, `0…1`.
    public let value: Double
    /// The capture time of that reading, in seconds on the phone's own clock.
    public let time: Double
    /// The face as it was on that reading: where the head was, its mesh, its
    /// eyes. With several people in view this is the one who did it.
    public let face: PhoneFace
}

/// What the faces in front of a phone are doing, as things that happen: the
/// moment a blink, a smile, or an open mouth begins, where the blendshapes
/// themselves are levels that rise and fall.
///
/// *How open is the mouth?* is a level: `face.blendShape(.jawOpen)` and
/// `face.expression(.mouthOpen)` answer it. *Did the mouth just open?* happens
/// once: `events()` drains what began since the last call, `isShowing(_:)`
/// says whether it is still going on, and `timeSince(_:)` how long ago it
/// began, for a mark that fades.
///
/// ```swift
/// let device = PhoneDevice()
/// override func setup() { device.use(.face); device.start() }
/// override func draw() {
///     for event in device.expressions.events() where event.expression == .blink {
///         sparkle(at: event.face.worldEyePosition(.left))
///     }
/// }
/// ```
///
/// An expression is judged on every reading as it arrives, off the frame loop,
/// so one that begins and ends between two draws is not missed. Each face is
/// judged apart: with three people in view, three people can blink, and an
/// event carries the face that did.
///
/// Out of a recording the events are the recording's own, on the same frames
/// in every run. A sketch can be developed with no phone and no recording:
/// `PhoneExpressions()` stands alone, and `see(_:)` feeds it staged faces.
@MainActor
public final class PhoneExpressions {

    /// One face followed from reading to reading, by where its head is.
    struct Followed {
        var position: Vector3
        var showing: Set<String> = []
    }

    struct State {
        var watched: [PhoneExpression] = PhoneExpression.common
        var followed: [Followed] = []
        var pending: [PhoneExpressionEvent] = []
        var began: [String: Double] = [:]
        var newest: Double?
        var readings = 0
    }

    /// One face as the judging reads it: where the head is, whether it is
    /// tracked, its blendshape levels, and the whole face, made only when an
    /// event wants it.
    struct Seen: Sendable {
        var position: Vector3
        var isTracked: Bool
        var time: Double
        var level: @Sendable (PhoneBlendShape) -> Double
        var face: @Sendable () -> PhoneFace
    }

    nonisolated let state = OSAllocatedUnfairLock(initialState: State())

    /// Two readings of a head this near each other are one person, in meters.
    private nonisolated static let sameHead = 0.3

    /// Nothing seen yet. The device makes its own; make one here to develop
    /// or test a sketch with no phone attached, feeding it with `see(_:)`.
    public init() {}

    // MARK: The trigger

    /// The expressions that began since the last call, oldest first.
    /// Draining, so each event is handed out once: read it in one place per
    /// frame.
    public func events() -> [PhoneExpressionEvent] {
        state.withLock { state in
            let events = state.pending
            state.pending.removeAll(keepingCapacity: true)
            return events
        }
    }

    /// Whether a face is showing the expression right now: it began and is
    /// not over yet.
    public func isShowing(_ expression: PhoneExpression) -> Bool {
        state.withLock { state in state.followed.contains { $0.showing.contains(expression.name) } }
    }

    /// Seconds since the expression last began, counted on the readings' own
    /// clock (the newest reading's capture time less the time it began), so
    /// it steps with the readings and is the same in every run of a
    /// recording. Huge if it never has, so `timeSince(.blink) < 0.3` reads as
    /// a fading flash.
    public func timeSince(_ expression: PhoneExpression) -> Double {
        state.withLock { state in
            guard let began = state.began[expression.name], let newest = state.newest else {
                return .greatestFiniteMagnitude
            }
            return max(0, newest - began)
        }
    }

    /// The expressions being watched for: `PhoneExpression.common` to begin
    /// with. Append one of your own, or set the list to the few a sketch waits on.
    /// One with the name of another replaces it, which is how a named one is
    /// given other levels: `watched = [.blink.with(begins: 0.8)]`.
    public var watched: [PhoneExpression] {
        get { state.withLock { $0.watched } }
        set {
            // The last of a name wins, in the place the name first took.
            var order: [String] = [], byName: [String: PhoneExpression] = [:]
            for expression in newValue {
                if byName[expression.name] == nil { order.append(expression.name) }
                byName[expression.name] = expression
            }
            let list = order.compactMap { byName[$0] }
            state.withLock { $0.watched = list }
        }
    }

    /// How many readings of the faces have arrived since the device started.
    public var readingCount: Int { state.withLock { $0.readings } }

    // MARK: Feeding it

    /// Take one reading: every face in view, as the phone sends them with a
    /// camera frame. An empty list says nobody is in view.
    ///
    /// The device calls this for every reading off the cable or out of a
    /// recording. It is public so a sketch can be developed against staged
    /// faces with no phone attached, and so a test or a figure can say
    /// exactly what a face did and when.
    nonisolated public func see(_ faces: [PhoneFace]) {
        judge(faces.map { face in
            Seen(position: face.headPosition, isTracked: face.isTracked, time: face.timestamp,
                 level: { face.blendShape($0) }, face: { face })
        })
    }

    /// Take one reading off the wire.
    nonisolated func see(_ samples: [PhoneFaceSample]) {
        judge(samples.map { sample in
            let p = sample.headPosition
            return Seen(position: Vector3(Double(p.x), Double(p.y), Double(p.z)),
                        isTracked: sample.isTracked, time: sample.timestamp,
                        level: { shape in
                            let index = Int(shape.rawValue)
                            return index < sample.blendShapes.count ? Double(sample.blendShapes[index]) : 0
                        },
                        face: { PhoneFace(sample) })
        })
    }

    private nonisolated func judge(_ seen: [Seen]) {
        state.withLock { state in
            state.readings += 1
            if let time = seen.first?.time { state.newest = time }

            // Each face takes the nearest head followed so far that no other
            // face of this reading has taken; a face with none near is new.
            var before = state.followed
            var after: [Followed] = []
            for face in seen {
                var nearest: (index: Int, distance: Double)?
                for (index, candidate) in before.enumerated() {
                    let distance = candidate.position.distance(to: face.position)
                    if distance <= Self.sameHead, distance < (nearest?.distance ?? .infinity) {
                        nearest = (index, distance)
                    }
                }
                var entry = nearest.map { before.remove(at: $0.index) } ?? Followed(position: face.position)
                entry.position = face.position
                // A face the phone has lost for a moment is carried as it was:
                // its levels are a guess until it is found again.
                if face.isTracked {
                    for expression in state.watched {
                        let value = expression.value(face.level)
                        let isOn = entry.showing.contains(expression.name)
                        if !isOn, value >= expression.begins {
                            entry.showing.insert(expression.name)
                            state.began[expression.name] = face.time
                            state.pending.append(PhoneExpressionEvent(
                                expression: expression, value: value, time: face.time, face: face.face()))
                        } else if isOn, value < expression.ends {
                            entry.showing.remove(expression.name)
                        }
                    }
                    // What is no longer watched for is no longer showing.
                    let names = Set(state.watched.map(\.name))
                    entry.showing.formIntersection(names)
                }
                after.append(entry)
            }
            // A head with no face on this reading has left, and what it was
            // showing went with it.
            state.followed = after
            if state.pending.count > 256 { state.pending.removeFirst(state.pending.count - 256) }
        }
    }

    /// Forget everything seen: who was showing what, the pending events, and
    /// the clock. The list of what is watched for stays.
    nonisolated public func reset() {
        state.withLock { state in
            let watched = state.watched
            state = State()
            state.watched = watched
        }
    }
}
