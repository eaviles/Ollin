import CoreGraphics
import CoreText
import Foundation
import Testing
@testable import Ollin

/// Invariants of text: the layout of an outline font against the font's own
/// tables, the two ways of drawing it (the outline and the atlas), the scripts
/// and the line breaks, columns and justification, text along a path and text
/// as geometry, the bitmap and the stroke fonts, and a picture set as glyphs.
/// Each is a statement that holds whatever the implementation, read against
/// something that does not share it: Core Text's own layout of the same
/// string, a glyph's outline as the font gives it, a font file parsed a second
/// time, or the ink of a rendered frame.
///
/// A statement the framework does not keep yet is pinned: it runs inside
/// `withKnownIssue` with what was measured and when, so the day a fix lands
/// the pin fails and is taken out.
@Suite(.enabled(if: Snapshot.hasMetal))
@MainActor
struct TextInvariantTests {

    // MARK: Support

    private final class Probe: Sketch {
        var side = 256
        var wide = 0
        var paper: Color = .white
        var body: @MainActor (Sketch) -> Void = { _ in }
        override var canvasSize: CanvasSize { wide > 0 ? .size(wide, side) : .square(side) }
        override func setup() { noLoop() }
        override func draw() { background(paper); body(self) }
    }

    private func render(side: Int = 256, wide: Int = 0, paper: Color = .white,
                        _ body: @escaping @MainActor (Sketch) -> Void) throws -> Pixels {
        let probe = Probe()
        probe.side = side; probe.wide = wide; probe.paper = paper; probe.body = body
        return Pixels(try OllinApp.image(of: probe))
    }

    /// A sketch's answer to a question that needs no picture: the metric calls
    /// read the text state, so they are asked inside a frame.
    private func ask<T>(_ question: @escaping @MainActor (Sketch) -> T) throws -> T {
        var answer: T?
        _ = try render(side: 16) { s in answer = question(s) }
        return try #require(answer)
    }

    private struct Box {
        var x0: Int, y0: Int, x1: Int, y1: Int, count: Int
        var width: Int { x1 - x0 + 1 }
        var height: Int { y1 - y0 + 1 }
    }

    /// The box of the pixels a test accepts, by channel values.
    private func box(_ p: Pixels, where accept: (Int, Int, Int) -> Bool) -> Box? {
        var b = Box(x0: .max, y0: .max, x1: -1, y1: -1, count: 0)
        for y in 0..<p.height { for x in 0..<p.width where accept(p.channel(0, x, y), p.channel(1, x, y), p.channel(2, x, y)) {
            b.x0 = min(b.x0, x); b.y0 = min(b.y0, y); b.x1 = max(b.x1, x); b.y1 = max(b.y1, y); b.count += 1
        } }
        return b.x1 < 0 ? nil : b
    }

    /// The box of dark ink on light paper.
    private func ink(_ p: Pixels) throws -> Box { try #require(box(p) { r, _, _ in r < 128 }, "the probe drew nothing") }

    /// Summed coverage of black ink on white paper, in linear light.
    private func inkSum(_ p: Pixels) -> Double {
        var total = 0.0
        for y in 0..<p.height { for x in 0..<p.width { total += 1 - linear(UInt8(p.gray(x, y))) } }
        return total
    }

    /// Summed light of white ink on black paper.
    private func lightSum(_ p: Pixels) -> Double {
        var total = 0.0
        for y in 0..<p.height { for x in 0..<p.width { total += linear(UInt8(p.gray(x, y))) } }
        return total
    }

    /// How many pixels of two frames differ by more than `levels` in any channel.
    private func differing(_ a: Pixels, _ b: Pixels, past levels: Int = 8) -> Int {
        var n = 0
        for i in stride(from: 0, to: a.bytes.count, by: 4) where
            abs(Int(a.bytes[i]) - Int(b.bytes[i])) > levels || abs(Int(a.bytes[i + 1]) - Int(b.bytes[i + 1])) > levels
            || abs(Int(a.bytes[i + 2]) - Int(b.bytes[i + 2])) > levels { n += 1 }
        return n
    }

    /// A pin that reads its measurement into the record: the house form, a plain
    /// `if` around `withKnownIssue`, scoped to the cases that fall.
    private func pinned(_ reason: Comment, when active: Bool = true, _ body: () throws -> Void) throws {
        if active { withKnownIssue(reason) { try body() } } else { try body() }
    }

    private var helvetica: OutlineFont { get throws { try #require(OutlineFont(name: "Helvetica")) } }

    /// The font at a size, as Core Text makes it.
    private func sized(_ font: OutlineFont, _ size: Double) -> CTFont {
        CTFontCreateCopyWithAttributes(font.ctFont, CGFloat(size), nil, nil)
    }

    /// The width Core Text sets a line to, in a font at its real size.
    private func coreTextWidth(_ string: String, _ font: CTFont) -> Double {
        let text = NSAttributedString(string: string, attributes: [kCTFontAttributeName as NSAttributedString.Key: font])
        return Double(CTLineGetTypographicBounds(CTLineCreateWithAttributedString(text), nil, nil, nil))
    }

    /// The area a glyph's outline encloses, from the font's own path cut finely.
    private func outlineArea(_ character: Character, _ font: CTFont) -> Double {
        var units = Array(String(character).utf16)
        var glyphs = [CGGlyph](repeating: 0, count: units.count)
        CTFontGetGlyphsForCharacters(font, &units, &glyphs, units.count)
        guard let path = CTFontCreatePathForGlyph(font, glyphs[0], nil) else { return 0 }
        var area = 0.0
        var start = CGPoint.zero, last = CGPoint.zero
        func edge(_ a: CGPoint, _ b: CGPoint) { area += Double(a.x * b.y - b.x * a.y) / 2 }
        path.applyWithBlock { element in
            let e = element.pointee
            switch e.type {
            case .moveToPoint: start = e.points[0]; last = start
            case .addLineToPoint: edge(last, e.points[0]); last = e.points[0]
            case .addQuadCurveToPoint:
                let c = e.points[0], end = e.points[1]
                var previous = last
                for i in 1...64 {
                    let t = CGFloat(i) / 64, u = 1 - t
                    let q = CGPoint(x: u * u * last.x + 2 * u * t * c.x + t * t * end.x, y: u * u * last.y + 2 * u * t * c.y + t * t * end.y)
                    edge(previous, q); previous = q
                }
                last = end
            case .addCurveToPoint:
                let c1 = e.points[0], c2 = e.points[1], end = e.points[2]
                var previous = last
                for i in 1...64 {
                    let t = CGFloat(i) / 64, u = 1 - t
                    let q = CGPoint(x: u * u * u * last.x + 3 * u * u * t * c1.x + 3 * u * t * t * c2.x + t * t * t * end.x,
                                    y: u * u * u * last.y + 3 * u * u * t * c1.y + 3 * u * t * t * c2.y + t * t * t * end.y)
                    edge(previous, q); previous = q
                }
                last = end
            case .closeSubpath: edge(last, start); last = start
            @unknown default: break
            }
        }
        return abs(area)
    }

    // MARK: An outline font against its own tables

    /// A line is as wide as the font sets it: `textWidth` is the width Core Text
    /// gives the same string in the same face at the same size, kerning and all.
    @Test func aLineIsAsWideAsTheFontSetsIt() throws {
        let string = "AVATAR Toy. Wave"
        for name in ["Helvetica", "Times New Roman"] {
            let font = try #require(OutlineFont(name: name))
            for size in [12.0, 24, 72] {
                let width = try ask { s in s.textFont(font); s.textSize(size); return s.textWidth(string) }
                let expected = coreTextWidth(string, sized(font, size))
                #expect(abs(width - expected) < 0.01, "\(name) at \(size): \(width), the font sets it \(expected) wide")
            }
        }
    }

    /// The system face is set as the system sets it at that size. Its spacing
    /// and its drawing change with the point size, so a line laid out at one
    /// point and scaled up is the small design, wide and loose, at a large size.
    @Test func theSystemFaceIsSpacedForItsSize() throws {
        let string = "AVATAR Toy. Wave"
        for size in [12.0, 24, 72] {
            let width = try ask { s in s.textFont(.system); s.textSize(size); return s.textWidth(string) }
            let expected = coreTextWidth(string, sized(.system, size))
            try pinned("measured 2026-12-02: the system face is laid out at one point and scaled, so a line is 7% wider than the system sets it at 12, 18% at 24, and 21% at 72") {
                #expect(abs(width - expected) < 0.02 * expected, "at \(size): \(width), the system sets it \(expected) wide")
            }
        }
    }

    /// A kerned pair sits where the font puts it: the second letter of "AV"
    /// starts at the position Core Text gives it, which is short of the first
    /// letter's advance.
    @Test func aKernedPairSitsWhereTheFontPutsIt() throws {
        let font = try helvetica
        let size = 96.0
        let core = sized(font, size)
        let text = NSAttributedString(string: "AV", attributes: [kCTFontAttributeName as NSAttributedString.Key: core])
        let run = try #require((CTLineGetGlyphRuns(CTLineCreateWithAttributedString(text)) as? [CTRun])?.first)
        var positions = [CGPoint](repeating: .zero, count: 2)
        CTRunGetPositions(run, CFRange(location: 0, length: 2), &positions)
        func frame(_ string: String) throws -> Box {
            try ink(try render(side: 512) { s in s.fill(.black); s.noStroke(); s.textFont(font); s.textSize(size); s.drawText(string, 100, 300) })
        }
        let pair = try frame("AV"), alone = try frame("V")
        let expected = Double(alone.x1) + Double(positions[1].x)
        #expect(Double(positions[1].x) < coreTextWidth("A", core) - 1, "the pair is not kerned in this face")
        #expect(abs(Double(pair.x1) - expected) <= 1, "the V ends at \(pair.x1), the font puts it at \(expected)")
    }

    /// The anchors are the font's own metrics: `.top` puts the ascent line on
    /// `y`, `.baseline` the baseline, `.bottom` the descent line, `.middle` the
    /// middle of the two; `.center` and `.right` measure by the advance width.
    @Test func theAnchorsAreTheFontsOwnMetrics() throws {
        let font = try helvetica
        let size = 64.0
        let core = sized(font, size)
        let ascent = Double(CTFontGetAscent(core)), descent = Double(CTFontGetDescent(core)), cap = Double(CTFontGetCapHeight(core))
        let y = 128.0
        func bottom(_ align: VerticalTextAlign) throws -> Double {
            Double(try ink(try render { s in s.fill(.black); s.noStroke(); s.textFont(font); s.textSize(size); s.textAlign(.left, align); s.drawText("E", 60, y) }).y1) + 1
        }
        // The foot of an E stands on the baseline, so where it lands is where the baseline is.
        #expect(abs(try bottom(.baseline) - y) <= 1)
        #expect(abs(try bottom(.top) - (y + ascent)) <= 1)
        #expect(abs(try bottom(.bottom) - (y - descent)) <= 1)
        #expect(abs(try bottom(.middle) - (y + (ascent - descent) / 2)) <= 1)
        let top = try ink(try render { s in s.fill(.black); s.noStroke(); s.textFont(font); s.textSize(size); s.textAlign(.left, .top); s.drawText("E", 60, y) })
        #expect(abs(Double(top.y0) - (y + ascent - cap)) <= 1, "the cap line is at \(top.y0)")

        let width = coreTextWidth("HEH", core)
        func span(_ align: HorizontalTextAlign) throws -> Box {
            try ink(try render(side: 512) { s in s.fill(.black); s.noStroke(); s.textFont(font); s.textSize(size); s.textAlign(align, .baseline); s.drawText("HEH", 256, y) })
        }
        let left = try span(.left), center = try span(.center), right = try span(.right)
        // The same word, moved by half its advance and by all of it.
        #expect(abs(Double(left.x0 - center.x0) - width / 2) <= 1)
        #expect(abs(Double(left.x0 - right.x0) - width) <= 1)
        #expect(abs(Double(center.x0 + center.x1 + 1) / 2 - 256) <= 1, "a symmetric word is centered on its anchor")
    }

    /// Lines stand one line height apart, and that height is the font's own
    /// ascent, descent, and leading.
    @Test func linesStandOneLineHeightApart() throws {
        let font = try helvetica
        let size = 64.0
        let core = sized(font, size)
        let step = Double(CTFontGetAscent(core) + CTFontGetDescent(core) + CTFontGetLeading(core))
        let p = try render(side: 512) { s in s.fill(.black); s.noStroke(); s.textFont(font); s.textSize(size); s.drawText("E\nE", 60, 128) }
        var tops: [Int] = []
        var previous = -10
        for y in 0..<p.height where (0..<p.width).contains(where: { p.gray($0, y) < 128 }) {
            if y != previous + 1 { tops.append(y) }
            previous = y
        }
        try #require(tops.count == 2)
        #expect(abs(Double(tops[1] - tops[0]) - step) <= 1, "the lines are \(tops[1] - tops[0]) apart, the font asks \(step)")
        #expect(abs(try ask { s in s.textFont(font); s.textSize(size); return s.textLeading() } - step) < 0.01)
    }

    /// A box holds its text: with `textAlign` untouched, no ink of text wrapped
    /// into a rectangle lies above the rectangle's top edge.
    @Test func aBoxHoldsItsTextUnderTheDefaultAlignment() throws {
        let font = try helvetica
        func top(aligned: Bool) throws -> Int {
            try ink(try render { s in
                s.fill(.black); s.noStroke(); s.textFont(font); s.textSize(24)
                if aligned { s.textAlign(.left, .top) }
                s.drawText("EHE EHE EHE EHE EHE", in: Rectangle(x: 40, y: 100, width: 120, height: 120))
            }).y0
        }
        let aligned = try top(aligned: true)
        let unaligned = try top(aligned: false)
        #expect(aligned >= 99)
        #expect(unaligned >= 99, "the ink starts at \(unaligned)")
        #expect(unaligned == aligned, "the default alignment reads as the top in a box")
        // The reading lasts for the call: text drawn at a point afterwards
        // still stands on its baseline.
        let standing = try ask { s -> VerticalTextAlign in
            s.textFont(font); s.textSize(24)
            s.drawText("EHE", in: Rectangle(x: 40, y: 100, width: 120, height: 120))
            return s.drawer.textAlignV
        }
        #expect(standing == .baseline)
    }

    /// Text drawn larger by the transform is the text drawn larger by its size:
    /// `textSize(s)` under `scale(k)` is the outline of `textSize(s * k)`.
    @Test func scaledTextIsTheOutlineOfLargerText() throws {
        let font = try helvetica
        func frame(_ k: Double) throws -> Pixels {
            try render(side: 512) { s in
                s.fill(.black); s.noStroke(); s.textFont(font); s.textSize(240 / k)
                s.scale(k)
                s.drawText("Oo", 40 / k, 380 / k)
            }
        }
        let direct = try frame(1)
        try pinned("measured 2026-12-02: a glyph's outline is cut to 0.3 units of the text size, whatever the transform, so text drawn four times larger by scale has 1,081 pixels more than 32 levels from the same text set at that size, and at twenty times 4,427 (a round letter is a polygon)") {
            let scaled = try frame(4)
            #expect(differing(scaled, direct, past: 32) < 100)
        }
    }

    /// A glyph lays down its outline's area: summed over sixteen places within
    /// a pixel, the ink of a letter is the area the font's own path encloses.
    @Test(arguments: [8.0, 10, 12, 20, 24])
    func aGlyphLaysDownItsOutlinesArea(size: Double) throws {
        let font = try helvetica
        var total = 0.0
        for i in 0..<16 {
            let p = try render(side: 96) { s in
                s.fill(.black); s.noStroke(); s.textFont(font); s.textSize(size)
                s.drawText("o", 30 + Double(i % 4) * 0.25, 60 + Double(i / 4) * 0.25)
            }
            total += inkSum(p)
        }
        let area = outlineArea("o", sized(font, size)) * 16
        try pinned("measured 2026-12-02: below about 16 points a round letter loses 7 to 11% of its ink (0.934 of its area at 8, 0.910 at 10, 0.891 at 12), since its outline is cut to 0.3 units whatever its size", when: size < 16) {
            #expect(abs(total / area - 1) < 0.04, "an o at \(size) lays \(total / area) of its outline's area")
        }
    }

    /// A line end is a line end however it is written: a string with Windows
    /// line ends lays out like the same string with `\n`.
    @Test func windowsLineEndsBreakLinesToo() throws {
        let font = try helvetica
        let heights = try ask { s -> [Double] in
            s.textFont(font); s.textSize(24)
            return ["ab\ncd", "ab\r\ncd", "ab\rcd"].map { s.textBounds($0, 0, 0).height }
        }
        try pinned("measured 2026-12-02: every layout splits on the one character \\n, and \\r\\n is one character that is not it, so a string with Windows line ends (or old Mac ones) is one line: 24 tall where the same string with \\n is 48") {
            #expect(heights[1] == heights[0], "\\r\\n: \(heights[1]) against \(heights[0])")
            #expect(heights[2] == heights[0], "\\r: \(heights[2]) against \(heights[0])")
        }
    }

    /// A font file is the same font however its lines end.
    @Test func aFontFileWithWindowsLineEndsLoads() throws {
        let bdf = try String(contentsOf: try #require(OllinResources.bundle.url(forResource: "cozette", withExtension: "bdf")), encoding: .utf8)
        let glyphs = try BitmapFont(bdf: bdf).glyphs.count
        try pinned("measured 2026-12-02: the BDF reader splits on \\n alone, so the same file with \\r\\n line ends throws \"holds no BDF glyphs\"; the Playdate reader throws the same way") {
            let windows = try BitmapFont(bdf: bdf.replacingOccurrences(of: "\n", with: "\r\n")).glyphs.count
            #expect(windows == glyphs)
            let playdate = try BitmapFont(fnt: BitmapFontTests.fnt.replacingOccurrences(of: "\n", with: "\r\n")).glyphs.count
            #expect(playdate == 2)
        }
        let jhf = try String(contentsOf: try #require(OllinResources.bundle.url(forResource: "futural", withExtension: "jhf")), encoding: .utf8)
        let strokes = try StrokeFont(jhf: jhf).glyphs.count
        #expect(strokes > 90)
        let kept = try StrokeFont(jhf: jhf.replacingOccurrences(of: "\n", with: "\r\n")).glyphs.count
        try pinned("measured 2026-12-02: a Hershey file with \\r\\n line ends loads without an error and holds one glyph of its 96") {
            #expect(kept == strokes, "the file with \\r\\n holds \(kept) glyphs of \(strokes)")
        }
    }

    /// A tab moves the pen a few spaces, the same share of the text size at
    /// every size.
    @Test func aTabIsAFewSpacesWide() throws {
        let font = try helvetica
        for size in [12.0, 48] {
            let (plain, tabbed) = try ask { s -> (Double, Double) in
                s.textFont(font); s.textSize(size)
                return (s.textWidth("ab"), s.textWidth("a\tb"))
            }
            try pinned("measured 2026-12-02: a tab is 27.4 times the text size wide at every size (672 points at size 24), the tab stop of a one-point layout scaled up") {
                #expect(tabbed - plain < 8 * size, "a tab at \(size) is \((tabbed - plain) / size) em wide")
            }
        }
    }

    // MARK: The outline and the atlas

    /// A word weighs the same in both text modes: read the same way, the atlas
    /// lays the ink the outline lays.
    @Test(arguments: [16.0, 24, 48])
    func aWordWeighsTheSameInBothTextModes(size: Double) throws {
        let font = try helvetica
        func weight(_ mode: TextMode, dark: Bool) throws -> Double {
            let p = try render(side: 512, paper: dark ? .white : .black) { s in
                s.fill(dark ? .black : .white); s.noStroke(); s.textFont(font); s.textSize(size); s.textMode(mode)
                s.drawText("Hamburg", 20.3, 200.4)
                s.drawText("fonts", 20.3, 200.4 + size * 1.3)
            }
            return dark ? inkSum(p) : lightSum(p)
        }
        for dark in [true, false] {
            let outline = try weight(.outline, dark: dark), atlas = try weight(.atlas, dark: dark)
            try pinned("measured 2026-12-02: the atlas remaps its edge coverage to perceptual alpha and the filled outline does not, so in linear light the atlas lays 42% more at 16 points, 27% at 24, and 14% at 48, dark on light and light on dark alike (read as display bytes it is 28%, 22%, and 9% heavier)") {
                #expect(abs(atlas / outline - 1) < 0.05, "at \(size), \(dark ? "dark on light" : "light on dark"): the atlas lays \(atlas / outline) of the outline's ink")
            }
        }
    }

    /// Atlas text keeps its ink when it is turned.
    @Test func atlasTextKeepsItsInkWhenTurned() throws {
        let font = try helvetica
        func weight(_ angle: Double) throws -> Double {
            inkSum(try render(side: 512) { s in
                s.fill(.black); s.noStroke(); s.textFont(font); s.textSize(16); s.textMode(.atlas)
                s.translate(256, 256); s.rotate(angle); s.textAlign(.center, .middle)
                s.drawText("Hamburgefonts", 0.3, 0.4)
            })
        }
        let upright = try weight(0)
        #expect(abs(try weight(.pi / 2) / upright - 1) < 0.01)
        try pinned("measured 2026-12-02: the atlas ramps its edge over the L1 step of the distance, which is wider on a diagonal, so 16-point text turned 45 degrees lays 4.7% more ink") {
            let turned = try weight(.pi / 4)
            #expect(abs(turned / upright - 1) < 0.02, "turned 45 degrees the text lays \(turned / upright) of its ink")
        }
    }

    /// Stroked text is the same text on every route: the plain run, the run
    /// stamped glyph by glyph, and its shapes drawn back.
    @Test func strokedTextIsTheSameOnEveryRoute() throws {
        let font = try helvetica
        func frame(_ route: Int) throws -> Pixels {
            try render(side: 512, paper: .black) { s in
                s.textFont(font); s.textSize(160)
                s.fill(Color(white: 0.3)); s.stroke(.white); s.strokeWeight(3)
                switch route {
                case 0: s.drawText("go", 60, 320)
                case 1: s.drawText("go", 60, 320, perGlyph: { $0.draw() })
                default: for shape in s.textToShapes("go", 60, 320) { s.drawShape(shape) }
                }
            }
        }
        let plain = try frame(0), stamped = try frame(1), shapes = try frame(2)
        #expect(differing(stamped, shapes) == 0)
        try pinned("measured 2026-12-02: the plain run strokes its glyphs as plain quads under the multisample mask and the other two routes through the fringe stroke, so with a 3-point white stroke 2,002 pixels differ by more than 8 levels and the stamped text carries 11% more light (an edge reads 3.00 wide on the plain route and 3.34 on the others)") {
            #expect(differing(plain, stamped) < 50)
        }
    }

    // MARK: Scripts, line breaks, hanging

    /// A line may break only between characters, and never beside a space that
    /// was written not to break.
    @Test func aLineBreaksOnlyWhereItMay() {
        for string in ["a \u{1F468}\u{200D}\u{1F469}\u{200D}\u{1F467} b \u{1F44B}\u{1F3FD} c", "\u{1F1EF}\u{1F1F5}\u{1F1F2}\u{1F1FD} flags", "e\u{301}e\u{301} cafe\u{301} noir", "क्षि क्षि", "10\u{A0}km and 5\u{202F}%", "word\u{2060}joined up"] {
            var starts: Set<Int> = [0]
            var offset = 0
            for character in string { starts.insert(offset); offset += character.utf16.count }
            let units = Array(string.utf16)
            for at in LineBreaks.opportunities(in: string) {
                #expect(starts.contains(at), "\(string): a break at \(at) falls inside a character")
                guard at > 0, at < units.count else { continue }
                for glue in [0xA0, 0x202F, 0x2060] as [UInt16] {
                    #expect(units[at - 1] != glue && units[at] != glue, "\(string): a break at \(at) sits beside U+\(String(glue, radix: 16))")
                }
            }
        }
    }

    /// Wrapping loses nothing but the spaces at a break, and no line of more
    /// than one piece is wider than its box, by the font's own measure.
    @Test func wrappingLosesNothingButSpaces() throws {
        let font = try helvetica
        let size = 20.0
        let text = "The quick  brown fox, a well-known jumper, cleared https://example.org/a/very/long/path/that/does/not/break and landed.\n\n  Indented, then on."
        for limit in [90.0, 140, 260] {
            let lines = try ask { s in s.textFont(font); s.textSize(size); return s.drawer.wrappedLines(text, limit).lines }
            let kept = lines.joined().filter { !$0.isWhitespace }
            #expect(kept == text.filter { !$0.isWhitespace }, "at \(limit) the lines no longer hold the text")
            for line in lines where LineBreaks.pieces(of: line).count > 1 {
                let width = coreTextWidth(line, sized(font, size))
                #expect(width <= limit + 0.01, "\"\(line)\" is \(width) wide in a box of \(limit)")
            }
        }
    }

    /// A wrapped line keeps its paragraph's direction: in a right-to-left
    /// paragraph, a line that happens to start with a Latin word still reads
    /// from the right.
    @Test func aWrappedLineKeepsItsParagraphsDirection() throws {
        let font = try helvetica
        let text = "שלום עולם Ollin טוב מאוד"
        let lines = try ask { s in s.textFont(font); s.textSize(40); return s.drawer.wrappedLines(text, 160).lines }
        let line = try #require(lines.first { $0.hasPrefix("Ollin") && $0.count > 6 }, "no line starts with the Latin word: \(lines)")
        // The oracle: the same line set by Core Text as part of a right-to-left paragraph.
        var direction = CTWritingDirection.rightToLeft
        let style = withUnsafeBytes(of: &direction) { raw -> CTParagraphStyle in
            var setting = CTParagraphStyleSetting(spec: .baseWritingDirection, valueSize: MemoryLayout<CTWritingDirection>.size, value: raw.baseAddress!)
            return CTParagraphStyleCreate(&setting, 1)
        }
        let set = CTLineCreateWithAttributedString(NSAttributedString(string: line, attributes: [
            kCTFontAttributeName as NSAttributedString.Key: font.ctFont, kCTParagraphStyleAttributeName as NSAttributedString.Key: style,
        ]))
        var leftmost: (x: CGFloat, index: CFIndex) = (.greatestFiniteMagnitude, 0)
        for run in (CTLineGetGlyphRuns(set) as? [CTRun]) ?? [] {
            let count = CTRunGetGlyphCount(run)
            var positions = [CGPoint](repeating: .zero, count: count), indices = [CFIndex](repeating: 0, count: count)
            CTRunGetPositions(run, CFRange(location: 0, length: count), &positions)
            CTRunGetStringIndices(run, CFRange(location: 0, length: count), &indices)
            for k in 0..<count where positions[k].x < leftmost.x { leftmost = (positions[k].x, indices[k]) }
        }
        let expected = String(utf16CodeUnits: [Array(line.utf16)[leftmost.index]], count: 1)
        let drawn = try #require(font.glyphRun(for: line, size: 40, direction: .automatic).min { $0.pen < $1.pen }).text
        try pinned("measured 2026-12-02: a wrapped block is laid out line by line, each taking its direction from its own first strong letter, so the line \"Ollin טוב\" of a Hebrew paragraph puts the O leftmost where the paragraph puts ב there") {
            #expect(drawn == expected, "leftmost is \(drawn), a right-to-left paragraph puts \(expected) there")
        }
    }

    /// With hanging on, a stop that would not fit is all that passes the edge,
    /// by no more than its own advance.
    @Test func aHungStopIsAllThatPassesTheEdge() throws {
        let font = try helvetica
        let size = 40.0
        let (body, stop) = try ask { s -> (Double, Double) in s.textFont(font); s.textSize(size); return (s.textWidth("Hello world"), s.textWidth(".")) }
        func right(hanging: Bool) throws -> (edge: Int, lines: Int) {
            let p = try render(side: 256, wide: 512) { s in
                s.fill(.black); s.noStroke(); s.textFont(font); s.textSize(size); s.textAlign(.left, .top)
                if hanging { s.textHangingPunctuation() }
                s.drawText("Hello world.", in: Rectangle(x: 40, y: 60, width: body + 2, height: 160))
            }
            let b = try ink(p)
            return (b.x1, b.height > Int(size * 1.4) ? 2 : 1)
        }
        let plain = try right(hanging: false), hung = try right(hanging: true)
        #expect(plain.lines == 2, "without hanging the stop does not fit, and the last word wraps")
        #expect(hung.lines == 1)
        #expect(Double(hung.edge) > 40 + body && Double(hung.edge) <= 40 + body + 2 + stop + 1, "the hung line ends at \(hung.edge), the box at \(40 + body + 2)")
    }

    /// A hung stop hangs past the end of its line, which in a right-to-left
    /// line is the left: nothing leaves the box on the right.
    @Test func aHungStopHangsPastTheEndOfARightToLeftLine() throws {
        let font = try helvetica
        func right(hanging: Bool) throws -> Int {
            try ink(try render(side: 512) { s in
                s.fill(.black); s.noStroke(); s.textFont(font); s.textSize(60); s.textAlign(.right, .top)
                if hanging { s.textHangingPunctuation() }
                s.drawText("שלום.", in: Rectangle(x: 100, y: 100, width: 300, height: 200))
            }).x1
        }
        #expect(try right(hanging: false) <= 400)
        try pinned("measured 2026-12-02: the hang is taken off the line's extent whatever its direction, so a right-aligned Hebrew line ending in a stop moves 16 points right: its first letters reach x = 412 past a box that ends at 400, and the stop, which is at the left, stays inside") {
            let hung = try right(hanging: true)
            #expect(hung <= 400, "the hung line reaches x = \(hung)")
        }
    }

    // MARK: Columns and justification

    /// Columns fill from the right, or from the left when asked, and Latin
    /// letters stack down a column.
    @Test func columnsFillFromTheSideTheyAreAskedTo() throws {
        func halves(_ direction: TextDirection) throws -> (left: Double, right: Double, box: Box) {
            let p = try render(side: 512) { s in
                s.fill(.black); s.noStroke(); s.textFont(.systemMedium); s.textSize(80); s.textDirection(direction)
                s.drawText("I\nWWW", 256, 60)
            }
            let b = try ink(p)
            let middle = (b.x0 + b.x1) / 2
            var left = 0.0, right = 0.0
            for y in 0..<p.height { for x in 0..<p.width { if x <= middle { left += 1 - linear(UInt8(p.gray(x, y))) } else { right += 1 - linear(UInt8(p.gray(x, y))) } } }
            return (left, right, b)
        }
        // The second column holds three wide letters, the first a thin one.
        let fromRight = try halves(.topToBottom), fromLeft = try halves(.topToBottomLeftToRight)
        #expect(fromRight.left > 3 * fromRight.right, "the second column is on the left")
        #expect(fromLeft.right > 3 * fromLeft.left, "the second column is on the right")
        #expect(fromRight.box.height > 200, "three letters stand one under another, \(fromRight.box.height) tall")
    }

    /// Dashes and ellipses turn in a column: a long dash runs down it.
    @Test(arguments: ["\u{2014}", "\u{2026}"])
    func dashesAndEllipsesTurnInAColumn(mark: String) throws {
        func shape(_ font: OutlineFont) throws -> Box {
            try ink(try render { s in
                s.fill(.black); s.noStroke(); s.textFont(font); s.textSize(100); s.textDirection(.topToBottom)
                s.drawText(mark, 128, 60)
            })
        }
        if let japanese = OutlineFont(name: "Hiragino Sans") {
            let b = try shape(japanese)
            #expect(b.height > 2 * b.width, "in a Japanese face the mark is \(b.width) by \(b.height)")
        }
        let b = try shape(.systemMedium)
        try pinned("measured 2026-12-02: a mark the Latin face has is drawn from that face, which holds no turned form, so in the default face a long dash (U+2014) lies across the column, 80 wide and 9 tall, and an ellipsis (U+2026) 68 by 13 (a Japanese face turns both)") {
            #expect(b.height > 2 * b.width, "in the default face the mark is \(b.width) by \(b.height)")
        }
    }

    /// Justified lines reach both edges of their box, and a paragraph's last
    /// line keeps its own width.
    @Test func justifiedLinesReachBothEdges() throws {
        let font = try helvetica
        let size = 24.0
        let text = "Lines that reach from one edge of their box to the other, every one but the last."
        let rect = Rectangle(x: 50, y: 40, width: 300, height: 200)
        let p = try render(side: 256, wide: 512) { s in
            s.fill(.black); s.noStroke(); s.textFont(font); s.textSize(size); s.textAlign(.left, .top); s.textJustify()
            s.drawText(text, in: rect)
        }
        let count = try ask { s in s.textFont(font); s.textSize(size); return s.drawer.wrappedLines(text, rect.width).lines.count }
        let step = try ask { s in s.textFont(font); s.textSize(size); return s.textLeading() }
        #expect(count >= 3)
        for line in 0..<count {
            let y0 = Int(rect.y + Double(line) * step), y1 = Int(rect.y + Double(line + 1) * step)
            var x0 = Int.max, x1 = -1
            for y in y0..<min(y1, p.height) { for x in 0..<p.width where p.gray(x, y) < 128 { x0 = min(x0, x); x1 = max(x1, x) } }
            #expect(Double(x0) - rect.x < 0.12 * size, "line \(line) starts at \(x0)")
            if line < count - 1 {
                #expect(rect.x + rect.width - Double(x1) < 0.12 * size && Double(x1) <= rect.x + rect.width + 1, "line \(line) ends at \(x1), the box at \(rect.x + rect.width)")
            } else {
                #expect(rect.x + rect.width - Double(x1) > size, "the last line was stretched to \(x1)")
            }
        }
    }

    /// A line that holds one word is not letter-spaced: justification opens
    /// the spaces between words, and a line with none keeps its width.
    @Test func aOneWordLineIsNotLetterSpaced() throws {
        let font = try helvetica
        let text = "incomprehensibilities are fun to spell out"
        let natural = try ask { s in s.textFont(font); s.textSize(30); return s.textWidth("incomprehensibilities") }
        func end(justified: Bool) throws -> Int {
            let p = try render(side: 256, wide: 700) { s in
                s.fill(.black); s.noStroke(); s.textFont(font); s.textSize(30); s.textAlign(.left, .top)
                if justified { s.textJustify() }
                s.drawText(text, in: Rectangle(x: 50, y: 40, width: natural * 1.12, height: 200))
            }
            var x1 = -1
            for y in 40..<72 { for x in 0..<p.width where p.gray(x, y) < 128 { x1 = max(x1, x) } }
            return x1
        }
        let plain = try end(justified: false)
        try pinned("measured 2026-12-02: a short line is handed to the justifier whether or not it holds a space, so the one-word first line is letter-spaced out to the box: its ink ends at 359 where the word ends at 326") {
            let stretched = try end(justified: true)
            #expect(abs(stretched - plain) <= 1, "justified, the word ends at \(stretched), on its own at \(plain)")
        }
    }

    // MARK: Text along a path, text as geometry

    /// Text along a closed path runs onto the side that closes it.
    @Test func textAlongAClosedPathRunsOntoTheClosingSide() throws {
        let font = try helvetica
        func closingSide(closed: Bool) throws -> Int {
            let p = try render(side: 400) { s in
                s.fill(.black); s.noStroke(); s.textFont(font); s.textSize(20)
                var path = Path()
                path.move(to: Vector2(100, 100)); path.line(to: Vector2(300, 100)); path.line(to: Vector2(300, 300)); path.line(to: Vector2(100, 300))
                if closed { path.close() } else { path.line(to: Vector2(100, 100)) }
                s.drawText(String(repeating: "HAMBURGEFONTS ", count: 8), along: path)
            }
            var count = 0
            for y in 120..<280 { for x in 60..<140 where p.gray(x, y) < 128 { count += 1 } }
            return count
        }
        let open = try closingSide(closed: false)
        #expect(open > 300, "the probe missed the fourth side")
        try pinned("measured 2026-12-02: the path's length is read from its points, and close() adds none, so text along a closed square stops at the last corner: no ink on the closing side, where the same square drawn back to its start by hand carries 471 pixels of it") {
            let closed = try closingSide(closed: true)
            #expect(closed > open / 2, "the closing side carries \(closed) pixels of ink")
        }
    }

    /// The shapes of a word are the word: their area, by the shoelace sum, is
    /// the ink the word lays down.
    @Test func theShapesOfAWordCoverWhatTheWordCovers() throws {
        let font = try helvetica
        var shapes: [Shape] = []
        let p = try render(side: 512) { s in
            s.fill(.black); s.noStroke(); s.textFont(font); s.textSize(160)
            shapes = s.textToShapes("Bog", 40, 320)
            s.drawText("Bog", 40, 320)
        }
        var area = 0.0
        for shape in shapes {
            for contour in shape.contours {
                let points = contour.points
                var signed = 0.0
                for i in points.indices { let a = points[i], b = points[(i + 1) % points.count]; signed += (a.x * b.y - b.x * a.y) / 2 }
                area += signed
            }
        }
        // Holes are wound the other way, so the signed sum is the covered area.
        #expect(abs(abs(area) / inkSum(p) - 1) < 0.01, "the shapes enclose \(abs(area)), the word lays \(inkSum(p))")
    }

    /// Solid type encloses its outline's area times its depth.
    @Test func solidTypeEnclosesItsOutlineTimesItsDepth() throws {
        let string = "Bog8&"
        let mesh = Mesh.text(string, font: .systemMedium, size: 1, depth: 0.25)
        var volume = 0.0
        for t in stride(from: 0, to: mesh.indices.count - 2, by: 3) {
            let a = mesh.positions[Int(mesh.indices[t])], b = mesh.positions[Int(mesh.indices[t + 1])], c = mesh.positions[Int(mesh.indices[t + 2])]
            volume += (a.x * (b.y * c.z - b.z * c.y) - a.y * (b.x * c.z - b.z * c.x) + a.z * (b.x * c.y - b.y * c.x)) / 6
        }
        let area = string.reduce(0.0) { $0 + outlineArea($1, OutlineFont.systemMedium.ctFont) }
        #expect(abs(volume) > 0.2, "the probe built no solid")
        try pinned("measured 2026-12-02: the solid of \"Bog8&\" holds 2.6% less than its outlines' area times its depth (0.2392 against 0.2457), the chords of the cut outline again") {
            #expect(abs(abs(volume) / (area * 0.25) - 1) < 0.01, "the solid holds \(abs(volume)), its outlines times its depth \(area * 0.25)")
        }
    }

    // MARK: Emoji

    /// An emoji is the font's own picture: the fill and the tint leave it alone.
    @Test func anEmojiTakesNeitherFillNorTint() throws {
        func frame(_ state: @escaping @MainActor (Sketch) -> Void) throws -> Pixels {
            try render { s in s.textFont(.system); s.textSize(120); state(s); s.drawText("\u{1F600}", 60, 180) }
        }
        let plain = try frame { _ in }
        let face = try #require(box(plain) { r, g, b in r < 240 || g < 240 || b < 240 })
        #expect(face.count > 5_000)
        #expect(differing(try frame { $0.fill(.blue) }, plain) == 0)
        try pinned("measured 2026-12-02: the picture is drawn as an image, so tint(.red) recolors it (9,390 pixels change) and noFill() hides it, and with no fill and a stroke it is drawn in outline mode and missing in atlas mode") {
            let tinted = try frame { $0.tint(.red) }
            #expect(differing(tinted, plain) == 0, "a tint changes \(differing(tinted, plain)) pixels")
            let unfilled = try frame { $0.noFill() }
            #expect(differing(unfilled, plain) == 0)
            let atlas = try frame { $0.textMode(.atlas); $0.noFill(); $0.stroke(.black) }
            let outline = try frame { $0.noFill(); $0.stroke(.black) }
            #expect(differing(atlas, outline) == 0)
        }
    }

    /// An emoji is the size the font draws it, where the font puts it.
    @Test(arguments: [24.0, 100, 160])
    func anEmojiIsTheSizeTheFontDrawsIt(size: Double) throws {
        func colored(_ r: Int, _ g: Int, _ b: Int) -> Bool { r < 235 || g < 235 || b < 235 }
        let drawn = try #require(box(try render { s in s.textFont(.system); s.textSize(size); s.drawText("\u{1F600}", 40, 200) }, where: colored))
        // The oracle: Core Text drawing the same glyph of the color font at the size.
        let context = try #require(CGContext(data: nil, width: 256, height: 256, bitsPerComponent: 8, bytesPerRow: 1024,
                                             space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1)); context.fill(CGRect(x: 0, y: 0, width: 256, height: 256))
        let emoji = CTFontCreateWithName("AppleColorEmoji" as CFString, CGFloat(size), nil)
        var units = Array("\u{1F600}".utf16)
        var glyphs = [CGGlyph](repeating: 0, count: units.count)
        CTFontGetGlyphsForCharacters(emoji, &units, &glyphs, units.count)
        var at = CGPoint(x: 40, y: 256 - 200)
        CTFontDrawGlyphs(emoji, glyphs, &at, 1, context)
        let image = try #require(context.makeImage())
        let expected = try #require(box(Pixels(image), where: colored))
        try pinned("measured 2026-12-02: the picture's box is measured at one point, where the color font's metrics are another size's, so at 100 points the emoji is 93 across where the font draws it 100 and starts 7 to the right, and at 160 it is 147 across, 12 to the right; at 24 the two agree", when: size > 30) {
            #expect(abs(drawn.width - expected.width) <= 2 && abs(drawn.x0 - expected.x0) <= 2, "\(drawn.width) across from \(drawn.x0), the font draws it \(expected.width) across from \(expected.x0)")
        }
    }

    /// Stamping a run glyph by glyph stamps every picture the run holds.
    @Test func everyPictureOfAPieceIsStamped() throws {
        let text = "\u{1F600}\u{200D}\u{1F600}"
        func colored(_ p: Pixels) -> Int { box(p) { r, g, b in r < 240 || g < 240 || b < 240 }?.count ?? 0 }
        let plain = colored(try render(side: 256, wide: 512) { s in s.textFont(.system); s.textSize(100); s.drawText(text, 40, 160) })
        let stamped = colored(try render(side: 256, wide: 512) { s in s.textFont(.system); s.textSize(100); s.drawText(text, 40, 160, perGlyph: { $0.draw() }) })
        #expect(plain > 10_000, "two faces joined by a joiner that makes no sequence are two pictures")
        try pinned("measured 2026-12-02: a piece holds one picture, and a second one in the same piece overwrites it, so two faces joined by a zero-width joiner are stamped as one: 6,578 colored pixels where the plain run draws 13,163") {
            #expect(abs(stamped - plain) < plain / 50)
        }
    }

    // MARK: The bitmap font

    /// One glyph record of a BDF file, read by a second reader.
    private struct BDFGlyph { var advance = 0, width = 0, lit = 0 }

    private func readBDF(_ text: String) -> (glyphs: [Character: BDFGlyph], ascent: Int, descent: Int) {
        var glyphs: [Character: BDFGlyph] = [:]
        var ascent = 0, descent = 0
        var current = BDFGlyph(), encoding = -1, rowsLeft = 0, inBitmap = false
        for line in text.split(separator: "\n") {
            let fields = line.split(separator: " ")
            guard let key = fields.first else { continue }
            if inBitmap, key != "ENDCHAR" {
                let hex = line.trimmingCharacters(in: .whitespaces)
                if rowsLeft > 0, let value = UInt64(hex, radix: 16) {
                    // A row is padded to whole bytes on the right; only the leftmost `width` bits are the glyph's.
                    current.lit += (value >> UInt64(max(0, hex.count * 4 - current.width))).nonzeroBitCount
                    rowsLeft -= 1
                }
                continue
            }
            switch key {
            case "FONT_ASCENT": ascent = Int(fields[1]) ?? 0
            case "FONT_DESCENT": descent = Int(fields[1]) ?? 0
            case "STARTCHAR": current = BDFGlyph(); encoding = -1
            case "ENCODING": encoding = Int(fields[1]) ?? -1
            case "DWIDTH": current.advance = Int(fields[1]) ?? 0
            case "BBX": current.width = Int(fields[1]) ?? 0; rowsLeft = Int(fields[2]) ?? 0
            case "BITMAP": inBitmap = true
            case "ENDCHAR":
                inBitmap = false
                if encoding >= 0, let scalar = Unicode.Scalar(encoding) { glyphs[Character(scalar)] = current }
            default: break
            }
        }
        return (glyphs, ascent, descent)
    }

    /// The bitmap font's advances and pixels are its file's: every glyph moves
    /// the pen by the file's own advance and lights the bits the file sets.
    @Test func theBitmapFontIsItsFile() throws {
        let text = try String(contentsOf: try #require(OllinResources.bundle.url(forResource: "cozette", withExtension: "bdf")), encoding: .utf8)
        let file = readBDF(text)
        let font = BitmapFont.builtIn
        #expect(file.glyphs.count > 5_000)
        var wrong: [Character] = []
        for (character, record) in file.glyphs {
            guard let glyph = font.glyph(for: character) else { wrong.append(character); continue }
            var lit = 0
            for row in 0..<glyph.height { for column in 0..<glyph.width where glyph.isSet(column, row) { lit += 1 } }
            if glyph.advance != record.advance || lit != record.lit { wrong.append(character) }
        }
        #expect(wrong.isEmpty, "\(wrong.count) glyphs differ from the file, the first \(wrong.prefix(8))")
    }

    /// The bitmap font's anchors are its file's metrics: the baseline, the
    /// descent line, and the middle of the line stand where the file says.
    @Test func theBitmapFontsAnchorsAreItsFilesMetrics() throws {
        let text = try String(contentsOf: try #require(OllinResources.bundle.url(forResource: "cozette", withExtension: "bdf")), encoding: .utf8)
        let file = readBDF(text)
        let font = BitmapFont.builtIn
        let size = 70.0, module = size / Double(font.pixelHeight), y = 250.0
        func frame(_ string: String, _ vertical: VerticalTextAlign, _ horizontal: HorizontalTextAlign = .left) throws -> Box {
            try ink(try render(side: 512) { s in s.fill(.black); s.noStroke(); s.textFont(font); s.textSize(size); s.textAlign(horizontal, vertical); s.drawText(string, 256, y) })
        }
        // An H stands on the baseline, and right-aligned text ends on its anchor.
        #expect(abs(Double(try frame("H", .baseline).y1 + 1) - y) <= 1)
        #expect(abs(Double(try frame("HH", .baseline, .right).x1 + 1) - 256) <= 1)
        let descent = Double(file.descent) * module, ascent = Double(file.ascent) * module
        try pinned("measured 2026-12-02: the block's height is taken as the capital's seven rows where the line is thirteen, so at size 70 `.bottom` leaves a g 60 points below its anchor and an H's foot 29 below, `.middle` centers an H 24 points low, textDescent() answers -30 where the file's descent is 30, and textBounds of \"Hg\" misses the descender and 60 points of the body") {
            #expect(Double(try frame("Hg", .bottom).y1 + 1) <= y + 1, "nothing hangs below a bottom anchor")
            #expect(abs(Double(try frame("H", .bottom).y1 + 1) - (y - descent)) <= 1)
            let middle = try frame("H", .middle)
            #expect(abs(Double(middle.y1 + 1) - (y + (ascent - descent) / 2)) <= 1, "the baseline of a middle-anchored line")
            #expect(abs(try ask { s in s.textFont(font); s.textSize(size); return s.textDescent() } - descent) < 0.01)
            let bounds = try ask { s in s.textFont(font); s.textSize(size); return s.textBounds("Hg", 256, y) }
            let drawn = try frame("Hg", .baseline)
            #expect(bounds.y <= Double(drawn.y0) && bounds.y + bounds.height >= Double(drawn.y1), "the bounds hold the ink")
        }
    }

    /// A capital of the bitmap font is as tall as the text size.
    @Test func aBitmapCapitalIsAsTallAsTheTextSize() throws {
        let b = try ink(try render(side: 512) { s in s.fill(.black); s.noStroke(); s.textFont(BitmapFont.builtIn); s.textSize(140); s.drawText("H", 100, 300) })
        try pinned("measured 2026-12-02: the size is divided by the file's CAP_HEIGHT of 7 rows and its H is 8 rows tall, so at textSize(140) a capital is 160 tall (and a line 260)") {
            #expect(abs(b.height - 140) <= 2, "an H at 140 is \(b.height) tall")
        }
    }

    /// Translucent bitmap text is one coat of ink.
    @Test func translucentBitmapTextIsOneCoat() throws {
        let probe = Probe()
        probe.body = { s in s.fill(Color.black.withAlpha(0.5)); s.noStroke(); s.textFont(BitmapFont.builtIn); s.textSize(70); s.drawText("H", 60, 180) }
        let read = InkProbe(try OllinApp.image(of: probe), inkDarkerThan: 250)
        #expect(read.coatArea > 500)
        try pinned("measured 2026-12-02: each lit pixel is its own square with a soft edge outside it, and a neighbor's edge lands on the next square, so a half-clear H carries 360 pixels of a second coat along its seams") {
            #expect(read.paintedTwice == 0)
        }
    }

    /// A bitmap glyph is the same glyph on every route: stamped glyph by glyph
    /// and drawn back from its shapes, it covers what the plain run covers.
    @Test func aBitmapGlyphIsTheSameOnEveryRoute() throws {
        let font = BitmapFont.builtIn
        func frame(_ per: Bool) throws -> Pixels {
            try render(side: 512) { s in
                s.fill(.black); s.noStroke(); s.textFont(font); s.textSize(70)
                if per { s.drawText("A.", 100, 250, perGlyph: { $0.draw() }) } else { s.drawText("A.", 100, 250) }
            }
        }
        try pinned("measured 2026-12-02: stamped glyph by glyph the pixels go through the shape path where the plain run draws them as squares, and 524 pixels differ by more than 8 levels with no stroke set (1,388 with one, since the stamped route outlines every square)") {
            let stamped = try frame(true), plain = try frame(false)
            #expect(differing(stamped, plain) < 50, "\(differing(stamped, plain)) pixels differ")
        }
        // Two full blocks: 13 rows of 7 columns each, the second starting 6 columns on.
        let shapes = inkSum(try render(side: 512) { s in s.fill(.black); s.noStroke(); s.textFont(font); s.textSize(70); for shape in s.textToShapes("\u{2588}\u{2588}", 100, 250) { s.drawShape(shape) } })
        try pinned("measured 2026-12-02: the squares of a string are one even-odd shape, and where two glyphs overlap (a block is 7 wide and advances 6) the doubled squares cancel: the shapes of two full blocks cover 15,600 where 13 by 13 modules are 16,900, a slit one module wide") {
            #expect(abs(shapes / 16_900 - 1) < 0.02)
        }
    }

    /// A wide bitmap cell keeps every pixel.
    @Test func aWideBitmapCellKeepsEveryPixel() throws {
        let font = BitmapFont(grid: ["A": [String(repeating: "#", count: 40)]])
        let glyph = try #require(font.glyph(for: "A"))
        try pinned("measured 2026-12-02: a row is 32 bits, so a 40-pixel row keeps 32 and the left 8 are lost without a word") {
            #expect((0..<40).filter { glyph.isSet($0, 0) }.count == 40)
        }
    }

    // MARK: The stroke font, and a picture as glyphs

    /// Top-anchored stroke text stays under its anchor: no glyph rises above
    /// `y` by more than half the stroke.
    @Test func theStrokeFontsTopIsItsTallestGlyph() throws {
        func top(_ string: String) throws -> Int {
            try ink(try render(side: 512) { s in
                s.stroke(.black); s.strokeWeight(2); s.noFill(); s.textFont(StrokeFont.builtIn); s.textSize(140); s.textAlign(.left, .top)
                s.drawText(string, 100, 150)
            }).y0
        }
        #expect(try top("H") >= 148)
        try pinned("measured 2026-12-02: the ascent is fixed at 21 units, the capitals' height, and a bracket reaches 25, so with `.top` at y = 150 and size 140 the ink of \"(a)\" starts at 129, and textBounds does not hold it") {
            let bracket = try top("(a)")
            #expect(bracket >= 148, "the bracket's ink starts at \(bracket)")
        }
    }

    /// A mosaic's glyph stays in its cell.
    @Test func aMosaicGlyphStaysInItsCell() throws {
        let white = Image(width: 4, height: 2, color: .white)
        let cells = Rectangle(x: 100, y: 100, width: 200, height: 100)
        let p = try render(side: 400, paper: .black) { s in
            s.fill(.white); s.noStroke(); s.textFont(BitmapFont.builtIn)
            s.drawGlyphMosaic(white, columns: 2, characters: GlyphSet.blocks, in: cells, glyphScale: 1)
        }
        let lit = try #require(box(p) { r, _, _ in r > 128 })
        #expect(lit.x0 >= 99 && lit.x1 <= 300)
        try pinned("measured 2026-12-02: a glyph is sized so its capital fills the cell, and a full block is thirteen rows where a capital is seven, so the blocks of a row of 100-point cells run from the row's top at 100 down to 286, where the row ends at 200") {
            #expect(lit.y0 >= 99 && lit.y1 <= 201, "the row's ink runs from \(lit.y0) to \(lit.y1)")
        }
    }

    /// A mosaic's ramp follows the active font: the brightest cell takes the
    /// densest glyph of the font in use.
    @Test func theMosaicRampFollowsTheActiveFont() throws {
        let white = Image(width: 4, height: 4, color: .white)
        let first = BitmapFont(grid: ["x": ["##", "##"], "y": ["#.", ".."]])
        let second = BitmapFont(grid: ["x": ["#.", ".."], "y": ["##", "##"]])
        let picks = try ask { s -> [Character?] in
            s.textFont(first); let a = s.glyphMosaic(of: white, columns: 1, characters: "xy").first?.character
            s.textFont(second); let b = s.glyphMosaic(of: white, columns: 1, characters: "xy").first?.character
            return [a, b]
        }
        #expect(picks[0] == "x")
        try pinned("measured 2026-12-02: the ramp is remembered under a key of the font's height and glyph count, so a second font of the same shape is given the first one's order, and its brightest cell takes its sparsest glyph") {
            #expect(picks[1] == "y")
        }
    }
}
