import Ollin
@testable import OllinRuntime
import Testing

/// Writing tuned parameter values back into the `@Param` lines they came from.
///
/// Every check works on text alone, the way the hosts call it: hand it a
/// sketch's source and the values the inspector holds, and read the source
/// back. No GPU, no compile. The end-to-end proof that the file it writes
/// still builds and carries the values is `OllinLive --savetest`.
@Suite
struct ParamWriteTests {

    private func written(_ source: String,
                         _ values: (name: String, stored: ParamStored)...) -> ParamWrite.Result {
        ParamWrite.writing(source, values: values)
    }

    // MARK: The everyday case

    @Test func aNumberTakesTheTunedValue() {
        let result = written("@Param(0...200) var radius = 120.0", ("radius", .number(86.5)))
        #expect(result.text == "@Param(0...200) var radius = 86.5")
        #expect(result.written == ["radius"])
        #expect(result.refused.isEmpty)
    }

    /// A saved number is the number the sketch held: the shortest text that
    /// reads back as exactly that value, so a rebuild from the file draws
    /// what was on screen when it was saved. A value put there by hand is
    /// short because the hand's controls land on short values, never because
    /// the save rounded it.
    @Test func aNumberIsWrittenAsTheNumberHeld() {
        let cases: [Double] = [
            2.4027931415929205, 0.1757983826754386, 0.00034567891, 0.25,
            987.65, 1000.04, -1.7000431, 1.0 / 3, 1.5e-10, 6.02e23, 0.1 + 0.2,
            123456.789, 5e-324, 1.7976931348623157e308, 0.7322834645669292,
        ]
        for value in cases {
            let result = written("@Param var speed = 1.0", ("speed", .number(value)))
            let text = String(result.text.dropFirst("@Param var speed = ".count))
            #expect(Double(text) == value, "\(value) was written as \(text)")
            // A `Double` by its own text, whatever stands beside it.
            #expect(text.contains(".") || text.contains("e"), "\(text) reads as an Int")
        }
        #expect(written("@Param(0...4) var speed = 1.0", ("speed", .number(0.25))).text
            == "@Param(0...4) var speed = 0.25")
        #expect(written("@Param(0...2000) var reach = 1.0", ("reach", .number(987.65))).text
            == "@Param(0...2000) var reach = 987.65")
        #expect(written("@Param(0...2000, step: 0.01) var reach = 1.0", ("reach", .number(1000.04))).text
            == "@Param(0...2000, step: 0.01) var reach = 1000.04")
    }

    /// The same promise for every number a value is made of: the ends of a
    /// range, the items of a list, the fields of a point, a curve's points
    /// (two that stand a hair apart stay two), and a color's channels.
    @Test func everyNumberInsideAValueIsTheNumberHeld() {
        let third = 1.0 / 3
        #expect(written("@Param(0...1) var band = 0.2...0.8", ("band", .range(lower: third, upper: 0.987654321))).text
            == "@Param(0...1) var band = \(third)...0.987654321")
        #expect(written("@Param var steps = [0.5, 1.0]", ("steps", .numbers([third, 0.50001]))).text
            == "@Param var steps = [\(third), 0.50001]")
        #expect(written("@Param(x: 0...1, y: 0...1) var at = Vector2(0.5, 0.5)",
                        ("at", .vector(x: third, y: 0.123456789))).text
            == "@Param(x: 0...1, y: 0...1) var at = Vector2(\(third), 0.123456789)")
        let close = written("@Param var ease = ResponseCurve([(0.0, 0.0), (1.0, 1.0)])",
                            ("ease", .curve([Vector2(0.5, 0), Vector2(0.50001, 1)])))
        #expect(close.text.contains("0.50001"), "two points a hair apart were written as one: \(close.text)")
        let tint = written("@Param var tint: Color = .purple",
                           ("tint", .color(red: 0.5019607843137255, green: third, blue: 0, alpha: 0.98765)))
        #expect(tint.text.hasSuffix("= Color(red: 0.5019607843137255, green: \(third), blue: 0, alpha: 0.98765)"))
    }

    /// A zero written with a minus sign is the value held when the sketch
    /// holds one, and it reads back as one.
    @Test func aNegativeZeroIsWrittenAsOne() {
        let result = written("@Param(-1...1) var lean = 0.5", ("lean", .number(-0.0)))
        let text = String(result.text.dropFirst("@Param(-1...1) var lean = ".count))
        #expect(Double(text)?.sign == .minus && Double(text) == 0, "written as \(text)")
        // Under a default written whole, and inside a call, where a whole
        // number would otherwise be written as an `Int`'s.
        #expect(written("@Param(-1...1) var lean = 0", ("lean", .number(-0.0))).text
            == "@Param(-1...1) var lean = -0.0")
        #expect(written("@Param(x: -1...1, y: -1...1) var at = Vector2(0.5, 0.5)",
                        ("at", .vector(x: -0.0, y: 0))).text
            == "@Param(x: -1...1, y: -1...1) var at = Vector2(-0.0, 0)")
    }

    /// The declaration's own text is not the value's: the range, the label, the
    /// group, and anything after the value stay exactly as they were.
    @Test func everythingAroundTheValueSurvives() {
        let source = """
        final class Sketch1: Sketch {
            /// How wide the ring is drawn.
            @Param("Ring", 0...200, step: 5, icon: "circle", group: "Shape")
            private var radius = 120.0   // tuned by eye

            @Param(0...10) var speed = 1.0
        }
        """
        let result = written(source, ("radius", .number(65)))
        #expect(result.text.contains(#"@Param("Ring", 0...200, step: 5, icon: "circle", group: "Shape")"#))
        #expect(result.text.contains("private var radius = 65.0   // tuned by eye"))
        #expect(result.text.contains("/// How wide the ring is drawn."))
        #expect(result.text.contains("@Param(0...10) var speed = 1.0"))   // untouched
    }

    /// A description holds whatever a sentence holds: a comma, a parenthesis,
    /// an equals sign, even the word `var`. The walk steps over the string
    /// whole, so none of it is read as the declaration, and the value after
    /// the attribute is the one written.
    @Test func aDescriptionIsSteppedOverWhole() {
        let source = """
        @Param("Clock", 0...0.5, step: 0.001, group: "Plate",
               help: "The clock (in turns a second), var speed = 2 is twice it.")
        var clock = 0.045
        """
        let result = written(source, ("clock", .number(0.06)))
        #expect(result.text.hasSuffix("var clock = 0.06"))
        #expect(result.text.contains(#"help: "The clock (in turns a second), var speed = 2 is twice it.")"#))
        #expect(result.written == ["clock"])
        #expect(result.refused.isEmpty)
    }

    /// A parameter nobody turned is not in the set, so its line is not even read.
    @Test func onlyTheNamedParametersMove() {
        let source = "@Param(0...5) var a = 1.0\n@Param(0...5) var b = 2.0"
        let result = written(source, ("b", .number(4)))
        #expect(result.text == "@Param(0...5) var a = 1.0\n@Param(0...5) var b = 4.0")
    }

    // MARK: The two rules that keep the file compiling

    /// A `Double` parameter is a `Double` only because of the range beside it, so a
    /// fraction must keep its point. Without this the line reads as an `Int`
    /// and the declaration stops compiling.
    @Test func aFractionKeepsItsPoint() {
        let result = written("@Param(0...200) var radius = 120", ("radius", .number(86.5)))
        #expect(result.text.hasSuffix("= 86.5"))
    }

    /// A whole value written into a whole default stays whole, so a parameter turned
    /// to a round number reads the way its author wrote it.
    @Test func aWholeValueStaysWhole() {
        let result = written("@Param(1...12) var rings = 5", ("rings", .number(8)))
        #expect(result.text.hasSuffix("= 8"))
    }

    @Test func aWholeValueUnderAFractionKeepsThePoint() {
        let result = written("@Param(0...200) var radius = 120.0", ("radius", .number(80)))
        #expect(result.text.hasSuffix("= 80.0"))
    }

    /// Both ends of a range carry a point for the same reason: `40...50` reads
    /// as a range of `Int`, which no `ClosedRange<Double>` parameter can take.
    @Test func bothEndsOfARangeKeepTheirPoint() {
        let result = written("@Param(in: 0...50) var sizes = 5.0...20.0",
                             ("sizes", .range(lower: 40, upper: 50)))
        #expect(result.text.hasSuffix("= 40.0...50.0"))
    }

    // MARK: Every kind of value

    @Test func aToggleWritesItsWord() {
        #expect(written("@Param var filled = true", ("filled", .boolean(false)))
                    .text.hasSuffix("= false"))
    }

    /// A case keeps the spelling its author chose, because both compile and
    /// only one of them is what the file already reads like.
    @Test func aMenuKeepsTheSpellingItWasWrittenWith() {
        #expect(written("@Param var style: Style = .dots", ("style", .option("rings")))
                    .text.hasSuffix("= .rings"))
        #expect(written("@Param var style = Style.dots", ("style", .option("rings")))
                    .text.hasSuffix("= Style.rings"))
    }

    /// A curve built from a closure carries a serial rather than a member name,
    /// so there is nothing to write and the parameter says so.
    @Test func aChoiceWithNoNameIsRefused() {
        let result = written("@Param var curve: Easing = .easeOut", ("curve", .option("curve 3")))
        #expect(result.written.isEmpty)
        #expect(result.refused == [.init(name: "curve", reason: .unnamed("curve 3"))])
    }

    @Test func aColorWritesItsComponents() {
        let result = written("@Param var tint: Color = .purple",
                             ("tint", .color(red: 0.25, green: 0.5, blue: 1, alpha: 1)))
        #expect(result.text.hasSuffix("= Color(red: 0.25, green: 0.5, blue: 1)"))
    }

    @Test func aTransparentColorCarriesItsAlpha() {
        let result = written("@Param var tint: Color = .purple",
                             ("tint", .color(red: 0, green: 0, blue: 0, alpha: 0.4)))
        #expect(result.text.hasSuffix("= Color(red: 0, green: 0, blue: 0, alpha: 0.4)"))
    }

    @Test func theGeometryKindsWriteTheirFields() {
        #expect(written("@Param(x: 0...1080, y: 0...1080) var center = Vector2(540, 540)",
                        ("center", .vector(x: 300, y: 220.5)))
                    .text.hasSuffix("= Vector2(300, 220.5)"))
        #expect(written("@Param(x: -1...1, y: -1...1, z: 0...10) var eye = Vector3(0, 0, 5)",
                        ("eye", .vector3(x: 1, y: -0.5, z: 3)))
                    .text.hasSuffix("= Vector3(1, -0.5, 3)"))
        #expect(written("@Param(x: 0...9, y: 0...9, width: 1...9, height: 1...9) var r = Rectangle(x: 1, y: 1, width: 2, height: 2)",
                        ("r", .rectangle(x: 3, y: 4, width: 5, height: 6)))
                    .text.hasSuffix("= Rectangle(x: 3, y: 4, width: 5, height: 6)"))
        #expect(written("@Param(0...100) var margins = Insets.all(20)",
                        ("margins", .insets(top: 1, right: 2, bottom: 3, left: 4)))
                    .text.hasSuffix("= Insets(top: 1, right: 2, bottom: 3, left: 4)"))
    }

    @Test func textIsWrittenAsALiteralWithItsQuotesEscaped() {
        let result = written(#"@Param var caption = "hello""#, ("caption", .text(#"say "hi"\"#)))
        #expect(result.text.hasSuffix(#"= "say \"hi\"\\""#))
    }

    /// A palette holds colors alone; a ramp holds where each one sits and the
    /// space it blends through, so it writes the longer form.
    @Test func aStripWritesItsColors() {
        let palette = written("@Param(count: 1...6) var inks = Palette(.red, .white)",
                              ("inks", .colors(stops: [.init(position: 0, color: .black),
                                                       .init(position: 1, color: .white)],
                                               space: nil)))
        // The same number of colors keeps the form the author wrote the
        // palette in, here its colors given one after another.
        #expect(palette.text.hasSuffix("= Palette(Color(red: 0, green: 0, blue: 0), "
                                       + "Color(red: 1, green: 1, blue: 1))"))
        let fewer = written("@Param(count: 1...6) var inks = Palette(.red, .white)",
                            ("inks", .colors(stops: [.init(position: 0, color: .black)], space: nil)))
        #expect(fewer.text.hasSuffix("= Palette([Color(red: 0, green: 0, blue: 0)])"))

        let ramp = written("@Param var fade = Ramp([.black, .white])",
                           ("fade", .colors(stops: [.init(position: 0, color: .black),
                                                    .init(position: 0.5, color: .white)],
                                            space: "oklch")))
        #expect(ramp.text.hasSuffix("= Ramp(stops: [(position: 0, color: Color(red: 0, green: 0, blue: 0)), "
                                    + "(position: 0.5, color: Color(red: 1, green: 1, blue: 1))], in: .oklch)"))
    }

    /// A curve writes every point it holds, in order, as the pairs it is
    /// spelled with; a whole place or height needs no point, since the curve
    /// fixes the pairs' type.
    @Test func aCurveWritesEveryPoint() {
        let result = written("@Param var falloff = ResponseCurve([(0, 1), (1, 0)])",
                             ("falloff", .curve([Vector2(0, 1), Vector2(0.25, 0.875),
                                                 Vector2(0.6, 0.3), Vector2(1, 0)])))
        #expect(result.text.hasSuffix("= ResponseCurve([(0, 1), (0.25, 0.875), (0.6, 0.3), (1, 0)])"))
        #expect(result.written == ["falloff"])
        let named = written("@Param(count: 2...6) var response: ResponseCurve = .linear",
                            ("response", .curve([Vector2(0, 0), Vector2(0.5, 0.2), Vector2(1, 1)])))
        #expect(named.text.hasSuffix("= ResponseCurve([(0, 0), (0.5, 0.2), (1, 1)])"))
    }

    /// A list keeps its literal's kind: whole numbers stay whole while every
    /// value is whole, and a list written with a point keeps one on every
    /// value, since a list of whole literals beside a whole range reads as a
    /// list of `Int`.
    @Test func aListOfNumbersKeepsItsKind() {
        let fractions = written("@Param(0...1) var accents = [1, 0.2, 0.6, 0.2]",
                                ("accents", .numbers([1, 0.25, 0.5, 0])))
        #expect(fractions.text.hasSuffix("= [1.0, 0.25, 0.5, 0.0]"))
        let whole = written("@Param(0...12) var notes = [0, 3, 7, 10]",
                            ("notes", .numbers([0, 4, 7, 11])))
        #expect(whole.text.hasSuffix("= [0, 4, 7, 11]"))
        let grown = written("@Param(0.0...1) var gates = [1, 0, 1, 0]",
                            ("gates", .numbers([1, 0.5, 1, 0])))
        #expect(grown.text.hasSuffix("= [1.0, 0.5, 1.0, 0.0]"), "a fraction in a whole list lost its point")
        let built = written("@Param(0...1) var levels = Array(repeating: 0.5, count: 3)",
                            ("levels", .numbers([0.5, 0.75, 0.5])))
        #expect(built.text.hasSuffix("= [0.5, 0.75, 0.5]"))
    }

    // MARK: A type of your own

    /// A type of your own wraps one literal, `Opacity(0.5)`, and what its payload
    /// writes is the bare literal. Written over the whole call it would leave
    /// `= 0.75`, which compiles only for a type that takes a literal, so the
    /// wrapper stays and the literal inside it moves.
    @Test func aWrappedLiteralKeepsItsWrapper() {
        let number = written("@Param(constraints: .init(range: 0...1)) var veil = Opacity(0.5)",
                             ("veil", .number(0.75)))
        #expect(number.text.hasSuffix("= Opacity(0.75)"))
        #expect(number.written == ["veil"])
        let whole = written("@Param(40...240) var tempo = Tempo(120)", ("tempo", .number(96)))
        #expect(whole.text.hasSuffix("= Tempo(96)"))                    // whole stays whole
        let pointed = written("@Param(0...1) var glow = Opacity(1.0)", ("glow", .number(1)))
        #expect(pointed.text.hasSuffix("= Opacity(1.0)"))              // a point stays a point
        let text = written(#"@Param var caption = Caption("hello")"#, ("caption", .text("later")))
        #expect(text.text.hasSuffix(#"= Caption("later")"#))
        let flag = written("@Param var lit = Flag(true)", ("lit", .boolean(false)))
        #expect(flag.text.hasSuffix("= Flag(false)"))
        let spaced = written("@Param(0...1) var veil = Opacity( 0.5 )", ("veil", .number(0.25)))
        #expect(spaced.text.hasSuffix("= Opacity( 0.25 )"))
    }

    /// A call around more than one plain value has no one place for the tuned
    /// one, so the parameter is refused by name rather than rewritten into a
    /// line that drops what the author wrote beside it.
    @Test func aWrapperAroundMoreThanOneValueIsRefused() {
        let result = written("@Param(40...240) var tempo = Tempo(120, beatsPerBar: 3)",
                             ("tempo", .number(96)))
        #expect(result.written.isEmpty)
        #expect(result.refused == [.init(name: "tempo", reason: .wrapped("Tempo(120, beatsPerBar: 3)"))])
        #expect(ParamWrite.sentence(for: result.refused[0], in: "Sketch.swift")
                    == "tempo is set to Tempo(120, beatsPerBar: 3), and the value has no one place to go inside it.")
    }

    /// The kinds that write a whole call of their own are not wrapped literals:
    /// a color or a vector default is replaced as it always was (the vector's
    /// call default is `theGeometryKindsWriteTheirFields`).
    @Test func aKindThatWritesItsOwnCallIsUntouchedByTheRule() {
        #expect(written("@Param var tint = Color(red: 1, green: 0, blue: 0)",
                        ("tint", .color(red: 0, green: 0, blue: 1, alpha: 1)))
                    .text.hasSuffix("= Color(red: 0, green: 0, blue: 1)"))
    }

    // MARK: What it refuses, and says

    /// The destination is a value written down. A default the sketch works out
    /// has nothing to replace, and the refusal names what stands there.
    @Test func aComputedDefaultIsRefusedByName() {
        let result = written("@Param(0...900) var radius = side / 3", ("radius", .number(80)))
        #expect(result.written.isEmpty)
        #expect(result.refused == [.init(name: "radius", reason: .computed("side / 3"))])
        #expect(result.text == "@Param(0...900) var radius = side / 3")
        #expect(ParamWrite.sentence(for: result.refused[0], in: "Sketch.swift")
                    .contains("side / 3"))
    }

    /// A sum standing on its own is arithmetic the author meant, even when
    /// every part of it is a number, so it is left alone too.
    @Test func aDefaultWorkedOutFromNumbersIsRefused() {
        let result = written("@Param(0...600) var half = 600.0 / 2", ("half", .number(80)))
        #expect(result.refused == [.init(name: "half", reason: .computed("600.0 / 2"))])
    }

    /// A negative number is a value, not arithmetic, and an operator inside a
    /// call belongs to that call's own argument.
    @Test func aNegativeValueIsStillWrittenDown() {
        #expect(written("@Param(-9...9) var drift = -1.5", ("drift", .number(2))).written == ["drift"])
        #expect(written("@Param(0...100) var margins = Insets.all(20 / 2)",
                        ("margins", .insets(top: 1, right: 1, bottom: 1, left: 1)))
                    .written == ["margins"])
    }

    @Test func aDefaultNamingAnotherPropertyIsRefused() {
        let result = written("@Param(0...9) var radius = defaultRadius", ("radius", .number(4)))
        #expect(result.refused == [.init(name: "radius", reason: .computed("defaultRadius"))])
    }

    /// A type reaching for one of its own values is written down, even though
    /// it carries names: `Insets.all(20)` and `.purple` are values, `side` is not.
    /// The written side is pinned where the text it writes is read back
    /// (`theGeometryKindsWriteTheirFields` writes over `Insets.all(20)`, and
    /// `aKindThatWritesItsOwnCallIsUntouchedByTheRule` over a `Color` call);
    /// what stays here is the other side, a name inside the call.
    @Test func aTypeReachingForItsOwnValueIsWrittenDown() {
        #expect(written("@Param var tint: Color = Color(red: r, green: 0, blue: 0)",
                        ("tint", .color(red: 0, green: 1, blue: 0, alpha: 1)))
                    .refused.count == 1)
    }

    @Test func aParameterDeclaredSomewhereElseIsSaidOutLoud() {
        let result = written("@Param(0...5) var here = 1.0", ("elsewhere", .number(2)))
        #expect(result.refused == [.init(name: "elsewhere", reason: .notDeclared)])
        #expect(ParamWrite.sentence(for: result.refused[0], in: "Sketch.swift")
                == "Sketch.swift does not declare elsewhere.")
    }

    /// Two sketches in one file may carry the same parameter name, and there is no
    /// way to tell which one is running, so neither is written.
    @Test func twoParametersOfOneNameAreRefused() {
        let source = "@Param(0...5) var radius = 1.0\n@Param(0...5) var radius = 2.0"
        let result = written(source, ("radius", .number(3)))
        #expect(result.refused == [.init(name: "radius", reason: .ambiguous)])
        #expect(result.text == source)
    }

    /// A property that only looks like a parameter is not one, and a `var` inside a
    /// string or a comment is not a declaration at all.
    @Test func onlyRealParamsAreFound() {
        #expect(written("var radius = 1.0", ("radius", .number(2))).refused
                    == [.init(name: "radius", reason: .notDeclared)])
        #expect(written("// @Param var radius = 1.0", ("radius", .number(2))).refused
                    == [.init(name: "radius", reason: .notDeclared)])
        #expect(written(#"let code = "@Param var radius = 1.0""#, ("radius", .number(2))).refused
                    == [.init(name: "radius", reason: .notDeclared)])
    }

    /// A set that is half writable still lands, and the sentence names the one
    /// that did not.
    @Test func aHalfWritableSetStillLands() {
        let source = "@Param(0...9) var a = 1.0\n@Param(0...9) var b = side / 2"
        let result = written(source, ("a", .number(3)), ("b", .number(4)))
        #expect(result.written == ["a"])
        #expect(result.text.contains("var a = 3.0"))
        #expect(result.text.contains("var b = side / 2"))
        let summary = ParamWrite.summary(of: result, in: "Sketch.swift")
        #expect(summary.contains("Saved 1 value into Sketch.swift."))
        #expect(summary.contains("side / 2"))
    }

    // MARK: Shapes a declaration can take

    /// The attribute, its own parentheses, the modifiers, and the value may sit
    /// on lines of their own.
    @Test func aDeclarationSpreadOverLinesIsFound() {
        let source = """
        @Param(x: 0...1080,
               y: 0...1080,
               style: .pad)
        public var center = Vector2(540, 540)
        """
        let result = written(source, ("center", .vector(x: 10, y: 20)))
        #expect(result.text.hasSuffix("public var center = Vector2(10, 20)"))
    }

    /// A value that opens a bracket carries the line breaks inside it, so the
    /// whole thing is replaced rather than its first line.
    @Test func aValueThatSpansLinesIsReplacedWhole() {
        let source = """
        @Param(count: 1...6) var inks = Palette([
            .red,
            .blue,
        ])
        let after = 1
        """
        let result = written(source, ("inks", .colors(stops: [.init(position: 0, color: .black)],
                                                      space: nil)))
        #expect(result.text == """
        @Param(count: 1...6) var inks = Palette([Color(red: 0, green: 0, blue: 0)])
        let after = 1
        """)
    }

    /// A trailing comment is not part of the value, so it stays where the
    /// author put it.
    @Test func aTrailingCommentIsLeftAlone() {
        let result = written("@Param(0...9) var a = 1.0  // why this number",
                             ("a", .number(2)))
        #expect(result.text == "@Param(0...9) var a = 2.0  // why this number")
    }

    /// A `@Param` that carries no value cannot be written into, and a computed
    /// property is not a parameter at all.
    @Test func aDeclarationWithNoValueIsRefused() {
        #expect(written("@Param(0...9) var a: Double { 5 }", ("a", .number(2))).refused
                    == [.init(name: "a", reason: .noDefault)])
    }

    // MARK: Text a person writes that a scanner of bytes can misread

    /// A range whose upper end is negative needs room around its dots: Swift
    /// reads `...-` as one operator, and the line stops compiling.
    @Test func aRangeEndingBelowZeroKeepsItsDotsApart() {
        let result = written("@Param(in: -10...10) var band = 1.0...2.0", ("band", .range(lower: -5, upper: -2)))
        #expect(result.text == "@Param(in: -10...10) var band = -5.0 ... -2.0")
        let mixed = written("@Param(in: -10...10) var band = 1.0...2.0", ("band", .range(lower: -5, upper: 2)))
        #expect(mixed.text == "@Param(in: -10...10) var band = -5.0...2.0")
    }

    /// What the save wrote it reads again: a negative range is a value, not a
    /// subtraction.
    @Test func aNegativeRangeIsReadAgain() {
        let result = written("@Param(in: -10...10) var band = -6.0 ... -2.0", ("band", .range(lower: -7, upper: -3)))
        #expect(result.text == "@Param(in: -10...10) var band = -7.0 ... -3.0")
        #expect(result.refused.isEmpty)
    }

    /// A value that turns negative right after an `=` with no space would join
    /// it (`=-` is an operator Swift goes looking for), so it takes brackets.
    @Test func aNegativeValueHardAgainstItsEqualsTakesBrackets() {
        #expect(written("@Param(-10...10) var x=3.0", ("x", .number(-1.5))).text
                    == "@Param(-10...10) var x=(-1.5)")
        #expect(written("@Param(in: -10...10) var b=1.0...2.0", ("b", .range(lower: -5, upper: 2))).text
                    == "@Param(in: -10...10) var b=(-5.0...2.0)")
        #expect(written("@Param(-10...10) var x = 3.0", ("x", .number(-1.5))).text
                    == "@Param(-10...10) var x = -1.5")
    }

    /// An exponent's minus is part of the number, and a number written with an
    /// exponent is a `Double`, so a whole value keeps its point.
    @Test func aNumberWrittenWithAnExponentIsANumber() {
        #expect(written("@Param(0...0.01) var eps = 1e-3", ("eps", .number(0.002))).text
                    == "@Param(0...0.01) var eps = 0.002")
        #expect(written("@Param(0...40) var a = 1e1", ("a", .number(12))).text
                    == "@Param(0...40) var a = 12.0")
        #expect(written("@Param(0...10) var n = +3", ("n", .number(4))).text
                    == "@Param(0...10) var n = 4")
    }

    /// A value that goes on past its first line is one value: the whole of it
    /// is replaced, never its first line with the rest left to apply again.
    @Test func aValueContinuedOnTheNextLineIsReplacedWhole() {
        let tint = written("@Param var tint = Color.red\n        .withAlpha(0.5)\n    var other = 1",
                           ("tint", .color(red: 0, green: 1, blue: 0, alpha: 0.5)))
        #expect(tint.text == "@Param var tint = Color(red: 0, green: 1, blue: 0, alpha: 0.5)\n    var other = 1")
        let inks = written("@Param var inks = Palette([.red, .blue])\n        .simulated(.deuteranopia)\n    var other = 1",
                           ("inks", .colors(stops: [.init(position: 0, color: .black),
                                                    .init(position: 1, color: .white)], space: nil)))
        #expect(inks.text == "@Param var inks = Palette([Color(red: 0, green: 0, blue: 0), "
                    + "Color(red: 1, green: 1, blue: 1)])\n    var other = 1")
    }

    /// Arithmetic that goes on past a comment or a line break is still
    /// arithmetic: replacing the number before it would save half the value.
    @Test func aSumThatGoesOnPastACommentOrALineIsRefused() {
        for source in ["@Param(0...100) var a = 20.0 /* diameter */ / 2",
                       "@Param(0...100) var a = 20.0\n    / 2",
                       "@Param(0...100) var a = 20.0 // diameter\n    / 2"] {
            let result = written(source, ("a", .number(16)))
            #expect(result.text == source)
            #expect(result.written.isEmpty)
        }
    }

    /// The comment after a value still ends it when nothing goes on after it.
    @Test func aCommentBeforeTheNextDeclarationEndsTheValue() {
        let source = "@Param(0...9) var a = 1.0 // first\n    // about b\n    @Param(0...9) var b = 2.0"
        let result = written(source, ("a", .number(3)), ("b", .number(4)))
        #expect(result.text == "@Param(0...9) var a = 3.0 // first\n    // about b\n    @Param(0...9) var b = 4.0")
    }

    /// A declaration with no value of its own never takes the next statement's.
    @Test func aValueAfterASemicolonBelongsToSomethingElse() {
        let source = "@Param var a: Bool; var neighbor = false"
        let result = written(source, ("a", .boolean(true)))
        #expect(result.text == source)
        #expect(result.written.isEmpty)
        let two = "@Param var a: Bool; @Param var b = false; var c = 1"
        let both = written(two, ("a", .boolean(true)), ("b", .boolean(true)))
        #expect(both.text == "@Param var a: Bool; @Param var b = true; var c = 1")
        #expect(both.written == ["b"])
    }

    /// Every spelling a declaration can take is read, so the parameter is found
    /// where it stands and another of its name can never be taken for it.
    @Test func modifiersAndAttributesAreReadPast() {
        for (source, expected) in [
            ("@Param(0...1) private(set) var x = 0.5", "@Param(0...1) private(set) var x = 0.25"),
            ("@Param(0...1) nonisolated(unsafe) var x = 0.5", "@Param(0...1) nonisolated(unsafe) var x = 0.25"),
            ("@Param(0...1) @Saved var x = 0.5", "@Param(0...1) @Saved var x = 0.25"),
            ("@Param(0...1) @available(macOS 26, *) public var x = 0.5",
             "@Param(0...1) @available(macOS 26, *) public var x = 0.25"),
            ("@Ollin.Param(0...1) var x = 0.5", "@Ollin.Param(0...1) var x = 0.25"),
        ] {
            let result = written(source, ("x", .number(0.25)))
            #expect(result.text == expected)
            #expect(result.written == ["x"])
        }
        let ticked = written("@Param(0...1) var `repeat` = 0.5", ("repeat", .number(0.25)))
        #expect(ticked.text == "@Param(0...1) var `repeat` = 0.25")
    }

    /// With every spelling read, a second declaration of the name (in a helper
    /// type, or in a branch the compiler skips) is seen as the second it is.
    @Test func aSecondDeclarationIsSeenHoweverTheFirstIsSpelled() {
        for source in ["struct Demo { @Param var a = false }\n@Param private(set) var a = false",
                       "#if false\n@Param var a = false\n#endif\n@Param @MainActor var a = false"] {
            let result = written(source, ("a", .boolean(true)))
            #expect(result.text == source)
            #expect(result.refused.map(\.reason) == [.ambiguous])
        }
    }

    /// One name asked for twice (a parent and a child each keep a private
    /// `same`) has no one value to write, and never becomes two edits of one place.
    @Test func aNameGivenTwiceIsRefused() {
        let source = "@Param var a = false; @Param var b = true; var c = 4"
        let result = written(source, ("a", .boolean(true)), ("a", .boolean(true)))
        #expect(result.text == source)
        #expect(result.refused.map(\.reason) == [.ambiguous])
    }

    /// A member keeps the whole path its author wrote to reach it.
    @Test func aNestedTypeKeepsItsWholePath() {
        #expect(written("@Param var style = Sketch.Style.dots", ("style", .option("rings"))).text
                    == "@Param var style = Sketch.Style.rings")
        #expect(written("@Param var style = MyKit.Look.Style.dots", ("style", .option("rings"))).text
                    == "@Param var style = MyKit.Look.Style.rings")
        #expect(written("@Param var length: NoteLength = .half.dotted", ("length", .option("quarter"))).text
                    == "@Param var length: NoteLength = .quarter")
    }

    /// A list whose length holds is changed number by number, so its line
    /// breaks and its notes stay, and a period in a note decides nothing.
    @Test func aListKeepsItsLayoutAndItsNotes() {
        let whole = written("@Param(0...10) var a: [Int] = [1, // first.\n 2]", ("a", .numbers([2, 3])))
        #expect(whole.text == "@Param(0...10) var a: [Int] = [2, // first.\n 3]")
        let tall = written("@Param(0...1) var a: [Double] = [\n    0.2, // first\n    1.0,\n]",
                           ("a", .numbers([0.5, 1])))
        #expect(tall.text == "@Param(0...1) var a: [Double] = [\n    0.5, // first\n    1.0,\n]")
        let longer = written("@Param(0...9) var a = [1, 2]", ("a", .numbers([1, 2, 3])))
        #expect(longer.text == "@Param(0...9) var a = [1, 2, 3]")
    }

    /// A palette and a curve keep theirs the same way.
    @Test func aPaletteAndACurveKeepTheirLayout() {
        let inks = written("@Param var inks = Palette([\n    .red, // warm\n    .blue\n])",
                           ("inks", .colors(stops: [.init(position: 0, color: .black),
                                                    .init(position: 1, color: .white)], space: nil)))
        #expect(inks.text == "@Param var inks = Palette([\n    Color(red: 0, green: 0, blue: 0), // warm\n"
                    + "    Color(red: 1, green: 1, blue: 1)\n])")
        let curve = written("@Param var falloff = ResponseCurve([(0, 1), // start\n    (1, 0)])",
                            ("falloff", .curve([Vector2(0, 0.5), Vector2(1, 0.25)])))
        #expect(curve.text == "@Param var falloff = ResponseCurve([(0, 0.5), // start\n    (1, 0.25)])")
    }

    /// `.init(…)` is a call like any other: one literal inside it moves, and
    /// more than one value has no one place for the number.
    @Test func anInitCallIsAWrapperToo() {
        #expect(written("@Param(0...1) var opacity: Opacity = .init(0.5)", ("opacity", .number(0.75))).text
                    == "@Param(0...1) var opacity: Opacity = .init(0.75)")
        let tempo = "@Param(0...200) var beat: Tempo = .init(120, beatsPerBar: 3)"
        let result = written(tempo, ("beat", .number(96)))
        #expect(result.text == tempo)
        #expect(result.written.isEmpty)
    }

    /// A type of your own that maps onto a color well or a pair of fields is
    /// written as itself or not at all: the framework's own call over it would
    /// change the property's type.
    @Test func aTypeOfYourOwnIsNeverOverwrittenByAnother() {
        for (source, value) in [
            ("@Param var tint = Tint(.red)", ParamStored.color(red: 0, green: 1, blue: 0, alpha: 1)),
            ("@Param var tint: Tint = .red", ParamStored.color(red: 0, green: 1, blue: 0, alpha: 1)),
            ("@Param var anchor = Anchor(x: 1, y: 2)", ParamStored.vector(x: 3, y: 4)),
        ] {
            let name = source.contains("tint") ? "tint" : "anchor"
            let result = written(source, (name, value))
            #expect(result.text == source)
            #expect(result.written.isEmpty)
        }
        #expect(written("@Param var tint: Color = .red", ("tint", .color(red: 0, green: 1, blue: 0, alpha: 1))).text
                    == "@Param var tint: Color = Color(red: 0, green: 1, blue: 0)")
    }

    /// Text is escaped scalar by scalar: Swift counts a carriage return and a
    /// line feed as one character, and a quote under an accent as one too.
    @Test func textIsEscapedScalarByScalar() {
        #expect(written("@Param var a = \"a\"", ("a", .text("b\r\nc"))).text == "@Param var a = \"b\\r\\nc\"")
        #expect(written("@Param var a = \"a\"", ("a", .text("a\"\u{0301}b"))).text
                    == "@Param var a = \"a\\\"\u{0301}b\"")
        #expect(written("@Param var a = \"a\"", ("a", .text("x\u{0}y\u{1B}z"))).text
                    == "@Param var a = \"x\\0y\\u{1B}z\"")
    }

    /// A raw string ends at its own pounds, whatever quotes it holds, and a
    /// declaration quoted inside one is not a declaration.
    @Test func aRawStringEndsAtItsPounds() {
        #expect(written("@Param var a = #\"an \" ; b\"#", ("a", .text("c"))).text == "@Param var a = \"c\"")
        let quoted = "let demo = #\"a \" @Param var a = false; \"#\n@Param var a = true"
        #expect(written(quoted, ("a", .boolean(false))).text
                    == "let demo = #\"a \" @Param var a = false; \"#\n@Param var a = false")
    }

    /// Observers after a value are not the value.
    @Test func observersAfterAValueStay() {
        let result = written("@Param(0...9) var n = 3 {\n        didSet { rebuild() }\n    }", ("n", .number(4)))
        #expect(result.text == "@Param(0...9) var n = 4 {\n        didSet { rebuild() }\n    }")
        let next = written("@Param(0...1) var x =\n        0.5", ("x", .number(0.25)))
        #expect(next.text == "@Param(0...1) var x =\n        0.25")
    }

    /// A value of another kind than the one standing there is not written: the
    /// text has changed since the sketch that holds the value was built.
    @Test func aValueOfAnotherKindIsNotWritten() {
        for (source, value) in [("@Param var a = true", ParamStored.number(9)),
                                ("@Param(0...9) var a = 3", ParamStored.boolean(true)),
                                ("@Param var a = \"hello\"", ParamStored.number(2)),
                                ("@Param(0...9) var a = 3", ParamStored.text("hello"))] {
            let result = written(source, ("a", value))
            #expect(result.text == source)
            #expect(result.written.isEmpty)
        }
    }

    /// A number too large for an `Int`, or not a number at all, never stops
    /// the process.
    @Test func aNumberPastAnIntNeverTraps() {
        #expect(written("@Param(0...Int.max) var n = 0", ("n", .number(Double(Int.max)))).text
                    == "@Param(0...Int.max) var n = 9223372036854775807")
        let source = "@Param(0...1) var a = 1.0"
        for value in [Double.nan, .infinity, -.infinity] {
            let result = written(source, ("a", .number(value)))
            #expect(result.text == source)
            #expect(result.written.isEmpty)
        }
        let whole = "@Param(0...1e21) var a = 1"
        #expect(written(whole, ("a", .number(.infinity))).text == whole)
    }

    /// Every parameter left as it was is named, each with its reason.
    @Test func everyRefusalIsSaid() {
        let source = "@Param var a = side / 3\n@Param var b = other\n@Param(0...9) var c = 1.0"
        let result = written(source, ("a", .number(1)), ("b", .number(2)), ("c", .number(3)))
        let summary = ParamWrite.summary(of: result, in: "Sketch.swift")
        #expect(summary.contains("side / 3"))
        #expect(summary.contains("b is set to other"))
    }

    // MARK: What the sketch knows that the text does not say

    private func written(_ source: String, _ value: ParamWrite.Value) -> ParamWrite.Result {
        ParamWrite.writing(source, values: [value])
    }

    /// A choice is written as the member that holds it, which is not always its
    /// name: a dotted quarter is `quarter.dotted`, and Letter is `usLetter`.
    @Test func aChoiceIsWrittenAsTheMemberThatHoldsIt() {
        let dotted = ParamWrite.Value(name: "length", stored: .option("dottedQuarter"),
                                      member: .path("quarter.dotted"))
        #expect(written("@Param var length: NoteLength = .eighth", dotted).text
                    == "@Param var length: NoteLength = .quarter.dotted")
        #expect(written("@Param var length = NoteLength.eighth", dotted).text
                    == "@Param var length = NoteLength.quarter.dotted")
        let letter = ParamWrite.Value(name: "sheet", stored: .option("letter"), member: .path("usLetter"))
        #expect(written("@Param var sheet: PaperSize = .a4", letter).text == "@Param var sheet: PaperSize = .usLetter")
    }

    /// A value its menu does not hold reads as the menu's first entry, and that
    /// entry is not what the sketch holds: nothing is written.
    @Test func aChoiceOffItsMenuIsRefused() {
        let source = "@Param var curve: Easing = .easeInCubic"
        let result = written(source, ParamWrite.Value(name: "curve", stored: .option("linear"), member: .unnamed))
        #expect(result.text == source)
        #expect(result.refused.map(\.name) == ["curve"])
        #expect(ParamWrite.sentence(for: result.refused[0], in: "Sketch.swift")
                == "curve is set to a choice with no name in code, which has no name to write down.")
    }

    /// The built-in menus say how their own choices are written, and an enum
    /// that describes itself in its own words has no name in code.
    @Test @MainActor func theBuiltInMenusSayHowTheirChoicesAreWritten() {
        func member<Value: ParamValue>(_ param: Param<Value>) -> ParamChoiceMember? {
            (param as any ParamSourceSpelling).choiceMember
        }
        #expect(member(Param(wrappedValue: NoteLength.quarter.dotted)) == .path("quarter.dotted"))
        #expect(member(Param(wrappedValue: NoteLength.eighth.triplet)) == .path("eighth.triplet"))
        #expect(member(Param(wrappedValue: PaperSize.usLetter)) == .path("usLetter"))
        #expect(member(Param(wrappedValue: PaperSize.a4)) == .path("a4"))
        #expect(member(Param(wrappedValue: Easing.easeInCubic)) == .path("easeInCubic"))
        #expect(member(Param(wrappedValue: Easing { $0 * $0 })) == .unnamed)
        #expect(member(Param(wrappedValue: BlendMode.normal)) == nil)
        #expect(member(Param(wrappedValue: Described.loud)) == .unnamed)
        #expect(member(Param(wrappedValue: 3.0, 0...9)) == nil)
        // Every name a roster spells for itself is one the roster holds.
        for name in NoteLength.paramChoiceMembers.keys { #expect(NoteLength.paramChoices.contains { $0.name == name }) }
        for name in PaperSize.paramChoiceMembers.keys { #expect(PaperSize.paramChoices.contains { $0.name == name }) }
    }

    /// A call that does not hold the literal it is given has no known spelling
    /// for the value; one that does keeps its wrapper.
    @Test func aCallThatDoesNotHoldItsLiteralIsRefused() {
        let source = "@Param(0...100) var mix = Percent(50)"
        let result = written(source, ParamWrite.Value(name: "mix", stored: .number(0.75), declared: .number(0.5)))
        #expect(result.text == source)
        #expect(result.refused == [.init(name: "mix", reason: .converted("Percent(50)"))])
        let held = written("@Param(0...1) var veil = Opacity(0.5)",
                           ParamWrite.Value(name: "veil", stored: .number(0.75), declared: .number(0.5)))
        #expect(held.text == "@Param(0...1) var veil = Opacity(0.75)")
        let said = written("@Param var title = Caption(\"hello\")",
                           ParamWrite.Value(name: "title", stored: .text("bye"), declared: .text("hello")))
        #expect(said.text == "@Param var title = Caption(\"bye\")")
    }

    /// The property's own type is what tells a color kept in a namespace from
    /// a type of the author's own, where the text reads the same.
    @Test func thePropertysTypeDecidesWhatIsAnOwnType() {
        let green = ParamStored.color(red: 0, green: 1, blue: 0, alpha: 1)
        let named = written("@Param var tint = Brand.primary",
                            ParamWrite.Value(name: "tint", stored: green, typeName: "Color"))
        #expect(named.text == "@Param var tint = Color(red: 0, green: 1, blue: 0)")
        let own = "@Param var tint = Brand.primary"
        let refused = written(own, ParamWrite.Value(name: "tint", stored: green, typeName: "Tint"))
        #expect(refused.text == own)
        #expect(refused.refused == [.init(name: "tint", reason: .ownType("Brand.primary"))])
        // An `Int` is whole however its default is spelled.
        let whole = written("@Param(0...9) var n: Int = .zero",
                            ParamWrite.Value(name: "n", stored: .number(4), typeName: "Int"))
        #expect(whole.text == "@Param(0...9) var n: Int = 4")
        let list = written("@Param(0...9) var a = Array(repeating: 1, count: 2)",
                           ParamWrite.Value(name: "a", stored: .numbers([2, 3]), typeName: "Array<Int>"))
        #expect(list.text == "@Param(0...9) var a = [2, 3]")
    }

    /// What each refusal says is true of what stands there.
    @Test func eachRefusalSaysWhatIsThere() {
        func said(_ source: String, _ value: (name: String, stored: ParamStored)) -> String {
            let result = written(source, value)
            return result.refused.first.map { ParamWrite.sentence(for: $0, in: "Sketch.swift") } ?? "written"
        }
        #expect(said("@Param(0...9) let broken = 1.0\n@Param(0...9) var ok = 1.0", ("ok", .number(2)))
                    == "Sketch.swift:1 has an @Param this could not read, so nothing was written. "
                    + "Write it as @Param(…) var name = value.")
        #expect(said("@Param var a = true", ("a", .number(9)))
                    == "a is set to true in Sketch.swift, which is not the kind of value the sketch holds for it. "
                    + "The text has changed since the sketch was built.")
        #expect(said("@Param var tint = Tint(.red)", ("tint", .color(red: 0, green: 1, blue: 0, alpha: 1)))
                    == "tint is set to Tint(.red), a type of your own, and the value has no way to be written as one.")
        #expect(said("@Param(0...1) var a = 1.0", ("a", .number(.nan)))
                    == "a holds a value that is not a number, so there is nothing to write.")
        #expect(said("@Param var a: Bool; var b = false", ("a", .boolean(true)))
                    == "a has no value written after its name, so there is nothing to replace.")
        #expect(said("@Param(0...100) var a = 20.0 /* diameter */\n    / 2", ("a", .number(16)))
                    == "a is set to 20.0 / 2, so there is no value to replace.")
    }

    // MARK: Where one rule meets another

    /// A comment is a comment inside an interpolation too: a bracket in one
    /// opens nothing, and the declarations after it are where they are.
    @Test func aCommentInsideAnInterpolationOpensNothing() {
        let source = """
            final class Show: Sketch {
                @Param var caption = "\\(1 /* ( */)"
                @Param var lit = true
                override func draw() { background(.white) }
            }
            """
        let lit = written(source, ("lit", .boolean(false)))
        #expect(lit.text == source.replacingOccurrences(of: "var lit = true", with: "var lit = false"))
        // Text with a value worked into it is worked out, not written down.
        let caption = written(source, ("caption", .text("new")))
        #expect(caption.text == source)
        #expect(caption.written.isEmpty)
        let framed = "@Param var title = \"Frame \\(Config.start)\""
        #expect(written(framed, ("title", .text("Frame 9"))).text == framed)
    }

    /// A string or a bracket left open leaves no telling where anything ends,
    /// so nothing in the file is written, and the sentence names the line.
    @Test func aFileWithSomethingLeftOpenIsNotWritten() {
        for (source, line) in [
            ("@Param var lit = true\n@Param var caption = \"\"\"\n    hello\nfunc draw() {}", 2),
            ("@Param var lit = true\nfunc draw() {\n    drawCircle(1, 2, 3\n}", 3),
            ("@Param var lit = true\nlet a = [1, 2\n/* never closed", 3),
            ("@Param var lit = true\nlet a = [1, 2\nlet b = 3", 2),
            ("@Param var lit = true\n}\n", 2),
        ] {
            let result = written(source, ("lit", .boolean(false)))
            #expect(result.text == source)
            #expect(result.refused == [.init(name: "lit", reason: .unfinished(line: line))], "\(source)")
        }
        let said = ParamWrite.sentence(for: .init(name: "lit", reason: .unfinished(line: 2)), in: "the code")
        #expect(said == "the code:2 has a string, a comment, or a bracket with no match, "
                + "so there is no telling where anything ends and nothing was written.")
    }

    /// A value in a list is the whole of what stands between its commas: a
    /// note in the middle of one does not end it.
    @Test func anItemWithANoteInItsMiddleIsOneItem() {
        let bars = written("@Param(0...10) var bars: [Double] = [2.0 /* base */ + 1, 4.0]",
                           ("bars", .numbers([6, 4])))
        #expect(bars.text == "@Param(0...10) var bars: [Double] = [6.0, 4.0]")
        let band = written("@Param(in: 0...10) var band = 1.0 /* low */ ... 5.0",
                           ("band", .range(lower: 2, upper: 6)))
        #expect(band.text == "@Param(in: 0...10) var band = 2.0...6.0")
        // A note does not cut a value in two either: what runs a block of
        // code after it is still part of it, and the whole is worked out.
        let mapped = "@Param var tint = [Color.red].map /* adjust */ { $0.withAlpha(0.5) }[0]\nvar other = 1"
        let tint = written(mapped, ("tint", .color(red: 0, green: 1, blue: 0, alpha: 1)))
        #expect(tint.text == mapped)
        #expect(tint.refused.map(\.reason)
                    == [.computed("[Color.red].map { $0.withAlpha(0.5) }[0]")])
    }

    /// A list of whole numbers is one by its type, however an item is spelled.
    @Test func aListOfIntsStaysOne() {
        let result = written("@Param(0...10) var counts: [Int] = [Int.zero, 3]",
                             ParamWrite.Value(name: "counts", stored: .numbers([2, 3]), typeName: "Array<Int>"))
        #expect(result.text == "@Param(0...10) var counts: [Int] = [2, 3]")
    }

    /// Items are changed in place only where the item's form is the one this
    /// writes: pairs of numbers for a curve, values with no label for a
    /// palette. Anything else is written again whole, in the form that compiles.
    @Test func itemsOfAnotherFormAreWrittenAgainWhole() {
        let curve = written("@Param var falloff = ResponseCurve(points: [(Vector2(0, 0)), (Vector2(1, 1))])",
                            ("falloff", .curve([Vector2(0, 1), Vector2(1, 0)])))
        #expect(curve.text == "@Param var falloff = ResponseCurve([(0, 1), (1, 0)])")
        let named = written("@Param var inks = Palette(named: \"sunset\")",
                            ("inks", .colors(stops: [.init(position: 0, color: .black)], space: nil)))
        #expect(named.text == "@Param var inks = Palette([Color(red: 0, green: 0, blue: 0)])")
        // The shorter spellings of the same call keep their layout too.
        let two = ParamStored.colors(stops: [.init(position: 0, color: .black), .init(position: 1, color: .white)],
                                     space: nil)
        let dotted = written("@Param var inks: Palette = .init([.red, // warm\n    .blue])", ("inks", two))
        #expect(dotted.text == "@Param var inks: Palette = .init([Color(red: 0, green: 0, blue: 0), // warm\n"
                    + "    Color(red: 1, green: 1, blue: 1)])")
        let qualified = written("@Param var inks = Ollin.Palette([.red, // warm\n    .blue])", ("inks", two))
        #expect(qualified.text == "@Param var inks = Ollin.Palette([Color(red: 0, green: 0, blue: 0), // warm\n"
                    + "    Color(red: 1, green: 1, blue: 1)])")
    }

    /// The text is asked as well as the sketch: a declaration retyped since
    /// the sketch was built is another kind of thing, whatever the sketch holds.
    @Test func aDeclarationRetypedSinceTheSketchWasBuiltIsLeftAlone() {
        let green = ParamStored.color(red: 0, green: 1, blue: 0, alpha: 1)
        for source in ["@Param var ink: Bool = true", "@Param var ink = true", "@Param(0...9) var ink = 3.5",
                       "@Param var ink = \"red\"", "@Param var ink: Bool = .random()"] {
            let result = written(source, ParamWrite.Value(name: "ink", stored: green, typeName: "Color"))
            #expect(result.text == source)
            #expect(result.refused.map(\.reason) == [.otherKind(String(source.split(separator: "= ")[1]))])
        }
    }

    /// One equal number does not say a call holds what it is given: at zero a
    /// call that halves and one that keeps look the same. The standard
    /// conversions are known to keep, whatever a range then does to the value.
    @Test func zeroSaysNothingAboutACall() {
        let share = "@Param(0...1) var share = Share(0)"
        let refused = written(share, ParamWrite.Value(name: "share", stored: .number(0.75), declared: .number(0)))
        #expect(refused.text == share)
        #expect(refused.refused == [.init(name: "share", reason: .converted("Share(0)"))])
        #expect(written("@Param(0...1) var gain = Double(0)",
                        ParamWrite.Value(name: "gain", stored: .number(0.75), declared: .number(0))).text
                    == "@Param(0...1) var gain = Double(0.75)")
        // A default the range clamps is still held by a plain conversion.
        #expect(written("@Param(0...1) var gain = Double(3)",
                        ParamWrite.Value(name: "gain", stored: .number(0.5), declared: .number(1))).text
                    == "@Param(0...1) var gain = Double(0.5)")
        #expect(written("@Param(0...0.01) var eps = Double(1e-3)",
                        ParamWrite.Value(name: "eps", stored: .number(0.002), declared: .number(0.001))).text
                    == "@Param(0...0.01) var eps = Double(0.002)")
    }

    /// Brackets around a value are spacing: what stands inside them is what
    /// is read, and they stay where they were.
    @Test func bracketsAroundAValueAreReadThrough() {
        let tempo = "@Param(0...200) var beat: Tempo = (Tempo(120, beatsPerBar: 3))"
        let beat = written(tempo, ("beat", .number(96)))
        #expect(beat.text == tempo)
        #expect(beat.refused == [.init(name: "beat", reason: .wrapped("Tempo(120, beatsPerBar: 3)"))])
        let half = "@Param(0...600) var half = (600.0 / 2)"
        let sum = written(half, ("half", .number(80)))
        #expect(sum.text == half)
        #expect(sum.refused == [.init(name: "half", reason: .computed("600.0 / 2"))])
        #expect(written("@Param var on = (true)", ("on", .boolean(false))).text == "@Param var on = (false)")
        #expect(written("@Param(0...9) var n = ((3))", ("n", .number(4))).text == "@Param(0...9) var n = ((4))")
    }

    /// A value held in a namespace of the author's own is named there, not
    /// written there: another member of the type is not a member of the namespace.
    @Test func aChoiceKeptInANamespaceIsRefused() {
        let source = "@Param var blend = House.ink"
        let result = written(source, ParamWrite.Value(name: "blend", stored: .option("multiply"),
                                                      typeName: "BlendMode"))
        #expect(result.text == source)
        #expect(result.refused == [.init(name: "blend", reason: .computed("House.ink"))])
        #expect(written("@Param var style = Sketch.Style.dots",
                        ParamWrite.Value(name: "style", stored: .option("rings"), typeName: "Style")).text
                    == "@Param var style = Sketch.Style.rings")
    }

    /// The attribute spelled with its type is read like any other.
    @Test func theAttributeWithItsTypeSpelledOutIsRead() {
        #expect(written("@Param<Double>(0...1) var x = 0.1", ("x", .number(0.5))).text
                    == "@Param<Double>(0...1) var x = 0.5")
    }

    // MARK: Uncertainty stops the write

    /// Left open is left open, however the open thing happens to end: a string
    /// whose last byte is an escaped quote, a comment whose inner note closed.
    @Test func whatIsLeftOpenIsSeenHoweverItEnds() {
        for (source, line) in [
            ("@Param var lit = true\nlet s = \"abc\\\"\nfunc f() {}", 2),
            ("@Param var lit = true\nlet s = \"abc #\nfunc f() {}", 2),
            ("@Param var lit = true\nlet s = #\"abc\"\nfunc f() {}", 2),
            ("@Param var lit = true\n/* a /* b */\nfunc f() {}", 2),
        ] {
            let result = written(source, ("lit", .boolean(false)))
            #expect(result.text == source, "\(source)")
            #expect(result.refused == [.init(name: "lit", reason: .unfinished(line: line))], "\(source)")
        }
        // And what is closed is closed: a quote escaped inside a finished
        // string, a pound in one, a note inside a note.
        let closed = "@Param var lit = true\nlet s = \"a\\\"b #\" /* a /* b */ c */\nfunc f() {}"
        #expect(written(closed, ("lit", .boolean(false))).written == ["lit"])
    }

    /// A range whose dots end a line goes on to the next.
    @Test func aRangeBrokenAfterItsDotsIsOneValue() {
        let result = written("@Param(in: 0...10) var band = 1.0 /* low */ ...\n    5.0\nvar other = 1",
                             ("band", .range(lower: 2, upper: 6)))
        #expect(result.text == "@Param(in: 0...10) var band = 2.0...6.0\nvar other = 1")
    }

    /// A value made by running a block of code is worked out, whatever stands
    /// inside the block.
    @Test func aValueMadeByABlockIsWorkedOut() {
        for source in ["@Param(0...200) var beat: Tempo = ({ Tempo(120, beatsPerBar: 3) }())",
                       "@Param(0...1) var veil = { Opacity(0.5) }()"] {
            let name = source.contains("beat") ? "beat" : "veil"
            let result = written(source, (name, .number(0.75)))
            #expect(result.text == source)
            #expect(result.written.isEmpty)
        }
    }

    /// A call holds its literal when the value that came of it is that
    /// number, not one near it.
    @Test func aCallHoldsItsLiteralExactlyOrNotAtAll() {
        let source = "@Param(0...1) var share = Share(1e-10)"
        let result = written(source, ParamWrite.Value(name: "share", stored: .number(0.75), declared: .number(1e-12)))
        #expect(result.text == source)
        #expect(result.refused == [.init(name: "share", reason: .converted("Share(1e-10)"))])
    }

    /// A list keeps the type of its numbers when it is written again whole.
    @Test func aListWrittenAgainKeepsItsNumbersType() {
        #expect(written("@Param(0...9) var a = Array(repeating: Double(1), count: 2)",
                        ParamWrite.Value(name: "a", stored: .numbers([2, 3]), typeName: "Array<Double>")).text
                    == "@Param(0...9) var a = [2.0, 3.0]")
        #expect(written("@Param(0...Int.max) var a: [Int] = [1, 2]",
                        ParamWrite.Value(name: "a", stored: .numbers([Double(Int.max), 2]), typeName: "Array<Int>")).text
                    == "@Param(0...Int.max) var a: [Int] = [9223372036854775807, 2]")
    }

    /// A value is written only into the declaration the sketch was built
    /// from. One that has been retyped, re-ranged, or reworded since holds
    /// something the sketch's value may not mean, whatever it looks like.
    @Test func aDeclarationChangedSinceTheSketchWasBuiltIsNotWritten() {
        func saved(_ built: String, _ now: String, _ value: ParamWrite.Value) -> ParamWrite.Result {
            ParamWrite.writing(now, values: [value], built: built)
        }
        let mode = ParamWrite.Value(name: "mode", stored: .option("multiply"), typeName: "BlendMode")
        let retyped = saved("@Param var mode: BlendMode = .normal", "@Param var mode: StrokeCap = .butt", mode)
        #expect(retyped.text == "@Param var mode: StrokeCap = .butt")
        #expect(retyped.refused == [.init(name: "mode", reason: .changed)])
        let whole = saved("@Param(0...1) var x = 0.5", "@Param(0...10) var x: Int = 5",
                          ParamWrite.Value(name: "x", stored: .number(0.25), typeName: "Double"))
        #expect(whole.text == "@Param(0...10) var x: Int = 5")
        let ramp = saved("@Param var inks = Palette([.red])", "@Param var inks = Ramp([.red, .blue])",
                         ParamWrite.Value(name: "inks", stored: .colors(stops: [.init(position: 0, color: .black)],
                                                                        space: nil), typeName: "Palette"))
        #expect(ramp.text == "@Param var inks = Ramp([.red, .blue])")
        #expect(ParamWrite.sentence(for: retyped.refused[0], in: "the code")
                == "mode is declared another way in the code than when the sketch was built, "
                + "so the value the sketch holds may not be what the new line means. "
                + "Save again once the sketch has been rebuilt from it.")

        // The same declaration, wherever it now stands and whatever else changed.
        let built = "@Param(0...1) var x = 0.5\nfunc draw() { drawCircle(1, 2, 3) }"
        let edited = "// moved down\n\n@Param(0...1) var x = 0.5\nfunc draw() { drawCircle(4, 5, 6) }"
        let kept = saved(built, edited, ParamWrite.Value(name: "x", stored: .number(0.25)))
        #expect(kept.text == edited.replacingOccurrences(of: "= 0.5", with: "= 0.25"))
        // With the text on stage known to be this one, what the text says of
        // its own kind is not second-guessed.
        let insets = "@Param<Insets>(0...100) var margin = 20"
        #expect(saved(insets, insets, ParamWrite.Value(name: "margin", stored: .insets(top: 1, right: 2, bottom: 3, left: 4),
                                                       typeName: "Insets")).text
                    == "@Param<Insets>(0...100) var margin = Insets(top: 1, right: 2, bottom: 3, left: 4)")
        let noted = "@Param var ink: Color /* the ink */ = .red"
        #expect(saved(noted, noted, ParamWrite.Value(name: "ink", stored: .color(red: 0, green: 1, blue: 0, alpha: 1),
                                                     typeName: "Color")).text
                    == "@Param var ink: Color /* the ink */ = Color(red: 0, green: 1, blue: 0)")
    }

    // MARK: The summary a host shows

    @Test func theSummaryCountsWhatLanded() {
        let none = ParamWrite.Result(text: "", written: [], refused: [])
        #expect(ParamWrite.summary(of: none, in: "Sketch.swift") == "Nothing was written into Sketch.swift.")
        let two = ParamWrite.Result(text: "", written: ["a", "b"], refused: [])
        #expect(ParamWrite.summary(of: two, in: "Sketch.swift") == "Saved 2 values into Sketch.swift.")
    }
}

/// An option that describes itself in words of its own, so what it stores is
/// not a name the compiler knows.
private enum Described: String, CaseIterable, ParamOption, CustomStringConvertible {
    case quiet, loud
    var description: String { self == .quiet ? "Quiet!" : "Loud!" }
}
