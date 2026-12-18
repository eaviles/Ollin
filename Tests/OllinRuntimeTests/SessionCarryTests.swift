import Ollin
@testable import OllinRuntime
import Testing

/// What a live session carries from the sketch on stage into the one that
/// replaces it, and what a save does to both: the values turned by hand, a
/// value a save wrote, a build that lands behind another of the same text,
/// and another document taking the stage.
///
/// The sketches are built here rather than compiled, and staged through the
/// same call a landed build goes through (`SketchSession.stage`), so nothing
/// waits on a compiler. The whole path, with real builds, is
/// `OllinLiveCoding --sessiontest` and `OllinLive --savetest`.
@Suite
@MainActor
struct SessionCarryTests {
    enum Look: String, ParamOption { case dots, rings }

    final class Probe: Sketch {
        @Param(0 ... 200) var speed = 10.0
        @Param(0 ... 200, smoothing: .eased(0.5)) var glide = 10.0
        @Param(0 ... 9) var count = 3
        @Param var look = Look.dots
    }

    /// The same names, declared as other kinds: what an edit that retypes a
    /// parameter brings.
    final class Retyped: Sketch {
        @Param var speed = true
        @Param(0 ... 9) var count = 3
    }

    /// A session with a probe on stage.
    private func staged() -> (SketchSession, Probe) {
        let session = SketchSession()
        let probe = Probe()
        session.stage(probe)
        return (session, probe)
    }

    /// Turn a number by hand: the row writes the parameter and tells the host.
    private func turn(_ session: SketchSession, _ sketch: Probe, speed: Double) {
        sketch.speed = speed
        session.recordParam("speed", .number(sketch.speed))
    }

    private func handle(_ session: SketchSession, _ name: String) -> ParamHandle {
        session.params.first { $0.name == name }!
    }

    // MARK: What a reload carries

    @Test func aTurnedValueIsCarriedAndAnUntouchedOneIsNot() {
        let (session, a) = staged()
        turn(session, a, speed: 70)
        a.count = 7                             // moved from outside, never turned
        let b = Probe()
        session.stage(b)
        #expect(b.speed == 70)
        #expect(b.count == 3)
        #expect(session.tunedNames == ["speed"])
    }

    /// Turned by hand, then moved by something else (a fader, a cue): the
    /// reload brings back what the stage showed, which is what a save writes.
    @Test func aValueMovedAfterTheHandIsCarriedWhereItStands() {
        let (session, a) = staged()
        turn(session, a, speed: 70)
        a.speed = 40
        #expect(session.tunedParams.first?.stored == .number(40))
        let b = Probe()
        session.stage(b)
        #expect(b.speed == 40)
    }

    /// A smoothed parameter read mid-glide holds a value nobody chose. What is
    /// carried, and what a save writes, is where it was heading.
    @Test func aGlidingParameterIsCarriedToWhereItWasHeading() {
        let (session, a) = staged()
        a.glide = 150
        session.recordParam("glide", .number(150))
        a.$glide.advance(by: 0.1)
        #expect(a.glide > 10 && a.glide < 150, "the test's own premise: the value is mid-glide")
        #expect(session.tunedWrites.first?.stored == .number(150))
        #expect(session.tunedParams.first?.stored == .number(150))
        let b = Probe()
        session.stage(b)
        #expect(b.glide == 150)
    }

    /// The property changed kind in the edit, so the value has nowhere to go:
    /// the new default stands, and the row does not go on reading as turned.
    @Test func aValueThatNoLongerFitsLosesItsMark() {
        let (session, a) = staged()
        turn(session, a, speed: 70)
        a.count = 7
        session.recordParam("count", .number(7))
        let retyped = Retyped()
        session.stage(retyped)
        #expect(retyped.speed == true)
        #expect(retyped.count == 7)
        #expect(session.tunedNames == ["count"])
        #expect(session.tunedWrites.map(\.name) == ["count"])
    }

    // MARK: A save

    @Test func aSavedValueIsTheDeclaredOne() {
        let (session, a) = staged()
        turn(session, a, speed: 70)
        let values = session.tunedWrites
        #expect(values.map(\.name) == ["speed"])
        #expect(values.first?.declared == .number(10))
        session.saved(values)
        #expect(session.tunedNames.isEmpty)
        #expect(a.$speed.declaredValue == 70)
        #expect(a.speed == 70)
        // Reset means the saved value from here on.
        a.speed = 5
        session.resetParams()
        #expect(a.speed == 70)
        // And the next save's check of a call around a literal reads the
        // declared payload as the saved one.
        turn(session, a, speed: 80)
        #expect(session.tunedWrites.first?.declared == .number(70))
    }

    /// A parameter that moved between the save reading it and the save
    /// landing (a fader on another thread) holds a value the text does not
    /// say, so it stays turned, at the value it has.
    @Test func aParameterMovedSinceTheSaveStaysTurned() {
        let (session, a) = staged()
        turn(session, a, speed: 70)
        let values = session.tunedWrites
        a.speed = 40
        session.saved(values)
        #expect(session.tunedNames == ["speed"])
        #expect(a.$speed.declaredValue == 70)
        let b = Probe()
        session.stage(b)
        #expect(b.speed == 40)
    }

    /// A build compiled from the text before the save lands after it: the
    /// text it was built from does not hold the value, and the value is its
    /// declaration all the same.
    @Test func aBuildStartedBeforeASaveLandsWithTheSavedValue() {
        let (session, a) = staged()
        let started = session.beginEvaluation()
        turn(session, a, speed: 70)
        session.saved(session.tunedWrites)
        let late = Probe()
        session.stage(late, serial: started)
        #expect(late.speed == 70)
        #expect(late.$speed.declaredValue == 70)
        #expect(session.tunedNames.isEmpty)
        // A build started after the save reads the value from its own text
        // (here a probe whose text still says 10), and nothing is pressed on it.
        let later = Probe()
        session.stage(later)
        #expect(later.speed == 10)
        #expect(later.$speed.declaredValue == 10)
    }

    @Test func aSaveTakenBackTurnsTheParameterAgain() {
        let (session, a) = staged()
        turn(session, a, speed: 70)
        let values = session.tunedWrites
        session.saved(values)
        session.unsaved(values[0])
        #expect(session.tunedNames == ["speed"])
        #expect(a.$speed.declaredValue == 10)
        #expect(a.speed == 70)
        // The next build keeps the value, and takes nothing as saved.
        let b = Probe()
        session.stage(b)
        #expect(b.speed == 70)
        #expect(b.$speed.declaredValue == 10)
        // Brought back: the text says it again.
        session.resaved(values[0])
        #expect(session.tunedNames.isEmpty)
        #expect(b.$speed.declaredValue == 70)
    }

    /// A build compiled before the save was undone lands after it: the text
    /// it was built from may say either value, and the line says the old one
    /// again, so that is what it declares, with the turned value over it.
    @Test func aBuildOnItsWayWhenASaveIsTakenBackDeclaresWhatTheLineSaysAgain() {
        let (session, a) = staged()
        turn(session, a, speed: 70)
        let values = session.tunedWrites
        session.saved(values)
        let started = session.beginEvaluation()
        session.unsaved(values[0])
        let late = Probe()
        late.$speed.redeclare(.number(70))          // compiled from the text with the save in it
        session.stage(late, serial: started)
        #expect(late.$speed.declaredValue == 10)
        #expect(late.speed == 70)
        #expect(session.tunedNames == ["speed"])
    }

    /// The step being undone is the save's own, but the stage has been
    /// rebuilt since from text that says something else in that line (a
    /// default typed over the saved one, and evaluated). The save is not what
    /// stands there, and undoing its text is one more edit of the buffer:
    /// nothing on stage is the save's to touch.
    @Test func aSaveTakenBackOnAStageThatDeclaresSomethingElseTouchesNothing() {
        let (session, a) = staged()
        turn(session, a, speed: 70)
        let values = session.tunedWrites
        session.saved(values)
        a.$speed.redeclare(.number(35))             // the stage, rebuilt from a typed 35
        a.speed = 35
        session.unsaved(values[0])
        #expect(session.tunedNames.isEmpty)
        #expect(a.$speed.declaredValue == 35)
        session.resaved(values[0])
        #expect(a.$speed.declaredValue == 35)
        #expect(session.tunedNames.isEmpty)
    }

    /// Turned again by hand after the save, and then the save undone: the
    /// hand's value is the one turned, and stays. Moved by something that is
    /// no hand instead, it carried no mark before the undo and carries none
    /// after: it stood off the text then and stands off it now.
    @Test func aSaveTakenBackUnderALaterTurnKeepsTheTurn() {
        let (session, a) = staged()
        turn(session, a, speed: 70)
        let values = session.tunedWrites
        session.saved(values)
        turn(session, a, speed: 90)
        session.unsaved(values[0])
        #expect(a.$speed.declaredValue == 10)
        #expect(session.tunedNames == ["speed"])
        let b = Probe()
        session.stage(b)
        #expect(b.speed == 90)

        let (other, c) = staged()
        turn(other, c, speed: 70)
        let saved = other.tunedWrites
        other.saved(saved)
        c.speed = 50                                // a fader
        other.unsaved(saved[0])
        #expect(c.$speed.declaredValue == 10)
        #expect(other.tunedNames.isEmpty)
    }

    /// Two saves of one parameter, the second writing the first one's old
    /// value back (a shape dragged away and dragged home), and both undone:
    /// the first undo leaves a value the text does not say, with its dot, and
    /// the second makes the text say it again, so the dot goes.
    @Test func twoSavesTakenBackLeaveNoMarkOnTheValueTheTextSaysAgain() {
        let (session, a) = staged()
        turn(session, a, speed: 70)
        let first = session.tunedWrites
        session.saved(first)
        turn(session, a, speed: 10)
        let second = session.tunedWrites
        session.saved(second)
        #expect(session.tunedNames.isEmpty && a.$speed.declaredValue == 10)
        session.unsaved(second[0])
        #expect(session.tunedNames == ["speed"] && a.$speed.declaredValue == 70 && a.speed == 10)
        session.unsaved(first[0])
        #expect(a.$speed.declaredValue == 10 && a.speed == 10)
        #expect(session.tunedNames.isEmpty, "the value the text says again kept its dot")
        // And forward again, the same two states in the other order.
        session.resaved(first[0])
        #expect(session.tunedNames == ["speed"] && a.$speed.declaredValue == 70)
        session.resaved(second[0])
        #expect(session.tunedNames.isEmpty && a.$speed.declaredValue == 10)
    }

    /// A save's text comes back (a redo) under a parameter that has gone back
    /// to what the line said before it: it said what the text said, and no
    /// longer does, so it is turned at it.
    @Test func aSaveBroughtBackUnderTheOldValueTurnsIt() {
        let (session, a) = staged()
        turn(session, a, speed: 70)
        let values = session.tunedWrites
        session.saved(values)
        session.unsaved(values[0])
        session.resetParams(["speed"])              // back to 10, and no mark
        #expect(session.tunedNames.isEmpty && a.speed == 10)
        session.resaved(values[0])
        #expect(a.$speed.declaredValue == 70)
        #expect(session.tunedNames == ["speed"], "the code says 70, the sketch holds 10, and nothing says so")
        let b = Probe()
        session.stage(b)
        #expect(b.speed == 10)
    }

    /// A fresh save lands under a parameter that has moved since it was read
    /// and carries no mark: the text says one value and the sketch holds
    /// another, so the parameter is turned from then on.
    @Test func aSaveUnderAnotherValueLeavesTheParameterTurned() {
        let (session, a) = staged()
        turn(session, a, speed: 70)
        let values = session.tunedWrites
        session.resetParams(["speed"])              // back to 10, and no mark
        #expect(session.tunedNames.isEmpty && a.speed == 10)
        session.saved(values)                       // the text says 70
        #expect(session.tunedNames == ["speed"])
        #expect(a.$speed.declaredValue == 70)
        let b = Probe()
        session.stage(b)
        #expect(b.speed == 10)
    }

    /// Everything put back leaves nothing turned, a name whose parameter the
    /// sketch on stage no longer declares included.
    @Test func resetAllForgetsATurnWhoseParameterIsGone() {
        let (session, a) = staged()
        a.glide = 150
        session.recordParam("glide", .number(150))
        let retyped = Retyped()                     // declares no glide
        session.stage(retyped)
        session.resetParams()
        let back = Probe()
        session.stage(back)
        #expect(back.glide == 10)
        #expect(session.tunedNames.isEmpty)
    }

    // MARK: The same text landing again

    /// The optimized build behind a plain one is the same sketch arriving
    /// again, so it takes every parameter as the stage holds it: one a fader
    /// moved and nobody turned, and the declared value a save moved.
    @Test func theSameTextLandingAgainTakesEverythingTheStageHolds() {
        let session = SketchSession()
        let started = session.beginEvaluation()
        let plain = Probe()
        session.stage(plain, serial: started)
        plain.count = 7                         // a fader, never turned
        plain.look = .rings
        turn(session, plain, speed: 70)
        session.saved(session.tunedWrites)
        plain.glide = 120
        let optimized = Probe()
        session.stage(optimized, continues: true, serial: started)
        #expect(optimized.count == 7)
        #expect(optimized.look == .rings)
        #expect(optimized.speed == 70)
        #expect(optimized.$speed.declaredValue == 70)
        #expect(optimized.glide == 120)
        #expect(session.tunedNames.isEmpty)
        optimized.speed = 5
        session.resetParams()
        #expect(optimized.speed == 70)
    }

    /// And it arrives in the stage's variation. Left to roll its own, a
    /// piece that starts over on each swap would reshuffle a moment after
    /// the plain build put it up.
    @Test func theSameTextLandingAgainKeepsTheVariation() {
        let session = SketchSession()
        let started = session.beginEvaluation()
        let plain = Probe()
        session.stage(plain, serial: started)
        plain.seed(4242424242)
        let optimized = Probe()
        session.stage(optimized, continues: true, serial: started)
        #expect(optimized.variation == 4242424242)
        // New text rolls its own, as it always did.
        let next = Probe()
        session.stage(next)
        #expect(next.variation != 4242424242)
    }

    // MARK: Another document

    @Test func anotherDocumentStartsWithNothingCarried() {
        let (session, a) = staged()
        turn(session, a, speed: 70)
        session.saved(session.tunedWrites)
        turn(session, a, speed: 90)
        session.recordSeed(1234567890)
        session.forgetDocument()
        #expect(session.tunedNames.isEmpty)
        // The old sketch is still on stage while the new one compiles, and a
        // row turned there in the meantime is the old document's too.
        let started = session.beginEvaluation()     // the new document's build is on its way
        a.count = 7
        session.recordParam("count", .number(7))
        session.saved([ParamWrite.Value(name: "speed", stored: .number(55))])
        let other = Probe()
        session.stage(other, serial: started)
        #expect(other.speed == 10)
        #expect(other.$speed.declaredValue == 10)
        #expect(other.count == 3)
        #expect(other.variation != 1234567890)
        #expect(session.tunedNames.isEmpty)
        #expect(session.tunedWrites.isEmpty)
        // From here it is a session like any other.
        other.speed = 33
        session.recordParam("speed", .number(33))
        let next = Probe()
        session.stage(next)
        #expect(next.speed == 33)
    }

    // MARK: The variation

    @Test func aVariationKeptOnceIsKeptOnce() {
        let (session, a) = staged()
        a.seed(4242424242)
        session.carryVariationOnce()
        let b = Probe()
        session.stage(b)
        #expect(b.variation == 4242424242)
        let c = Probe()
        session.stage(c)
        #expect(c.variation != 4242424242)
    }

    @Test func aNavigatedVariationOutranksOneKeptOnce() {
        let (session, a) = staged()
        a.seed(4242424242)
        session.recordSeed(7777777777)
        session.carryVariationOnce()
        let b = Probe()
        session.stage(b)
        #expect(b.variation == 7777777777)
        let c = Probe()
        session.stage(c)
        #expect(c.variation == 7777777777)
    }
}
