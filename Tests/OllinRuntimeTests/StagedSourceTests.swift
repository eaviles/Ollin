import Ollin
@testable import OllinRuntime
import Testing

/// The text a host knows the sketch on stage by: where a place in the built
/// text stands once a save has written values into it, what the equivalent
/// text reads, and what becomes of a save whose text is taken back.
///
/// Text alone, no compile. That a sketch dragged after a save lands where the
/// drag put it is `OllinLive --dragtest`; that a save taken back in the
/// performance host's editor turns the parameter again is
/// `OllinLiveCoding --sessiontest`.
@Suite
struct StagedSourceTests {

    private let built = """
    import Ollin

    final class Probe: Sketch {
        @Param(0...200) var radius = 120.0
        @Param var caption = \"\"\"
            one
            two
            \"\"\"
        @Param(0...9) var count = 3

        override func draw() {
            drawCircle(540, 540, radius)
            drawRect(10, 20, 30, 40)
        }
    }

    """

    private func value(_ name: String, _ stored: ParamStored, declared: ParamStored? = nil) -> ParamWrite.Value {
        ParamWrite.Value(name: name, stored: stored, declared: declared)
    }

    /// The line and column (both from 1, the column in bytes) of the first
    /// place `needle` stands in `text`.
    private func place(of needle: String, in text: String) -> (line: Int, column: Int) {
        let bytes = Array(text.utf8), find = Array(needle.utf8)
        var line = 1, start = 0
        for index in 0 ... bytes.count - find.count {
            if Array(bytes[index ..< index + find.count]) == find { return (line, index - start + 1) }
            if bytes[index] == UInt8(ascii: "\n") { line += 1; start = index + 1 }
        }
        Issue.record("\(needle) is not in the text")
        return (0, 0)
    }

    // MARK: A place carried across a change

    @Test func aPlaceBelowALongerValueKeepsItsLineAndColumn() {
        let result = ParamWrite.writing(built, values: [value("radius", .number(86.123456))])
        let shift = SourceShift(from: built, to: result.text, edits: result.edits)
        let circle = place(of: "(540, 540, radius)", in: built)
        let moved = shift.moved(line: circle.line, column: circle.column)
        #expect(moved?.line == circle.line && moved?.column == circle.column)
        // And it is the same call in the new text.
        let there = place(of: "(540, 540, radius)", in: result.text)
        #expect(moved?.line == there.line && moved?.column == there.column)
    }

    @Test func aPlaceLaterOnTheSameLineMovesByWhatTheValueGrew() {
        let old = "@Param var a = 1.0; let b = f(2)\n"
        let result = ParamWrite.writing(old, values: [value("a", .number(123.456))])
        #expect(result.text == "@Param var a = 123.456; let b = f(2)\n")
        let shift = SourceShift(from: old, to: result.text, edits: result.edits)
        let call = place(of: "(2)", in: old)
        let moved = shift.moved(line: call.line, column: call.column)
        let there = place(of: "(2)", in: result.text)
        #expect(moved?.line == 1 && moved?.column == there.column)
        #expect(there.column == call.column + 4)
    }

    /// A text of several lines written again on one takes lines out of the
    /// file, and everything under it moves up by as many.
    @Test func aPlaceBelowAValueThatLostLinesMovesUp() {
        let result = ParamWrite.writing(built, values: [value("caption", .text("three"))])
        #expect(result.written == ["caption"])
        let shift = SourceShift(from: built, to: result.text, edits: result.edits)
        let rect = place(of: "(10, 20, 30, 40)", in: built)
        let there = place(of: "(10, 20, 30, 40)", in: result.text)
        #expect(there.line < rect.line, "the test's own premise: the value lost lines")
        let moved = shift.moved(line: rect.line, column: rect.column)
        #expect(moved?.line == there.line && moved?.column == there.column)
        // Above the value nothing moved.
        let radius = place(of: "(0...200)", in: built)
        #expect(shift.moved(line: radius.line, column: radius.column)?.line == radius.line)
    }

    @Test func aPlaceInsideWhatWasReplacedHasNowhereToGo() {
        let old = "@Param var a = make(1.0)\nlet b = 2\n"
        // The whole of `make(1.0)` stands replaced.
        let shift = SourceShift(from: old, to: "@Param var a = 5.0\nlet b = 2\n",
                                edits: [ParamWrite.Replaced(range: 15 ..< 24, length: 3)])
        let inside = place(of: "(1.0)", in: old)
        #expect(shift.moved(line: inside.line, column: inside.column) == nil)
        // The byte before it and the line after it both have a place.
        #expect(shift.moved(line: 1, column: 15)?.column == 15)
        #expect(shift.moved(line: 2, column: 5)?.column == 5)
    }

    @Test func aPlaceTheOldTextNeverHadIsRefused() {
        let shift = SourceShift(from: "a\nb\n", to: "a\nb\n", edits: [])
        #expect(shift.moved(line: 0, column: 1) == nil)
        #expect(shift.moved(line: 1, column: 0) == nil)
        #expect(shift.moved(line: 9, column: 1) == nil)
        #expect(shift.moved(line: 1, column: 40) == nil)
        #expect(shift.moved(line: 2, column: 1)?.line == 2)
    }

    /// A column is a count of bytes, so an accent above the place does not
    /// move it and one before it on the line is counted as it is written.
    @Test func placesAreCountedInBytes() {
        let old = "// café\n@Param var a = 1.0 /* né */; f(2)\n"
        let result = ParamWrite.writing(old, values: [value("a", .number(22.5))])
        let shift = SourceShift(from: old, to: result.text, edits: result.edits)
        let call = place(of: "(2)", in: old)
        let there = place(of: "(2)", in: result.text)
        let moved = shift.moved(line: call.line, column: call.column)
        #expect(moved?.line == there.line && moved?.column == there.column)
    }

    // MARK: The text the stage stands for

    @Test func aFreshStageStandsForItsOwnText() {
        let stage = StagedSource(built: built)
        #expect(stage.stands(for: built))
        #expect(stage.place(line: 12, column: 19)?.line == 12)
        #expect(!stage.stands(for: built + " "))
    }

    /// The equivalent text after a save is, byte for byte, what the same save
    /// leaves in the host's own source.
    @Test func aSaveIsWrittenIntoTheEquivalentTextAsItIsIntoTheSource() {
        var stage = StagedSource(built: built)
        let values = [value("radius", .number(86.5)), value("count", .number(7))]
        let source = ParamWrite.writing(built, values: values, built: stage.equivalent)
        let records = stage.saved(values)
        #expect(records.map(\.name) == ["radius", "count"])
        #expect(stage.stands(for: source.text))
        #expect(!stage.stands(for: built))
        // A second save lands on the first.
        let again = [value("radius", .number(90.25), declared: .number(86.5))]
        let second = ParamWrite.writing(source.text, values: again, built: stage.equivalent)
        stage.saved(again)
        #expect(stage.stands(for: second.text))
        #expect(second.text.contains("var radius = 90.25"))
        // A value that already stands there changes nothing, and has no record.
        let nothing = stage.saved(again)
        #expect(nothing.isEmpty)
        #expect(stage.stands(for: second.text))
    }

    /// The source has been typed in since the stage was built: the save goes
    /// into the declarations that still read as the stage's, and the
    /// equivalent text takes the same values and none of the typing.
    @Test func aSaveOverTypedTextLeavesTheTypingOutOfTheEquivalent() {
        var stage = StagedSource(built: built)
        let typed = built.replacingOccurrences(of: "drawRect(10, 20, 30, 40)", with: "drawRect(11, 20, 30, 40)")
        let values = [value("radius", .number(86.5))]
        let source = ParamWrite.writing(typed, values: values, built: stage.equivalent)
        #expect(source.written == ["radius"])
        stage.saved(values)
        #expect(stage.equivalent == built.replacingOccurrences(of: "radius = 120.0", with: "radius = 86.5"))
        #expect(!stage.stands(for: source.text))
    }

    @Test func aPlaceIsCarriedThroughEverySave() {
        var stage = StagedSource(built: built)
        let rect = place(of: "(10, 20, 30, 40)", in: built)
        stage.saved([value("caption", .text("three"))])
        stage.saved([value("radius", .number(1.0 / 3))])
        stage.saved([value("count", .number(8))])
        let there = place(of: "(10, 20, 30, 40)", in: stage.equivalent)
        let moved = stage.place(line: rect.line, column: rect.column)
        #expect(moved?.line == there.line && moved?.column == there.column)
        #expect(there.line != rect.line)
    }

    // MARK: A save taken back

    @Test func aSaveTakenBackPutsTheDeclarationBackAndBroughtBackRestoresIt() {
        var stage = StagedSource(built: built)
        let saved = value("radius", .number(86.5), declared: .number(120))
        let records = stage.saved([saved])
        #expect(records.map(\.value) == [saved])
        let after = stage.equivalent
        let took = stage.takeBack(records[0])
        #expect(took)
        #expect(stage.stands(for: built))
        // Taken back twice is taken back once.
        let again = stage.takeBack(records[0])
        #expect(!again)
        let brought = stage.bringBack(records[0])
        #expect(brought)
        #expect(stage.stands(for: after))
        let twice = stage.bringBack(records[0])
        #expect(!twice)
    }

    /// Two saves of one parameter are two steps, undone latest first, and the
    /// second one saving the first's old value back is no ambiguity: each
    /// record names its own before and after.
    @Test func twoSavesOfOneParameterComeBackOneAtATime() {
        var stage = StagedSource(built: built)
        let first = stage.saved([value("radius", .number(86.5), declared: .number(120))])
        let middle = stage.equivalent
        let second = stage.saved([value("radius", .number(120), declared: .number(86.5))])
        #expect(stage.stands(for: built), "the second save wrote the first one's old value back")
        _ = stage.takeBack(second[0])
        #expect(stage.stands(for: middle))
        _ = stage.bringBack(second[0])
        #expect(stage.stands(for: built))
        _ = stage.takeBack(second[0])
        _ = stage.takeBack(first[0])
        #expect(stage.stands(for: built))
        // Out of order, the older one has nothing to hold on to.
        var other = StagedSource(built: built)
        let one = other.saved([value("radius", .number(86.5))])
        other.saved([value("radius", .number(90.25))])
        let refused = other.takeBack(one[0])
        #expect(!refused)
        #expect(other.equivalent.contains("radius = 90.25"))
    }

    /// A record belongs to the text it was made in. On a stage rebuilt since
    /// from text that reads another way in that line, it changes nothing; on
    /// one rebuilt from the saved text itself, it still takes the save back.
    @Test func aRecordIsHonoredOnlyWhereTheTextStillReadsAsItLeftIt() {
        var stage = StagedSource(built: built)
        let records = stage.saved([value("radius", .number(86.5))])
        let saved = stage.equivalent
        var retyped = StagedSource(built: saved.replacingOccurrences(of: "radius = 86.5", with: "radius = 35.0"))
        let touched = retyped.takeBack(records[0])
        #expect(!touched)
        #expect(retyped.equivalent.contains("radius = 35.0"))
        var rebuilt = StagedSource(built: saved)
        let took = rebuilt.takeBack(records[0])
        #expect(took)
        #expect(rebuilt.stands(for: built))
        #expect(!rebuilt.stands(for: rebuilt.built))
    }

    /// The save taken back is the one that took lines out of the text, so a
    /// place under it moves down again by as many, while the other save stays.
    @Test func aSaveTakenBackKeepsTheOtherSavesAndThePlaces() {
        var stage = StagedSource(built: built)
        let caption = stage.saved([value("caption", .text("three"))])
        stage.saved([value("count", .number(7))])
        let rect = place(of: "(10, 20, 30, 40)", in: built)
        let folded = stage.place(line: rect.line, column: rect.column)
        #expect(folded?.line == rect.line - 3, "the test's own premise: the save took three lines out")
        let text = built.replacingOccurrences(of: "count = 3", with: "count = 7")
        let took = stage.takeBack(caption[0])
        #expect(took)
        #expect(stage.stands(for: text))
        #expect(stage.equivalent.contains("count = 7"))
        // The place is where the text has it again.
        let there = place(of: "(10, 20, 30, 40)", in: text)
        let moved = stage.place(line: rect.line, column: rect.column)
        #expect(moved?.line == there.line && moved?.column == there.column)
        #expect(there.line == rect.line)
    }
}
