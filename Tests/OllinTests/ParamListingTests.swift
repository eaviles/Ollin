import Foundation
@testable import Ollin
import Testing

/// What `--list-params` says a sketch declares. The listing's one promise is
/// that a line can be pasted back, so the invariant that matters is the round trip:
/// every value it prints, read through `--param`, restores the value it printed.
@Suite
@MainActor
struct ParamListingTests {

    enum Style: String, CaseIterable, ParamOption { case dots, rings, meshLines }

    /// One parameter of every kind the inspector has a control for, plus a
    /// grouped one and a hidden one, since both change what the listing says.
    final class Listed: Sketch {
        override var canvasSize: CanvasSize { .square(64) }
        @Param(0...200) var radius = 120.0
        @Param(1...12) var rings = 5
        @Param var filled = true
        @Param var tint = Color(red: 0.7, green: 0.2, blue: 0.95)
        @Param(x: 0...1080, y: 0...1080) var anchor = Vector2(540, 540)
        @Param(x: -10...10, y: -10...10, z: -10...10) var pull = Vector3(0, 1.5, 0)
        @Param(x: 0...1080, y: 0...1080, width: 0...1080, height: 0...1080)
        var plate = Rectangle(x: 0, y: 0, width: 100, height: 100)
        @Param(0...200) var margin = Insets(top: 12, right: 12, bottom: 12, left: 12)
        @Param(in: 0...1) var band = 0.2...0.8
        @Param var caption = "hello"
        @Param var style: Style = .dots
        @Param var inks = Palette([.red, .blue])
        @Param var fade = Ramp([.black, .white], in: .oklab)
        @Param(0...1, group: "Paper", help: "How much of the paper's tooth shows through.") var grain = 0.35
        @Param(0...1) var wobble = 0.007

        override func setup() {
            $wobble.show(when: $filled) { !$0 }
        }

        override func draw() { background(.white) }
    }

    /// Every value the listing prints, read back through the flag that sets it,
    /// lands on the value it was printed from. Exactly, for every kind but a
    /// color: a color is said in hex, which is how the flag spells one and how a
    /// person reads one, so it comes back to the nearest eight-bit step.
    @Test func everyPrintedValueReadsBackAsItself() throws {
        let sketch = Listed()
        try sketch.runSetup()
        for handle in sketch.parameters() {
            let before = handle.param.stored
            let text = ParamListing.value(of: before)
            let problems = ParamOverride.apply([ParamOverride(name: handle.name, text: text)], to: sketch)
            #expect(problems.isEmpty, "\(handle.name)=\(text): \(problems.joined(separator: "; "))")
            #expect(same(handle.param.stored, before),
                    "\(handle.name)=\(text) came back as \(handle.param.stored), was \(before)")
        }
    }

    /// Equal, allowing a color one eight-bit step per channel and nothing else
    /// any slack at all.
    private func same(_ lhs: ParamStored, _ rhs: ParamStored) -> Bool {
        func close(_ a: Double, _ b: Double) -> Bool { abs(a - b) <= 1.0 / 255 }
        switch (lhs, rhs) {
        case (.color(let r1, let g1, let b1, let a1), .color(let r2, let g2, let b2, let a2)):
            return close(r1, r2) && close(g1, g2) && close(b1, b2) && close(a1, a2)
        case (.colors(let one, let space1), .colors(let two, let space2)):
            return space1 == space2 && one.count == two.count
                && zip(one, two).allSatisfy {
                    $0.position == $1.position && close($0.red, $1.red)
                        && close($0.green, $1.green) && close($0.blue, $1.blue)
                        && close($0.alpha, $1.alpha)
                }
        default:
            return lhs == rhs
        }
    }

    /// The same promise from one sketch to another: what the listing prints of
    /// a sketch whose every value was moved, pasted into a fresh one, makes
    /// the fresh one read the same. A value put back into the object it was
    /// read from proves nothing, since doing nothing passes it.
    @Test func aListingPastedIntoAFreshSketchMakesItTheSame() throws {
        let moved = Listed()
        try moved.runSetup()
        let moves = ["radius": "86.5", "rings": "9", "filled": "false", "tint": "#336699",
                     "anchor": "120,480.5", "pull": "1,2,3", "plate": "1,2,3,4", "margin": "4,8,12,16",
                     "band": "0.1...0.3", "caption": "bye for now", "style": "rings",
                     "inks": "#000000,#FFFFFF,#FF0000", "fade": "#000000,#FFFFFF@0.25",
                     "grain": "0.5", "wobble": "0.5"]
        let problems = ParamOverride.apply(moves.map { ParamOverride(name: $0.key, text: $0.value) }, to: moved)
        #expect(problems.isEmpty, "\(problems)")
        let fresh = Listed()
        try fresh.runSetup()
        for handle in moved.parameters() {
            let text = ParamListing.value(of: handle.param.stored)
            let said = ParamOverride.apply([ParamOverride(name: handle.name, text: text)], to: fresh)
            #expect(said.isEmpty, "\(handle.name)=\(text): \(said.joined(separator: "; "))")
            let landed = fresh.parameters().first { $0.name == handle.name }?.param.stored
            #expect(landed.map { same($0, handle.param.stored) } == true,
                    "\(handle.name)=\(text) made the fresh sketch read \(String(describing: landed))")
            #expect(landed != Listed().parameters().first { $0.name == handle.name }?.param.stored,
                    "\(handle.name) was never moved off its default, so the paste proved nothing")
        }
    }

    /// A value is printed whole: the columns are measured and padded in the
    /// same unit, so text with an emoji or an accent made of two scalars is
    /// not cut short, and spaces at the end of a text value are its own.
    @Test func aValueIsPrintedWhole() throws {
        final class Captioned: Sketch {
            @Param var caption = "🌲hello"
            @Param var accent = "cafe\u{301}"
        }
        let text = ParamListing.text(for: Captioned())
        #expect(text.contains("🌲hello"))
        #expect(text.contains("cafe\u{301}"))
        final class Trailing: Sketch {
            @Param var word = "bee  "
        }
        #expect(ParamListing.text(for: Trailing()).hasSuffix("bee  "))
        // A column with another after it is padded, and by characters: an
        // emoji is one of them and two of what Foundation's padding counts,
        // which is what cut the text short.
        #expect(ParamListing.padded("🌲hello", to: 6) == "🌲hello")
        #expect(ParamListing.padded("🌲hello", to: 8) == "🌲hello  ")
        #expect(ParamListing.padded("cafe\u{301}", to: 6) == "cafe\u{301}  ")
        enum Leaf: String, CaseIterable, ParamOption { case 𝓁𝑒𝒶𝒻, twig }
        final class Padded: Sketch {
            @Param var leaf: Leaf = .𝓁𝑒𝒶𝒻
            @Param var other: Leaf = .twig
        }
        // The value column of the first row is the wider one and has the
        // choices after it, so both rows are padded past their values.
        let rows = ParamListing.text(for: Padded()).split(separator: "\n").map(String.init)
        #expect(rows.contains { $0.contains("leaf") && $0.contains("𝓁𝑒𝒶𝒻  ") })
        #expect(rows.contains { $0.contains("other") && $0.contains("twig  ") })
    }

    /// A choice is listed by its name in code, and the flag takes that name
    /// back, whatever the menu calls the choice and however another choice's
    /// name folds.
    @Test func aListedChoiceIsTakenBack() throws {
        enum Mood: String, CaseIterable, ParamOption {
            case quiet, loud
            var optionLabel: String { self == .quiet ? "Quiet" : "Bright" }
        }
        enum Tone: String, CaseIterable, ParamOption { case deepBlue, deep_blue }
        final class Choosing: Sketch {
            @Param var mood: Mood = .quiet
            @Param var tone: Tone = .deepBlue
        }
        let sketch = Choosing()
        #expect(ParamOverride.apply([ParamOverride(name: "mood", text: "loud")], to: sketch).isEmpty)
        #expect(sketch.mood == .loud)
        #expect(ParamOverride.apply([ParamOverride(name: "mood", text: "Quiet")], to: sketch).isEmpty)
        #expect(sketch.mood == .quiet)
        #expect(ParamOverride.apply([ParamOverride(name: "tone", text: "deep_blue")], to: sketch).isEmpty)
        #expect(sketch.tone == .deep_blue)
        #expect(ParamOverride.apply([ParamOverride(name: "tone", text: "deepBlue")], to: sketch).isEmpty)
        #expect(sketch.tone == .deepBlue)
        // A spelling that folds onto both is asked to choose.
        let unsure = ParamOverride.apply([ParamOverride(name: "tone", text: "DEEP BLUE")], to: sketch)
        #expect(unsure.count == 1 && unsure[0].contains("more than one"))
        #expect(sketch.tone == .deepBlue)
    }

    /// A type may answer a name it does not know with a choice of its own. A
    /// flag that is then refused leaves the parameter where it was.
    @Test func aRefusedChoiceMovesNothing() throws {
        enum Warmth: String, CaseIterable, ParamOption {
            case cool, warm
            static func restored(_ stored: ParamStored) -> Warmth? {
                guard case .option(let name) = stored else { return nil }
                return Warmth(rawValue: name) ?? .warm
            }
        }
        final class Lit: Sketch {
            @Param var warmth: Warmth = .cool
        }
        let sketch = Lit()
        let problems = ParamOverride.apply([ParamOverride(name: "warmth", text: "unknown")], to: sketch)
        #expect(problems.count == 1)
        #expect(sketch.warmth == .cool)
    }

    /// A fraction keeps every digit that carries and no more, and a whole number
    /// keeps no point, so a listed number reads the way a person would write it.
    @Test func numbersAreAsShortAsTheyCanBeWithoutChanging() throws {
        #expect(ParamListing.number(120) == "120")
        #expect(ParamListing.number(-4) == "-4")
        #expect(ParamListing.number(0.35) == "0.35")
        #expect(ParamListing.number(0.007) == "0.007")
        #expect(Double(ParamListing.number(1.0 / 3)) == 1.0 / 3)
    }

    /// The columns: the name, the kind as a sketch spells it, what it accepts,
    /// and the value. A menu says its choices; a color and a string accept
    /// anything of their kind and say nothing.
    @Test func theListingNamesEveryKindAndWhatItTakes() throws {
        let sketch = Listed()
        try sketch.runSetup()
        let text = ParamListing.text(for: sketch)
        #expect(text.hasPrefix("15 parameters, as --param takes them"))
        #expect(text.contains("radius"))
        #expect(text.contains("Double"))
        #expect(text.contains("0...200"))
        #expect(text.contains("Int"))
        #expect(text.contains("1...12"))
        #expect(text.contains("Bool"))
        #expect(text.contains("#B333F2"))                    // the tint, as --param takes it
        #expect(text.contains("540,540"))                    // the anchor
        #expect(text.contains("0.2...0.8"))                  // the band
        #expect(text.contains("Dots, Rings, Mesh Lines"))    // the menu's own choices
        #expect(text.contains("ClosedRange"))
        #expect(text.contains("2 to "))                      // the swatch strip's count
    }

    /// A group is a block under its own name, the way the inspector stacks its
    /// cards, and a parameter a show-rule is hiding says so rather than looking
    /// like a value nobody is reading.
    /// A whole-number parameter that steps says its step, as a number with a
    /// step does: a line reading `8...128` for a parameter that holds only
    /// multiples of eight invites a value it will refuse.
    @Test func aSteppedWholeNumberSaysItsStep() throws {
        final class Sampled: Sketch {
            @Param("Samples", 8 ... 128, step: 8) var samples = 32
            @Param(1 ... 12) var rings = 5
        }
        let lines = ParamListing.text(for: Sampled()).split(separator: "\n").map(String.init)
        #expect(lines.contains { $0.contains("samples") && $0.hasSuffix("8...128, by 8") })
        #expect(lines.contains { $0.contains("rings") && $0.hasSuffix("1...12") })
    }

    @Test func groupsAreBlocksAndAHiddenRowSaysSo() throws {
        let sketch = Listed()
        try sketch.runSetup()
        let lines = ParamListing.text(for: sketch).split(separator: "\n", omittingEmptySubsequences: false)
        let paper = lines.firstIndex { $0 == "  Paper" }
        #expect(paper != nil)
        if let paper {
            #expect(lines[paper + 1].contains("grain"))
            // The description sits under its row, indented past it, so it
            // reads as the row's and never as a flag to paste.
            #expect(lines[paper + 2] == "    How much of the paper's tooth shows through.")
        }
        #expect(lines.contains { $0.contains("wobble") && $0.contains("(hidden right now)") })
    }

    /// A sketch with nothing to tune says so rather than printing an empty table.
    @Test func aSketchWithNoParametersSaysSo() throws {
        final class Bare: Sketch {
            override var canvasSize: CanvasSize { .square(32) }
            override func draw() { background(.white) }
        }
        #expect(ParamListing.text(for: Bare()) == "no parameters")
    }
}
