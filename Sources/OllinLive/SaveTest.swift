import Foundation
import Ollin
import OllinRuntime

/// `swift run OllinLive --savetest`: the whole parameter-write-back loop, headless.
///
/// It writes a sketch, compiles and loads it, turns parameters the way the inspector
/// does, writes those values into the `@Param` lines they came from, and then
/// compiles the file again and reads the parameters of a *fresh* sketch, with
/// nothing restored into it. That last step is the part no unit test can prove:
/// the text the rewriter produced has to compile, and the values have to arrive
/// as the sketch's own defaults.
///
/// No window and no render: nothing here draws.
enum SaveTest {
    @MainActor
    static func run() -> Never {
        let dir = (NSTemporaryDirectory() as NSString).appendingPathComponent("OllinLive-savetest")
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        let file = (dir as NSString).appendingPathComponent("Sketch.swift")

        let source = """
        import Ollin

        /// A value the sketch works out for itself, which no parameter may overwrite.
        let houseRadius = 90.0

        enum Style: String, CaseIterable, ParamOption { case dots, rings, meshLines }

        final class SaveTestSketch: Sketch {
            @Param(0...200) var radius = 120.0            // tuned by eye
            @Param(1...12) var rings = 5
            @Param var filled = true
            @Param var tint: Color = .purple
            @Param var style: Style = .dots
            @Param(x: 0...600, y: 0...600) var anchor = Vector2(300, 300)
            @Param(0...100) var margins = Insets.all(20)
            @Param(in: 0...50) var sizes = 5.0...20.0
            @Param var caption = "hello"
            @Param(count: 1...6) var inks = Palette(.red, .white)
            @Param var falloff = ResponseCurve([(0, 1), (1, 0)])
            @Param(0...1) var accents = [1, 0.2, 0.6, 0.2]
            @Param(0...12) var notes = [0, 3, 7, 10]
            @Param(0...200) var borrowed = houseRadius
            @Param(0...600) var half = 600.0 / 2

            override var canvasSize: CanvasSize { .square(600) }

            override func draw() {
                background(.white)
                fill(tint)
                drawCircle(anchor.x, anchor.y, radius)
            }
        }
        """
        try! source.write(toFile: file, atomically: true, encoding: .utf8)

        func load() -> Sketch {
            switch SketchLoader(sketchPath: file).load() {
            case .success(let sketch): return sketch
            case .failure(let error): fail("the sketch would not compile: \(error)")
            }
        }

        print("OllinLive savetest: compile the sketch and change its parameters …")
        let running = load()
        var handles: [String: ParamHandle] = [:]
        for handle in running.parameters() { handles[handle.name] = handle }
        check(handles.count == 15, "expected 15 parameters, got \(handles.count)")

        /// Adjust one parameter through its typed control, which is what an inspector
        /// row does, and hand back what the host would have recorded.
        func turn(_ name: String, _ change: (ParamControl) -> Void) -> (name: String, stored: ParamStored) {
            guard let handle = handles[name] else { fail("no parameter named \(name)") }
            change(handle.control)
            return (name, handle.param.stored)
        }

        var tuned: [(name: String, stored: ParamStored)] = []
        tuned.append(turn("radius") { if case .slider(let c) = $0 { c.write(86.5) } })
        tuned.append(turn("rings") { if case .stepper(let c) = $0 { c.write(9) } })
        tuned.append(turn("filled") { if case .toggle(let c) = $0 { c.write(false) } })
        tuned.append(turn("tint") { if case .colorWell(let c) = $0 { c.write(Color(red: 0.2, green: 0.4, blue: 0.6)) } })
        tuned.append(turn("style") { if case .menu(let c) = $0 { c.write(2) } })
        tuned.append(turn("anchor") { if case .vector(let c) = $0 { c.write(Vector2(120, 480.5)) } })
        tuned.append(turn("margins") { if case .insets(let c) = $0 { c.write(Insets(top: 4, right: 8, bottom: 12, left: 16)) } })
        tuned.append(turn("sizes") { if case .range(let c) = $0 { c.write(12...34) } })
        tuned.append(turn("inks") { if case .swatches(let c) = $0 {
            c.write([.init(position: 0, color: .black), .init(position: 1, color: .orange)])
        } })
        let shaped = [Vector2(0, 1), Vector2(0.25, 0.875), Vector2(0.6, 0.3), Vector2(1, 0)]
        tuned.append(turn("falloff") { if case .graph(let c) = $0 { c.write(shaped) } })
        tuned.append(turn("accents") { if case .bars(let c) = $0 { c.write([1, 0.25, 0.5, 0]) } })
        tuned.append(turn("notes") { if case .bars(let c) = $0 { c.write([0, 4, 7, 11]) } })
        // The two that cannot be written: one names a value the sketch works
        // out, the other is arithmetic.
        tuned.append(turn("borrowed") { if case .slider(let c) = $0 { c.write(150) } })
        tuned.append(turn("half") { if case .slider(let c) = $0 { c.write(200) } })

        print("OllinLive savetest: write them into the @Param lines …")
        let text = try! String(contentsOfFile: file, encoding: .utf8)
        let result = ParamWrite.writing(text, values: tuned)
        check(result.written.count == 12,
              "expected 12 parameters written, got \(result.written): \(result.refused)")
        check(result.refused.map(\.name).sorted() == ["borrowed", "half"],
              "the refusals should be borrowed and half, not \(result.refused.map(\.name))")
        check(result.refused.contains { $0.reason == .computed("houseRadius") },
              "the refusal should name what stands there: \(result.refused)")
        check(result.text.contains("// tuned by eye"), "the author's comment did not survive")
        check(result.text.contains("@Param(0...200) var borrowed = houseRadius"),
              "a refused parameter's line must be left exactly as it was")
        check(result.text.contains(#"var caption = "hello""#),
              "a parameter nobody changed must be left alone")
        try! result.text.write(toFile: file, atomically: true, encoding: .utf8)

        print("OllinLive savetest: compile it again and read a fresh sketch's parameters …")
        // Nothing is restored into this one: every value below is what the text
        // now declares.
        var fresh: [String: ParamHandle] = [:]
        for handle in load().parameters() { fresh[handle.name] = handle }

        func stored(_ name: String) -> ParamStored {
            guard let handle = fresh[name] else { fail("no parameter named \(name) after the reload") }
            return handle.param.stored
        }
        check(stored("radius") == .number(86.5), "radius came back as \(stored("radius"))")
        check(stored("rings") == .number(9), "rings came back as \(stored("rings"))")
        check(stored("filled") == .boolean(false), "filled came back as \(stored("filled"))")
        check(stored("style") == .option("meshLines"), "style came back as \(stored("style"))")
        check(stored("anchor") == .vector(x: 120, y: 480.5), "anchor came back as \(stored("anchor"))")
        check(stored("margins") == .insets(top: 4, right: 8, bottom: 12, left: 16),
              "margins came back as \(stored("margins"))")
        check(stored("sizes") == .range(lower: 12, upper: 34), "sizes came back as \(stored("sizes"))")
        check(stored("caption") == .text("hello"), "an untouched parameter changed: \(stored("caption"))")
        // A color is written to four decimals, finer than one channel step.
        guard case .color(let red, let green, let blue, _) = stored("tint") else {
            fail("tint is not a color any more")
        }
        check(abs(red - 0.2) < 0.001 && abs(green - 0.4) < 0.001 && abs(blue - 0.6) < 0.001,
              "tint came back as \(red), \(green), \(blue)")
        guard case .colors(let stops, _) = stored("inks") else { fail("inks is not a strip any more") }
        check(stops.count == 2 && stops[0].red == 0 && stops[1].green > 0.5,
              "the strip came back as \(stops)")
        check(stored("falloff") == .curve(shaped), "the curve came back as \(stored("falloff"))")
        check(stored("accents") == .numbers([1, 0.25, 0.5, 0]), "the list came back as \(stored("accents"))")
        check(stored("notes") == .numbers([0, 4, 7, 11]), "the whole list came back as \(stored("notes"))")
        guard let notes = fresh["notes"], case .bars(let bars) = notes.control, bars.step == 1 else {
            fail("the whole list is not a row of whole steps any more")
        }
        // The two refusals stand exactly where the author left them.
        check(stored("borrowed") == .number(90), "a refused parameter moved: \(stored("borrowed"))")
        check(stored("half") == .number(300), "a refused parameter moved: \(stored("half"))")

        hardCases(in: dir)
        everyMenuChoice(in: dir)
        throughTheSession(in: dir)

        print("OllinLive savetest: PASS: 12 parameters were written into the file, the file still "
            + "compiles, a fresh sketch carries them as its own defaults, and the two that "
            + "are worked out were named rather than overwritten; the spellings a scanner can "
            + "misread compile and read back; every choice of every built-in menu and option is "
            + "written as a member that exists; and a save through the live session writes a link's "
            + "target, keeps a byte-order mark and the sketch that is running, writes a number as "
            + "itself, leaves an edited line no build has read alone twice, and refuses a read-only file.")
        exit(0)
    }

    // MARK: The spellings a scanner can misread

    /// Declarations a person writes that a scanner of bytes can misread: each
    /// is turned through its own control, written, compiled, and read back
    /// off a fresh sketch. A check of the text cannot say a member exists or
    /// a line compiles, so this one always compiles what it wrote.
    @MainActor
    private static func hardCases(in dir: String) {
        print("OllinLive savetest: the spellings a scanner can misread …")
        let folder = (dir as NSString).appendingPathComponent("hard")
        try? FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        let file = (folder as NSString).appendingPathComponent("Sketch.swift")
        let source = """
        import Ollin

        struct Opacity: ParamValue {
            var fraction: Double
            init(_ fraction: Double) { self.fraction = fraction }
            typealias Constraints = ParamNumericConstraints<Double>
            static func clamped(_ value: Opacity, by constraints: Constraints) -> Opacity {
                Opacity(Double.clamped(value.fraction, by: constraints))
            }
            static func stored(_ value: Opacity) -> ParamStored { .number(value.fraction) }
            static func restored(_ stored: ParamStored) -> Opacity? {
                guard case .number(let fraction) = stored else { return nil }
                return Opacity(fraction)
            }
            static func control(for param: Param<Opacity>) -> ParamControl {
                .slider(.init(range: param.constraints.range, step: param.constraints.step,
                              read: { param.wrappedValue.fraction },
                              write: { param.wrappedValue = Opacity($0) }))
            }
        }

        /// Half of what it is given: a call that does not hold its literal.
        struct Share: ParamValue {
            var fraction: Double
            init(percent: Double) { fraction = percent / 100 }
            init(_ percent: Double) { fraction = percent / 100 }
            typealias Constraints = ParamNumericConstraints<Double>
            static func clamped(_ value: Share, by constraints: Constraints) -> Share {
                Share(Double.clamped(value.fraction, by: constraints) * 100)
            }
            static func stored(_ value: Share) -> ParamStored { .number(value.fraction) }
            static func restored(_ stored: ParamStored) -> Share? {
                guard case .number(let fraction) = stored else { return nil }
                return Share(fraction * 100)
            }
            static func control(for param: Param<Share>) -> ParamControl {
                .slider(.init(range: param.constraints.range, step: param.constraints.step,
                              read: { param.wrappedValue.fraction },
                              write: { param.wrappedValue = Share($0 * 100) }))
            }
        }

        enum Look { enum Style: String, CaseIterable, ParamOption { case one, two } }

        final class SaveTestHard: Sketch {
            @Param var length: NoteLength = .quarter
            @Param var sheet: PaperSize = .a4
            @Param var style = Look.Style.one
            @Param(in: -10...10) var band = 1.0...2.0
            @Param(-10...10) var tight=3.0
            @Param(0...10) var steps: [Int] = [1, // first.
                                               2]
            @Param(0...1) private(set) var hidden = 0.5
            @Param(0...9) var watched = 3 {
                didSet { changes += 1 }
            }
            var changes = 0
            @Param var tint = Color.red
                .withAlpha(0.5)
            @Param(constraints: .init(range: 0...1)) var veil: Opacity = .init(0.5)
            @Param(constraints: .init(range: 0...1)) var share = Share(50)
            @Param(0...200) var beat: Tempo = .init(120, beatsPerBar: 3)
            @Param(0...0.01) var eps = 1e-3
            @Param var note = "a"
            @Param(0...100) var half = 20.0 /* diameter */ / 2

            override var canvasSize: CanvasSize { .square(600) }
            override func draw() { background(.white) }
        }
        """
        try! source.write(toFile: file, atomically: true, encoding: .utf8)
        func load() -> Sketch {
            switch SketchLoader(sketchPath: file).load() {
            case .success(let sketch): return sketch
            case .failure(let error): fail("the hard-cases sketch would not compile: \(error)")
            }
        }
        let running = load()
        var handles: [String: ParamHandle] = [:]
        for handle in running.parameters() { handles[handle.name] = handle }

        func turn(_ name: String, _ change: (ParamControl) -> Void) -> ParamWrite.Value {
            guard let handle = handles[name] else { fail("no parameter named \(name)") }
            change(handle.control)
            return ParamWrite.Value(handle)
        }
        func choose(_ name: String, _ option: String) -> ParamWrite.Value {
            turn(name) { control in
                guard case .menu(let menu) = control,
                      let index = menu.options.firstIndex(of: option) else {
                    fail("\(name) has no menu choice reading \(option)")
                }
                menu.write(index)
            }
        }
        var tuned: [ParamWrite.Value] = []
        tuned.append(choose("length", "Dotted Quarter"))
        tuned.append(choose("sheet", "Letter"))
        tuned.append(choose("style", "Two"))
        tuned.append(turn("band") { if case .range(let c) = $0 { c.write(-5 ... -2) } })
        tuned.append(turn("tight") { if case .slider(let c) = $0 { c.write(-1.5) } })
        tuned.append(turn("steps") { if case .bars(let c) = $0 { c.write([2, 3]) } })
        tuned.append(turn("hidden") { if case .slider(let c) = $0 { c.write(0.25) } })
        tuned.append(turn("watched") { if case .stepper(let c) = $0 { c.write(4) } })
        tuned.append(turn("tint") { if case .colorWell(let c) = $0 {
            c.write(Color(red: 0, green: 1, blue: 0, alpha: 0.75))
        } })
        tuned.append(turn("veil") { if case .slider(let c) = $0 { c.write(0.75) } })
        tuned.append(turn("share") { if case .slider(let c) = $0 { c.write(0.75) } })
        tuned.append(turn("beat") { if case .slider(let c) = $0 { c.write(96) } })
        tuned.append(turn("eps") { if case .slider(let c) = $0 { c.write(0.002) } })
        tuned.append(turn("note") { if case .text(let c) = $0 { c.write("b\r\nc \"d\"") } })
        tuned.append(turn("half") { if case .slider(let c) = $0 { c.write(16) } })

        let result = ParamWrite.writing(source, values: tuned)
        let refusedNames = result.refused.map(\.name).sorted()
        check(refusedNames == ["beat", "half", "share"],
              "the refusals should be beat, half and share, not \(result.refused)")
        check(result.written.count == 12, "expected 12 written, got \(result.written)")
        for kept in ["@Param(constraints: .init(range: 0...1)) var share = Share(50)",
                     "@Param(0...200) var beat: Tempo = .init(120, beatsPerBar: 3)",
                     "@Param(0...100) var half = 20.0 /* diameter */ / 2",
                     "didSet { changes += 1 }", "// first."] {
            check(result.text.contains(kept), "this should have been left as written: \(kept)")
        }
        check(!result.text.contains(".withAlpha(0.5)"),
              "the rest of a value that went on past its first line is still there")
        try! result.text.write(toFile: file, atomically: true, encoding: .utf8)

        var fresh: [String: ParamHandle] = [:]
        for handle in load().parameters() { fresh[handle.name] = handle }
        func stored(_ name: String) -> ParamStored {
            guard let handle = fresh[name] else { fail("no parameter named \(name) after the reload") }
            return handle.param.stored
        }
        check(stored("length") == .option("dottedQuarter"), "length came back as \(stored("length"))")
        check(stored("sheet") == .option("letter"), "sheet came back as \(stored("sheet"))")
        check(stored("style") == .option("two"), "style came back as \(stored("style"))")
        check(stored("band") == .range(lower: -5, upper: -2), "band came back as \(stored("band"))")
        check(stored("tight") == .number(-1.5), "tight came back as \(stored("tight"))")
        check(stored("steps") == .numbers([2, 3]), "steps came back as \(stored("steps"))")
        check(stored("hidden") == .number(0.25), "hidden came back as \(stored("hidden"))")
        check(stored("watched") == .number(4), "watched came back as \(stored("watched"))")
        check(stored("tint") == .color(red: 0, green: 1, blue: 0, alpha: 0.75),
              "tint came back as \(stored("tint"))")
        check(stored("veil") == .number(0.75), "veil came back as \(stored("veil"))")
        check(stored("eps") == .number(0.002), "eps came back as \(stored("eps"))")
        check(stored("note") == .text("b\r\nc \"d\""), "note came back as \(stored("note"))")
        // The three refusals stand where the author left them.
        check(stored("share") == .number(0.5), "a refused parameter moved: \(stored("share"))")
        check(stored("beat") == .number(120), "a refused parameter moved: \(stored("beat"))")
        check(stored("half") == .number(10), "a refused parameter moved: \(stored("half"))")
    }

    // MARK: Every choice of every built-in menu

    /// One parameter for every choice of every built-in menu type, each turned
    /// to its choice, written, compiled, and read back. A choice is written as
    /// a member after the type's dot, and nothing but the compiler can say the
    /// member exists.
    @MainActor
    private static func everyMenuChoice(in dir: String) {
        print("OllinLive savetest: every choice of every built-in menu …")
        let folder = (dir as NSString).appendingPathComponent("menus")
        try? FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        let file = (folder as NSString).appendingPathComponent("Sketch.swift")

        /// A menu as the sketch spells it: its type, each choice's name, and
        /// the member that holds each choice.
        typealias Menu = (type: String, names: [String], members: [String])
        func roster<T: ParamChoices>(_ type: T.Type, _ spelled: String) -> Menu {
            let names = T.paramChoices.map(\.name)
            return (spelled, names, names.map { T.paramChoiceMembers[$0] ?? $0 })
        }
        func cases<T: ParamOption>(_ type: T.Type, _ spelled: String) -> Menu {
            let names = T.allCases.map { String(describing: $0) }
            return (spelled, names, names)
        }
        // A frame rate's choices are named by how the rate is said (`23.976`),
        // which is no member, so it is refused by name rather than written and
        // is not on this list.
        let rosters: [Menu] = [
            roster(Material.self, "Ollin.Material"), roster(LightingPreset.self, "Ollin.LightingPreset"),
            roster(Easing.self, "Ollin.Easing"), roster(NoteLength.self, "Ollin.NoteLength"),
            roster(PaperSize.self, "Ollin.PaperSize"), roster(Ollin.Environment.self, "Ollin.Environment"),
            roster(Medium.self, "Ollin.Medium"), roster(Fog.self, "Ollin.Fog"),
            cases(BlendMode.self, "Ollin.BlendMode"), cases(StrokeCap.self, "Ollin.StrokeCap"),
            cases(StrokeJoin.self, "Ollin.StrokeJoin"), cases(StrokeUnits.self, "Ollin.StrokeUnits"),
            cases(Colormap.self, "Ollin.Colormap"), cases(Turmite.Preset.self, "Ollin.Turmite.Preset"),
            cases(RenderQuality.self, "Ollin.RenderQuality"), cases(WFCSymmetry.self, "Ollin.WFCSymmetry"),
            cases(RenderingIntent.self, "Ollin.RenderingIntent"),
            cases(ColorVision.Kind.self, "Ollin.ColorVision.Kind"),
            cases(SwarmChemistry.Competition.self, "Ollin.SwarmChemistry.Competition"),
            cases(TextDirection.self, "Ollin.TextDirection"),
        ]
        // The core's own menus. A satellite's options (the audio ones) are not
        // linked into this host, and are enums written by their case names
        // like these.
        var lines: [String] = []
        var expected: [(name: String, index: Int, choice: String)] = []
        for (menu, roster) in rosters.enumerated() {
            for (index, choice) in roster.names.enumerated() {
                let name = "p\(menu)x\(index)"
                // Declared on the choice after its own, so every save is a
                // change and none passes by writing what already stood there.
                let declared = roster.members[(index + 1) % roster.members.count]
                lines.append("    @Param var \(name): \(roster.type) = .\(declared)")
                expected.append((name, index, choice))
            }
        }
        let source = "import Ollin\n\nfinal class SaveTestMenus: Sketch {\n"
            + lines.joined(separator: "\n")
            + "\n    override var canvasSize: CanvasSize { .square(64) }\n"
            + "    override func draw() { background(.white) }\n}\n"
        try! source.write(toFile: file, atomically: true, encoding: .utf8)
        func load() -> Sketch {
            switch SketchLoader(sketchPath: file).load() {
            case .success(let sketch): return sketch
            case .failure(let error): fail("the menus sketch would not compile: \(error)")
            }
        }
        var handles: [String: ParamHandle] = [:]
        for handle in load().parameters() { handles[handle.name] = handle }
        var tuned: [ParamWrite.Value] = []
        for entry in expected {
            guard let handle = handles[entry.name], case .menu(let menu) = handle.control else {
                fail("no menu named \(entry.name)")
            }
            menu.write(entry.index)
            tuned.append(ParamWrite.Value(handle))
        }
        let result = ParamWrite.writing(source, values: tuned)
        check(result.refused.isEmpty, "a built-in choice was refused: \(result.refused)")
        check(result.written.count == expected.count,
              "expected \(expected.count) choices written, got \(result.written.count)")
        try! result.text.write(toFile: file, atomically: true, encoding: .utf8)
        // The compile is the proof: a member that does not exist stops it here.
        var fresh: [String: ParamHandle] = [:]
        for handle in load().parameters() { fresh[handle.name] = handle }
        for entry in expected {
            let stored = fresh[entry.name]?.param.stored
            check(stored == .option(entry.choice),
                  "\(entry.name) should read \(entry.choice) after the save, not \(String(describing: stored))")
        }
        print("OllinLive savetest: \(expected.count) choices of \(rosters.count) menus written and read back.")
    }

    // MARK: Through the live session

    /// The host's own half, with the session a window would hold and no
    /// window: a parameter is turned, recorded as the inspector records it, and
    /// saved through the button's action. The sketch stands behind a symbolic
    /// link and opens with a byte-order mark, the two things a plain write
    /// loses, and the last save is against a file marked read-only.
    @MainActor
    private static func throughTheSession(in dir: String) {
        print("OllinLive savetest: a save through the live session, behind a link …")
        let folder = (dir as NSString).appendingPathComponent("session-\(UUID().uuidString)")
        // The link and the file it points to stand in two folders side by
        // side, so the folder the link is in never sees the save: the session
        // has to be watching the file's own folder for the reload to come.
        let real = (folder as NSString).appendingPathComponent("real")
        let linked = (folder as NSString).appendingPathComponent("linked")
        try! FileManager.default.createDirectory(atPath: real, withIntermediateDirectories: true)
        try! FileManager.default.createDirectory(atPath: linked, withIntermediateDirectories: true)
        let target = (real as NSString).appendingPathComponent("Sketch.swift")
        let link = (linked as NSString).appendingPathComponent("Sketch.swift")
        let mark = Data([0xEF, 0xBB, 0xBF])
        let source = """
        import Ollin

        final class SaveTestLinked: Sketch {
            @Param(0...200) var radius = 120.0
            @Param(0...9) var count = 3
            override var canvasSize: CanvasSize { .square(64) }
            override func draw() { background(.white) }
        }

        """
        try! (mark + Data(source.utf8)).write(to: URL(fileURLWithPath: target))
        try! FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: "../real/Sketch.swift")

        let session = LiveSession(loader: SketchLoader(sketchPath: link), sketchPath: link,
                                  displayName: "Sketch.swift", keepClock: false)
        session.start()
        wait("the first compile") { session.core.isSettled && session.core.currentSketch != nil }
        if case .failed(let message) = session.core.phase { fail("the linked sketch did not compile: \(message)") }

        func turn(_ name: String, to value: Double) {
            guard let handle = session.core.params.first(where: { $0.name == name }) else {
                fail("the session lists no parameter named \(name)")
            }
            switch handle.control {
            case .slider(let slider): slider.write(value)
            case .stepper(let stepper): stepper.write(Int(value))
            default: fail("\(name) is not a number")
            }
            session.recordParam(name, handle.param.stored)      // what the inspector row reports
        }
        turn("radius", to: 86.5)
        check(session.core.tunedNames == ["radius"], "the turned parameter should be marked")
        let before = session.core.currentSketch
        let said = session.saveAction.perform() ?? ""
        check(said.hasPrefix("Saved 1 value into Sketch.swift."), "the save said: \(said)")
        check(session.core.tunedNames.isEmpty, "a written parameter should leave the tuned set")

        let attributes = try! FileManager.default.attributesOfItem(atPath: link)
        check(attributes[.type] as? FileAttributeType == .typeSymbolicLink,
              "the save replaced the symbolic link with a file")
        let bytes = try! Data(contentsOf: URL(fileURLWithPath: target))
        check(bytes.starts(with: mark), "the save took the byte-order mark off the file")
        let text = String(decoding: bytes.dropFirst(3), as: UTF8.self)
        check(text == source.replacingOccurrences(of: "var radius = 120.0", with: "var radius = 86.5"),
              "the link's target does not hold the saved text:\n\(text)")

        // The piece does not start over: the sketch on screen already holds
        // what was written, so its parameter declares the saved value and
        // nothing is rebuilt.
        func radius() -> (handle: ParamHandle, spelling: any ParamSourceSpelling) {
            guard let handle = session.core.params.first(where: { $0.name == "radius" }),
                  let spelling = handle.param as? any ParamSourceSpelling else {
                fail("the session lost its radius")
            }
            return (handle, spelling)
        }
        check(radius().spelling.declaredStored == .number(86.5),
              "the saved value should be the declared one, not \(radius().spelling.declaredStored)")

        // A second save on top of the first: the declaration it is written
        // into is the one the first save left, which is known.
        turn("radius", to: 90.25)
        let again = session.saveAction.perform() ?? ""
        check(again.hasPrefix("Saved 1 value into Sketch.swift."), "a second save said: \(again)")

        // A value with every digit a `Double` has (a fader's, say) is written
        // as the number held, not a rounding of it.
        let long = 73.22834645669292
        turn("radius", to: long)
        let exact = session.saveAction.perform() ?? ""
        check(exact.hasPrefix("Saved 1 value into Sketch.swift."), "the third save said: \(exact)")
        func onDisk() -> String {
            String(decoding: (try! Data(contentsOf: URL(fileURLWithPath: target))).dropFirst(3), as: UTF8.self)
        }
        check(onDisk() == source.replacingOccurrences(of: "var radius = 120.0", with: "var radius = \(long)"),
              "the file does not hold the number the sketch held:\n\(onDisk())")

        // The watcher hears of all three writes, and each is this host's own:
        // the same sketch is on screen when they have been and gone.
        pump(seconds: 3)
        check(session.core.currentSketch === before, "a save of parameters restarted the piece")
        check(session.core.phase == .idle, "a save of parameters started a rebuild: \(session.core.phase)")
        check(radius().handle.param.stored == .number(long), "the value moved under the save")
        // Reset means the saved value from here on.
        if case .slider(let slider) = radius().handle.control { slider.write(12) }
        session.core.resetParams(["radius"])
        check(radius().handle.param.stored == .number(long),
              "after a save, a reset should go to the saved value, not \(radius().handle.param.stored)")

        // The same text saved again from an editor is another write, and
        // rebuilds as a save always did. The fresh sketch has nothing
        // restored into it, so what it holds is what the file says.
        try! (mark + Data(onDisk().utf8)).write(to: URL(fileURLWithPath: target))
        wait("the reload after an editor's save", seconds: 40) {
            session.core.isSettled && session.core.currentSketch !== before
        }
        check(session.core.tunedNames.isEmpty, "nothing was turned, and the session marks \(session.core.tunedNames)")
        check(radius().handle.param.stored == .number(long),
              "rebuilt from the file, radius reads \(radius().handle.param.stored)")

        // A declaration retyped in the file while the sketch on screen still
        // holds the old one's value: the value may not mean what the new line
        // does, so the save leaves the line alone, says so, and keeps the value.
        let retyped = String(decoding: try! Data(contentsOf: URL(fileURLWithPath: target)).dropFirst(3), as: UTF8.self)
            .replacingOccurrences(of: "@Param(0...9) var count = 3", with: "@Param(0...1) var count = 0.5")
        turn("count", to: 7)
        try! (mark + Data(retyped.utf8)).write(to: URL(fileURLWithPath: target))
        let changed = session.saveAction.perform() ?? ""
        check(changed.contains("count is declared another way"), "a retyped declaration should be named: \(changed)")
        check(session.core.tunedNames == ["count"], "a value that was not written must stay tuned")
        check((try? Data(contentsOf: URL(fileURLWithPath: target))) == mark + Data(retyped.utf8),
              "a retyped declaration was written into")
        let settled = session.core.currentSketch
        wait("the reload of the retyped file", seconds: 40) {
            session.core.isSettled && session.core.currentSketch !== settled
        }
        session.core.resetParams(["count"])

        // A default edited in the file that no build has read (the file does
        // not compile) stays the editor's through two saves. The first save
        // refuses it; the second must not take the first save's leavings for
        // what the sketch was built from.
        let compiling = String(decoding: try! Data(contentsOf: URL(fileURLWithPath: target)).dropFirst(3), as: UTF8.self)
        check(compiling.contains("var count = 0.5"), "the file is not where the test left it:\n\(compiling)")
        turn("radius", to: 55)
        if case .slider(let slider)? = session.core.params.first(where: { $0.name == "count" })?.control {
            slider.write(0.25)
        }
        session.recordParam("count", .number(0.25))
        let edited = compiling.replacingOccurrences(of: "var count = 0.5", with: "var count = 0.75")
            + "let broken: Int = \"no\"\n"
        try! (mark + Data(edited.utf8)).write(to: URL(fileURLWithPath: target))
        wait("the compile that fails", seconds: 40) {
            if case .failed = session.core.phase { return true }
            return false
        }
        let firstOfTwo = session.saveAction.perform() ?? ""
        check(firstOfTwo.hasPrefix("Saved 1 value into Sketch.swift.") && firstOfTwo.contains("count is declared another way"),
              "the first save over an edited line said: \(firstOfTwo)")
        // The save wrote the file, so it is compiled again, and fails again:
        // the phase the second save meets is that compile's, not the first's.
        wait("the compile the first save started", seconds: 40) { session.core.phase == .compiling }
        wait("the second compile that fails", seconds: 40) {
            if case .failed = session.core.phase { return true }
            return false
        }
        // A second save, with the radius turned again: the radius is written
        // on top of the first save's, and the edited line is still left alone.
        turn("radius", to: 56)
        let secondOfTwo = session.saveAction.perform() ?? ""
        check(secondOfTwo.hasPrefix("Saved 1 value into Sketch.swift.") && secondOfTwo.contains("count is declared another way"),
              "a second save over a line no build has read said: \(secondOfTwo)")
        let kept = String(decoding: try! Data(contentsOf: URL(fileURLWithPath: target)).dropFirst(3), as: UTF8.self)
        check(kept.contains("var count = 0.75") && kept.contains("var radius = 56.0"),
              "the edited default did not survive two saves, or the second radius was not written:\n\(kept)")
        // Mended, it reloads, and the edited default is the sketch's own.
        let onFailure = session.core.currentSketch
        try! (mark + Data(kept.replacingOccurrences(of: "let broken: Int = \"no\"\n", with: "").utf8))
            .write(to: URL(fileURLWithPath: target))
        wait("the reload of the mended file", seconds: 40) {
            session.core.isSettled && session.core.currentSketch !== onFailure
        }
        if case .failed(let message) = session.core.phase { fail("the mended file did not compile: \(message)") }
        session.core.resetParams()
        check(session.core.params.first(where: { $0.name == "count" })?.param.stored == .number(0.75),
              "the edited default should be what a reset goes to")

        // A file its owner marked read-only is left alone, and the value stays
        // tuned for a later save.
        let beforeLock = try! Data(contentsOf: URL(fileURLWithPath: target))
        try! FileManager.default.setAttributes([.posixPermissions: 0o444], ofItemAtPath: target)
        turn("radius", to: 40)
        let refused = session.saveAction.perform() ?? ""
        check(refused.contains("read-only"), "a read-only file should be named as one: \(refused)")
        check(session.core.tunedNames == ["radius"], "a parameter that was not written must stay tuned")
        check((try? Data(contentsOf: URL(fileURLWithPath: target))) == beforeLock,
              "a read-only file was written to")
        try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: target)
    }

    /// Let the main run loop turn for `seconds`, long enough for the watcher
    /// to say what it has to say.
    @MainActor
    private static func pump(seconds: Double) {
        let until = Date().addingTimeInterval(seconds)
        while Date() < until { RunLoop.main.run(until: Date().addingTimeInterval(0.02)) }
    }

    /// Let the main run loop turn until `done`, which is where the session's
    /// compiles land and the watcher's events arrive.
    @MainActor
    private static func wait(_ what: String, seconds: Double = 90, until done: () -> Bool) {
        let started = Date()
        while !done() {
            if Date().timeIntervalSince(started) > seconds { fail("timed out waiting for \(what)") }
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        }
    }

    private static func check(_ condition: Bool, _ message: @autoclosure () -> String) {
        if !condition { fail(message()) }
    }

    private static func fail(_ message: String) -> Never {
        FileHandle.standardError.write(Data("OllinLive savetest: FAIL: \(message)\n".utf8))
        exit(1)
    }
}
