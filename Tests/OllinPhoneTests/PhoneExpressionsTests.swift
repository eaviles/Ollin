import Testing
import Foundation
import simd
import Ollin
@testable import OllinPhone

/// What a face is doing, as things that happen: an expression begins once,
/// is over only under its lower level, and is judged for each face apart.
/// Staged faces, no phone, no GPU.
///
/// No time limit, on purpose: the type is main-actor bound, so each test waits
/// its turn behind every drawing test in the process, and a limit would time
/// that wait and never the work, which is a few microseconds.
@MainActor
@Suite struct PhoneExpressionsTests {

    /// A face at `x` across the room showing the given blendshapes.
    private func face(_ shapes: [PhoneBlendShape: Double], at time: Double, x: Double = 0,
                      tracked: Bool = true) -> PhoneFace {
        PhoneFace(isTracked: tracked, timestamp: time, headPosition: Vector3(x, 1.5, 0), blendShapes: shapes)
    }

    private func eyes(_ level: Double) -> [PhoneBlendShape: Double] {
        [.eyeBlinkLeft: level, .eyeBlinkRight: level]
    }

    @Test func aBlinkIsOneEventHoweverManyReadingsItLasts() {
        let seen = PhoneExpressions()
        // Lids down over five readings and up again over five.
        let levels = [0.1, 0.3, 0.55, 0.7, 0.9, 0.95, 0.8, 0.5, 0.3, 0.1]
        for (index, level) in levels.enumerated() {
            seen.see([face(eyes(level), at: Double(index) / 60)])
        }
        let events = seen.events()
        #expect(events.count == 1)
        #expect(events.first?.expression == .blink)
        #expect(events.first?.time == 3.0 / 60, "it begins on the first reading at or past its level")
        #expect(abs((events.first?.value ?? 0) - 0.7) < 1e-12)
        #expect(seen.events().isEmpty, "an event is handed out once")
        #expect(!seen.isShowing(.blink), "and it is over once the lids are up")
    }

    @Test func aLevelHeldBetweenTheTwoThresholdsNeitherBeginsNorEnds() {
        let seen = PhoneExpressions()
        // Hovering under the level it begins at: nothing.
        for (index, level) in [0.45, 0.55, 0.5, 0.58, 0.52].enumerated() {
            seen.see([face(eyes(level), at: Double(index))])
        }
        #expect(seen.events().isEmpty)
        // Up past it, then hovering above the level it ends under: one, still showing.
        for (index, level) in [0.65, 0.45, 0.62, 0.41, 0.6, 0.44].enumerated() {
            seen.see([face(eyes(level), at: 10 + Double(index))])
        }
        #expect(seen.events().count == 1)
        #expect(seen.isShowing(.blink))
        // Down under it, and up again: a second.
        seen.see([face(eyes(0.2), at: 20)])
        #expect(!seen.isShowing(.blink))
        seen.see([face(eyes(0.9), at: 21)])
        #expect(seen.events().count == 1)
    }

    @Test func oneEyeIsAWinkAndBothAreABlink() {
        let seen = PhoneExpressions()
        seen.see([face([.eyeBlinkLeft: 0.9, .eyeBlinkRight: 0.05], at: 0)])
        #expect(seen.events().map(\.expression) == [.winkLeft])
        seen.see([face(eyes(0.05), at: 1)])
        seen.see([face(eyes(0.9), at: 2)])
        #expect(seen.events().map(\.expression) == [.blink], "both eyes shut is no wink")
        #expect(face(eyes(0.9), at: 0).expression(.winkLeft) < 0.1)
        #expect(face(eyes(0.9), at: 0).expression(.blink) == 0.9)
    }

    @Test func eachFaceIsJudgedApartAndAnEventCarriesItsFace() {
        let seen = PhoneExpressions()
        let rest = eyes(0.05)
        seen.see([face(rest, at: 0, x: -0.4), face(rest, at: 0, x: 0.4)])
        // The one on the right blinks, then the one on the left while the
        // first is still shut. Their order in the list changes on the way.
        seen.see([face(rest, at: 1, x: -0.41), face(eyes(0.9), at: 1, x: 0.42)])
        seen.see([face(eyes(0.9), at: 2, x: 0.43), face(eyes(0.9), at: 2, x: -0.4)])
        let events = seen.events()
        #expect(events.count == 2)
        #expect(events.map { $0.face.headPosition.x > 0 } == [true, false])
        #expect(events.map(\.time) == [1, 2])
        // One opens: the expression is still showing, on the other.
        seen.see([face(rest, at: 3, x: 0.43), face(eyes(0.9), at: 3, x: -0.4)])
        #expect(seen.isShowing(.blink))
        #expect(seen.events().isEmpty)
        // A face that leaves takes what it was showing with it.
        seen.see([face(rest, at: 4, x: 0.43)])
        #expect(!seen.isShowing(.blink))
    }

    @Test func aFaceThePhoneHasLostIsCarriedAsItWas() {
        let seen = PhoneExpressions()
        seen.see([face([.jawOpen: 0.6], at: 0)])
        #expect(seen.events().map(\.expression) == [.mouthOpen])
        // Lost: whatever levels it guesses change nothing.
        seen.see([face([.jawOpen: 0], at: 1, tracked: false)])
        #expect(seen.isShowing(.mouthOpen))
        seen.see([face([.jawOpen: 0, .mouthPucker: 1], at: 2, tracked: false)])
        #expect(seen.events().isEmpty)
        // Found again, still open: no second event.
        seen.see([face([.jawOpen: 0.7], at: 3)])
        #expect(seen.events().isEmpty && seen.isShowing(.mouthOpen))
    }

    @Test func theTimeSinceIsCountedOnTheReadingsOwnClock() {
        let seen = PhoneExpressions()
        #expect(seen.timeSince(.smile) > 1e100, "huge before it has ever begun")
        let smiling: [PhoneBlendShape: Double] = [.mouthSmileLeft: 0.8, .mouthSmileRight: 0.4]
        seen.see([face(smiling, at: 100)])
        #expect(seen.timeSince(.smile) == 0)
        seen.see([face(smiling, at: 100.25)])
        #expect(seen.timeSince(.smile) == 0.25)
        seen.see([PhoneFace]())        // nobody in view: the clock holds
        #expect(seen.timeSince(.smile) == 0.25)
        #expect(seen.readingCount == 3)
    }

    @Test func theWatchedListDecidesWhatIsAnEvent() {
        let seen = PhoneExpressions()
        #expect(seen.watched == PhoneExpression.common)
        // A reading of the sketch's own, beside one named one with other levels.
        let surprise = PhoneExpression(named: "surprise", of: [.jawOpen, .browInnerUp], begins: 0.45)
        #expect(abs(surprise.ends - 0.3) < 1e-12, "two thirds of where it begins, unless told")
        seen.watched = [.blink, surprise, .blink.with(begins: 0.85)]
        #expect(seen.watched.map(\.name) == ["blink", "surprise"], "one of a name, the last given")
        #expect(seen.watched[0].begins == 0.85)

        seen.see([face([.jawOpen: 0.6, .browInnerUp: 0.5, .eyeBlinkLeft: 0.7, .eyeBlinkRight: 0.7], at: 0)])
        #expect(seen.events().map(\.expression.name) == ["surprise"],
                "the mouth alone is no longer watched, and the blink waits for 0.85")
        #expect(!seen.isShowing(.mouthOpen))
        // Taken off the list while showing, it is no longer showing.
        seen.watched = [.blink]
        seen.see([face([.jawOpen: 0.6, .browInnerUp: 0.5], at: 1)])
        #expect(!seen.isShowing(surprise))

        // One blendshape is an expression too.
        let sideways = PhoneExpression(.jawLeft, begins: 0.4)
        #expect(sideways.name == "jawLeft")
        seen.watched = [sideways]
        seen.see([face([.jawLeft: 0.5], at: 2)])
        #expect(seen.events().first?.expression == sideways)
    }

    @Test func resetForgetsWhatWasSeenAndKeepsWhatIsWatched() {
        let seen = PhoneExpressions()
        seen.watched = [.smile]
        seen.see([face([.mouthSmileLeft: 0.9, .mouthSmileRight: 0.9], at: 5)])
        seen.reset()
        #expect(seen.events().isEmpty && !seen.isShowing(.smile) && seen.readingCount == 0)
        #expect(seen.timeSince(.smile) > 1e100)
        #expect(seen.watched == [.smile])
        // Still smiling on the next reading: to a fresh pair of eyes it begins.
        seen.see([face([.mouthSmileLeft: 0.9, .mouthSmileRight: 0.9], at: 6)])
        #expect(seen.events().count == 1)
    }

    @Test func theWiresOwnReadingIsJudgedLikeAStagedOne() {
        // The device feeds samples; a sketch stages faces. Both have to say
        // the same thing about the same face.
        func sample(_ level: Float, at time: Double) -> PhoneFaceSample {
            var shapes = [Float](repeating: 0, count: PhoneBlendShape.allCases.count)
            shapes[Int(PhoneBlendShape.eyeBlinkLeft.rawValue)] = level
            shapes[Int(PhoneBlendShape.eyeBlinkRight.rawValue)] = level
            return PhoneFaceSample(isTracked: true, timestamp: time, headOrientation: SIMD4<Float>(0, 0, 0, 1),
                                   headPosition: SIMD3<Float>(0.1, 1.5, 0.2), blendShapes: shapes,
                                   meshVertices: [])
        }
        let wire = PhoneExpressions(), staged = PhoneExpressions()
        for (index, level) in [Float(0.1), 0.7, 0.9, 0.2, 0.8].enumerated() {
            let reading = sample(level, at: Double(index))
            wire.see([reading])
            staged.see([PhoneFace(reading)])
        }
        let a = wire.events(), b = staged.events()
        #expect(a.count == 2 && b.count == 2)
        #expect(a.map(\.time) == b.map(\.time) && a.map(\.value) == b.map(\.value))
        #expect(a.map(\.expression) == b.map(\.expression))
        #expect(a.first?.face.headPosition == Vector3(Double(Float(0.1)), 1.5, Double(Float(0.2))))
    }
}
