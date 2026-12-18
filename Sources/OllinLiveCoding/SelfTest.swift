import CoreGraphics
import Foundation
import Metal
import MetalKit
import Ollin
import OllinRuntime

/// `swift run OllinLiveCoding --selftest`: a headless smoke test for the
/// evaluate pipeline, exercising the *buffer* path (`SketchLoader.Input.source`)
/// end to end with no window: compile an in-memory source as a sketch that was
/// never written to disk, render it off-screen, "edit" the buffer, render
/// again, and assert the two frames differ. Then break the buffer and assert
/// the failure parses into a line-accurate diagnostic carrying the sketch's
/// own file name (what the editor keys on), plus a canned multi-diagnostic
/// parse check. Then the two-speed evaluation through the shared engine: the
/// plain build lands first and the optimized one replaces it, both timed
/// against the single optimized build, and the two builds render the same
/// bytes, so the second swap can never be seen. Last, a sketch in a package
/// target: the buffer compiles with the target's other files from disk, and
/// an edit to one of those restarts the run rather than carrying it, since
/// the reading of what changed never saw it.
enum SelfTest {
    @MainActor
    static func run() -> Never {
        let dir = (NSTemporaryDirectory() as NSString)
            .appendingPathComponent("OllinLiveCoding-selftest")
        try? FileManager.default.createDirectory(
            atPath: dir, withIntermediateDirectories: true)
        // The buffer's stand-in path, never written: the point of the buffer
        // path is that the file on disk isn't touched.
        let sketchFile = (dir as NSString).appendingPathComponent("Sketch.swift")
        let loader = SketchLoader(sketchPath: sketchFile)

        func source(radius: Double) -> String {
            """
            import Ollin
            final class BufferSketch: Sketch {
                override func draw() {
                    background(.white)
                    fill(.black)
                    drawCircle(width / 2, height / 2, \(radius))
                }
            }
            """
        }

        func compileLoadRender(_ text: String, to path: String) -> Bool {
            switch loader.compile(.source(text)) {
            case .success(let dylibPath):
                switch loader.instantiate(dylibPath: dylibPath) {
                case .success(let sketch):
                    do {
                        try OllinApp.export(sketch, to: path)   // off-screen render, no window
                    } catch {
                        print("  \(error)")
                        return false
                    }
                    return FileManager.default.fileExists(atPath: path)
                case .failure(let error):
                    print("  \(error)")
                    return false
                }
            case .failure(let error):
                print("  \(error)")
                return false
            }
        }

        let pngA = (dir as NSString).appendingPathComponent("a.png")
        let pngB = (dir as NSString).appendingPathComponent("b.png")

        print("OllinLiveCoding selftest: compile buffer v1 (radius 40) + render …")
        guard compileLoadRender(source(radius: 40), to: pngA) else {
            fail("buffer v1 failed to compile/load/render")
        }
        guard !FileManager.default.fileExists(atPath: sketchFile) else {
            fail("the buffer compile wrote the sketch file; evaluate must never save")
        }

        print("OllinLiveCoding selftest: compile buffer v2 (radius 240) + render …")
        guard compileLoadRender(source(radius: 240), to: pngB) else {
            fail("buffer v2 failed to compile/load/render")
        }

        let a = (try? Data(contentsOf: URL(fileURLWithPath: pngA))) ?? Data()
        let b = (try? Data(contentsOf: URL(fileURLWithPath: pngB))) ?? Data()
        guard !a.isEmpty, !b.isEmpty else { fail("a render produced no output") }
        guard a != b else { fail("v1 and v2 rendered identically; the swap had no effect") }

        // A broken buffer: `let x: Int = "no"` on a known line (1-indexed; the
        // source builder puts it right after `draw() {`, line 4).
        print("OllinLiveCoding selftest: compile a broken buffer, expect a parsed diagnostic …")
        let broken = """
        import Ollin
        final class BufferSketch: Sketch {
            override func draw() {
                let x: Int = "no"
                _ = x
            }
        }
        """
        guard case .failure(.compileFailed(let log)) = loader.compile(.source(broken)) else {
            fail("the broken buffer compiled")
        }
        let parsed = CompileDiagnostic.parse(log)
        guard let diagnostic = parsed.first(where: { $0.severity == .error }) else {
            fail("no error parsed out of the compiler log:\n\(log)")
        }
        guard diagnostic.fileName == "Sketch.swift" else {
            fail("diagnostic names \(diagnostic.fileName), expected Sketch.swift")
        }
        guard diagnostic.line == 4 else {
            fail("diagnostic at line \(diagnostic.line), expected 4")
        }

        // The parser against a canned log: severities kept, context lines dropped.
        let canned = """
        /tmp/x/Sketch.swift:3:5: error: cannot find 'wat' in scope
            wat()
            ^
        /tmp/x/Sketch.swift:7:9: warning: variable 'v' was never used
        /tmp/x/Sketch.swift:7:9: note: consider removing it
        ld: some unrelated linker chatter
        """
        let cannedParsed = CompileDiagnostic.parse(canned)
        guard cannedParsed.count == 3,
              cannedParsed[0].severity == .error, cannedParsed[0].line == 3,
              cannedParsed[0].column == 5,
              cannedParsed[1].severity == .warning, cannedParsed[1].line == 7,
              cannedParsed[2].severity == .note
        else {
            fail("canned log parsed as \(cannedParsed)")
        }

        // Completion at the caret, against the toolchain's own service: a word
        // typed after the canvas calls finds the framework's drawing methods,
        // narrowing the same session keeps only what still matches, and a
        // member dot on a value type lists its members with their types.
        print("OllinLiveCoding selftest: complete a name in the buffer …")
        guard let completer = CodeCompleter.load() else {
            fail("the toolchain's completion service could not be loaded; looked at \(CodeCompleter.frameworkPaths)")
        }
        let partial = """
        import Ollin
        final class BufferSketch: Sketch {
            override func draw() {
                background(.white)
                fill(Color.)
                draw
            }
        }
        """
        let drawCaret = (partial as NSString).range(of: "draw\n").location + 4
        let wordStart = CompletionText.wordStart(in: partial, caret: drawCaret)
        guard wordStart == drawCaret - 4, CompletionText.prefix(in: partial, caret: drawCaret) == "draw" else {
            fail("the word under the caret was read as starting at \(wordStart), expected \(drawCaret - 4)")
        }
        let arguments = loader.completionArguments(sourceFile: sketchFile)
        let word = CodeCompleter.Session(
            name: sketchFile, offset: CompletionText.utf8Offset(of: wordStart, in: partial))
        do {
            let started = Date()
            let rows = try completer.open(word, source: partial, arguments: arguments, filter: "drawCi")
            let seconds = Date().timeIntervalSince(started)
            guard let circle = rows.first(where: { $0.label == "drawCircle(x: Double, y: Double, radius: Double)" }) else {
                fail("`drawCi` did not offer drawCircle(x:y:radius:); the rows were \(rows.map(\.name))")
            }
            guard circle.insertion == "drawCircle(<#x: Double#>, <#y: Double#>, <#radius: Double#>)",
                  circle.kind == .function, circle.typeName == "Void", circle.bytesToErase == 0 else {
                fail("drawCircle came back as \(circle)")
            }
            guard rows.contains(where: { $0.name == "drawCircle(center:radius:)" }) else {
                fail("the labeled overload drawCircle(center:radius:) was not offered")
            }
            let narrowed = try completer.update(word, filter: "drawCircles")
            guard narrowed.contains(where: { $0.name == "drawCircles(:)" }),
                  !narrowed.contains(where: { $0.name == "drawCircle(:::)" }) else {
                fail("narrowing the session to `drawCircles` gave \(narrowed.map(\.name))")
            }
            completer.close(word)
            print("  the first request took \(String(format: "%.2f", seconds)) s, "
                + "\(rows.count) rows for `drawCi`, \(narrowed.count) for `drawCircles`")

            let dotCaret = (partial as NSString).range(of: "Color.").location + 6
            guard CompletionText.isMemberAccess(in: partial, caret: dotCaret) else {
                fail("the caret after `Color.` was not read as a member access")
            }
            let member = CodeCompleter.Session(
                name: sketchFile, offset: CompletionText.utf8Offset(of: dotCaret, in: partial))
            let colors = try completer.open(member, source: partial, arguments: arguments, filter: "re")
            guard let red = colors.first(where: { $0.name == "red" }) else {
                fail("`Color.` filtered by `re` did not offer red; the rows were \(colors.map(\.name))")
            }
            guard red.typeName == "Color", red.kind == .property, red.insertion == "red" else {
                fail("red came back as \(red)")
            }
            completer.close(member)
        } catch {
            fail("the completion service refused a request: \(error)")
        }

        checkRegionsAndChange()

        Task { @MainActor in
            await checkTwoSpeed(loader: loader, dir: dir)
            checkCarryingTheRun(loader: loader)
            await checkATargetsOtherFiles(dir: dir)
            await checkRecovery(dir: dir)
            print("OllinLiveCoding selftest passed: buffer compile, swap render "
                + "(\(a.count) vs \(b.count) bytes), diagnostics, completion, "
                + "the two-speed evaluation, carrying the run across an edit, "
                + "a target's other files, and the recovery offer all check out.")
            exit(0)
        }
        RunLoop.main.run()   // pumped until the check above exits
        exit(1)
    }

    /// A sketch in a package target, evaluated through the host's own session:
    /// the buffer compiles with the helper file beside it and with the library
    /// target it imports (their values reach the sketch on stage), a body edit
    /// with both untouched is read as one, and the same edit after the helper
    /// or the library changed on disk is a restart, both in what the swap does
    /// and in what the toast says.
    @MainActor
    private static func checkATargetsOtherFiles(dir: String) async {
        print("OllinLiveCoding selftest: a sketch in a package target …")
        let package = (dir as NSString).appendingPathComponent("Project")
        let sources = (package as NSString).appendingPathComponent("Sources/Probe")
        try? FileManager.default.removeItem(atPath: package)
        try! FileManager.default.createDirectory(atPath: sources, withIntermediateDirectories: true)
        try! """
        // swift-tools-version: 6.0
        import PackageDescription
        let package = Package(name: "Probe", targets: [
            .target(name: "Shade"),
            .executableTarget(name: "Probe", dependencies: ["Shade"]),
        ])
        """.write(toFile: (package as NSString).appendingPathComponent("Package.swift"),
                  atomically: true, encoding: .utf8)
        let sketchFile = (sources as NSString).appendingPathComponent("Sketch.swift")
        let helper = (sources as NSString).appendingPathComponent("Helper.swift")
        let library = (package as NSString).appendingPathComponent("Sources/Shade/Shade.swift")
        try! FileManager.default.createDirectory(
            atPath: (library as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        func sketch(_ radius: Int) -> String {
            """
            import Ollin
            import Shade
            @main
            final class Probe: Sketch {
                @Param(0...10) var mark = helperMark
                @Param(0...10) var tone = shadeTone
                override func draw() { background(.white); drawCircle(width / 2, height / 2, \(radius)) }
            }
            """
        }
        func writeHelper(_ mark: Int) {
            try! "let helperMark = \(mark).0\n".write(toFile: helper, atomically: true, encoding: .utf8)
        }
        func writeLibrary(_ tone: Int) {
            try! "public let shadeTone = \(tone).0\n".write(toFile: library, atomically: true, encoding: .utf8)
        }
        try! sketch(50).write(toFile: sketchFile, atomically: true, encoding: .utf8)
        writeHelper(3)
        writeLibrary(2)

        let session = PerformanceSession(
            fileURL: URL(fileURLWithPath: sketchFile), landsPlainBuildFirst: false,
            supportDirectory: URL(fileURLWithPath: (dir as NSString).appendingPathComponent("Support")))
        func settle() async {
            for _ in 0..<600 where !session.core.isSettled {
                try? await Task.sleep(for: .milliseconds(100))
            }
            guard case .idle = session.core.phase else { fail("the evaluation failed: \(session.core.phase)") }
        }
        func number(_ name: String) -> Double? {
            guard let handle = session.core.currentSketch?.parameters().first(where: { $0.name == name }),
                  case .number(let value) = handle.param.stored else { return nil }
            return value
        }
        func mark() -> Double? { number("mark") }
        func tone() -> Double? { number("tone") }

        session.start()
        await settle()
        guard mark() == 3 else { fail("the helper file's value did not reach the stage (\(mark() ?? .nan))") }
        guard tone() == 2 else { fail("the library target's value did not reach the stage (\(tone() ?? .nan))") }

        session.editor.replaceBuffer(with: sketch(60))
        session.evaluate()
        await settle()
        guard session.lastChange?.keepsTheRun == true, session.evaluationSummary != "restarted" else {
            fail("a body edit with the helper untouched was not read as one: \(String(describing: session.lastChange))")
        }

        writeHelper(7)
        session.editor.replaceBuffer(with: sketch(70))
        session.evaluate()
        await settle()
        guard mark() == 7 else { fail("the edited helper did not reach the stage (\(mark() ?? .nan))") }
        guard session.lastChange?.keepsTheRun == false, session.evaluationSummary == "restarted" else {
            fail("an edit to the helper carried the run: \(String(describing: session.lastChange))")
        }

        // The library the sketch imports is the same kind of change: text the
        // reading of the buffer never saw. With it untouched a body edit
        // carries the run; after a save to it, the same edit restarts.
        session.editor.replaceBuffer(with: sketch(80))
        session.evaluate()
        await settle()
        guard session.lastChange?.keepsTheRun == true, session.evaluationSummary != "restarted" else {
            fail("a body edit with the library untouched was not read as one: "
                + String(describing: session.lastChange))
        }
        writeLibrary(5)
        session.editor.replaceBuffer(with: sketch(90))
        session.evaluate()
        await settle()
        guard tone() == 5 else { fail("the edited library did not reach the stage (\(tone() ?? .nan))") }
        guard session.lastChange?.keepsTheRun == false, session.evaluationSummary == "restarted" else {
            fail("an edit to the library the sketch imports carried the run: "
                + String(describing: session.lastChange))
        }
        print("  the helper and the imported library compiled with the buffer, and an edit to either "
            + "restarted the run")
    }

    /// The crash net's offer, through the host's own session with a scratch
    /// support folder: a recovery file left by a crash is offered when the same
    /// document opens; the launch's own evaluation leaves the file alone while
    /// the offer stands, so an offer left unanswered survives the window
    /// closing; opening another document withdraws the offer, and the net then
    /// protects the new document; restoring puts the recovered text in the
    /// buffer, dirty, and takes the offer down.
    @MainActor
    private static func checkRecovery(dir: String) async {
        print("OllinLiveCoding selftest: a recovery offer survives the launch, and another document withdraws it …")
        let support = URL(fileURLWithPath: (dir as NSString).appendingPathComponent("RecoverySupport"))
        try? FileManager.default.removeItem(at: support)
        try! FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
        let folder = (dir as NSString).appendingPathComponent("Recovered")
        try? FileManager.default.removeItem(atPath: folder)
        try! FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        func sketch(_ radius: Int) -> String {
            """
            import Ollin
            final class RecoveredSketch: Sketch {
                override func draw() { background(.white); drawCircle(width / 2, height / 2, \(radius)) }
            }
            """
        }
        let document = (folder as NSString).appendingPathComponent("Sketch.swift")
        let other = (folder as NSString).appendingPathComponent("Other.swift")
        try! sketch(40).write(toFile: document, atomically: true, encoding: .utf8)
        try! sketch(50).write(toFile: other, atomically: true, encoding: .utf8)
        let recoveryFile = support.appendingPathComponent("recovery.swift")
        let originFile = support.appendingPathComponent("recovery-origin.txt")
        let recovered = sketch(90)
        func plantTheNet() {
            try! recovered.write(to: recoveryFile, atomically: true, encoding: .utf8)
            try! document.write(to: originFile, atomically: true, encoding: .utf8)
        }
        func netHolds() -> String? { try? String(contentsOf: recoveryFile, encoding: .utf8) }
        func origin() -> String? { try? String(contentsOf: originFile, encoding: .utf8) }
        func wait(_ what: String, until done: @MainActor () -> Bool) async {
            for _ in 0..<6000 {   // a compile is a second or two; cap at a minute
                if done() { return }
                try? await Task.sleep(for: .milliseconds(10))
            }
            fail("\(what) never happened")
        }

        plantTheNet()
        let session = PerformanceSession(
            fileURL: URL(fileURLWithPath: document), landsPlainBuildFirst: false, supportDirectory: support)
        session.start()
        await wait("the launch's evaluation settling") { session.core.isSettled }
        guard case .idle = session.core.phase else { fail("the launch's evaluation failed: \(session.core.phase)") }
        guard session.recoveryAvailable == recovered else {
            fail("the recovery was not offered to the document it belonged to")
        }
        guard netHolds() == recovered else {
            fail("the launch's own evaluation overwrote the recovery file, so an offer left unanswered "
                + "would not survive the window closing")
        }
        guard !session.isDirty else { fail("the launched buffer reads dirty") }

        session.open(URL(fileURLWithPath: other))
        guard session.recoveryAvailable == nil else {
            fail("opening another document left the offer up, to be restored into the wrong sketch")
        }
        await wait("the other document's evaluation settling") { session.core.isSettled }
        guard netHolds() == sketch(50), origin() == other else {
            fail("with the offer withdrawn, the net should hold the new document (\(netHolds() ?? "nothing"), "
                + "origin \(origin() ?? "none"))")
        }

        // A second launch over the same document, with the offer answered.
        plantTheNet()
        let second = PerformanceSession(
            fileURL: URL(fileURLWithPath: document), landsPlainBuildFirst: false, supportDirectory: support)
        second.start()
        await wait("the second launch's evaluation settling") { second.core.isSettled }
        guard second.recoveryAvailable == recovered else { fail("the second launch did not offer the recovery") }
        second.restoreRecovery()
        guard second.editor.text() == recovered, second.recoveryAvailable == nil, second.isDirty else {
            fail("restoring did not put the recovered text in the buffer, dirty, with the offer down")
        }
        await wait("the restored buffer's evaluation settling") { second.core.isSettled }
        guard netHolds() == recovered, origin() == document else {
            fail("the restored buffer is not in the net (\(netHolds() ?? "nothing"))")
        }
        // A file that is there and is not text (one byte that is not UTF-8)
        // must not stay the document's file: the buffer would hold the
        // starter sketch under the file's name, and a save would write the
        // starter over it.
        let unreadable = ((document as NSString).deletingLastPathComponent as NSString)
            .appendingPathComponent("Unreadable.swift")
        let bytes = Data([0x2F, 0x2F, 0x20, 0xFF, 0x0A])                  // "// ", a stray byte, a newline
        try! bytes.write(to: URL(fileURLWithPath: unreadable))
        // A recovery kept for that very file is the one good copy of it left,
        // so it is still offered, and the launch's own evaluation does not
        // write the starter sketch over it.
        try! recovered.write(to: recoveryFile, atomically: true, encoding: .utf8)
        try! unreadable.write(to: originFile, atomically: true, encoding: .utf8)
        let orphan = PerformanceSession(
            fileURL: URL(fileURLWithPath: unreadable), landsPlainBuildFirst: false, supportDirectory: support)
        var said: String?
        orphan.onOpeningProblem = { said = $0 }
        orphan.start()
        guard orphan.fileURL == nil, said?.contains("Unreadable.swift") == true else {
            fail("a launch file that could not be read stayed the document's file (\(String(describing: orphan.fileURL))), "
                + "where a save would write the starter sketch over it")
        }
        guard (try? Data(contentsOf: URL(fileURLWithPath: unreadable))) == bytes else {
            fail("the file that could not be read was written to")
        }
        guard orphan.recoveryAvailable == recovered else {
            fail("the recovery kept for the file that could not be read was not offered")
        }
        await wait("the untitled buffer's evaluation settling") { orphan.core.isSettled }
        guard netHolds() == recovered else {
            fail("the launch's evaluation wrote over the recovery of the file that could not be read")
        }
        print("  the offer survived the launch's evaluation, was withdrawn by another document, "
            + "and restored into its own; a launch file that is not text was left alone")
    }

    /// Two-speed evaluation, headless through `SketchSession` with no runner
    /// (each build then lands as `sketch`): the plain build lands first and
    /// reports the optimized one on its way, the optimized build replaces it
    /// and is a different program (the sketch reads its own build level), the
    /// two render byte-identical frames, and a single-build session lands its
    /// one optimized build with nothing behind it. The three waits are
    /// printed, since what the mode buys is the gap between them.
    @MainActor
    private static func checkTwoSpeed(loader: SketchLoader, dir: String) async {
        // Drawing with arithmetic of its own, so the optimizer has something
        // to work on and the byte-identity means what it says.
        let source = """
        import Ollin
        final class TwoSpeedSketch: Sketch {
            @Param(0...2) var build = 0.0
            override func setup() {
                build = _isDebugAssertConfiguration() ? 1 : 2   // plain 1, optimized 2
            }
            override func draw() {
                background(.white)
                fill(.black)
                noStroke()
                for i in 0..<1500 {
                    let t = Double(i) * 0.0173
                    let r = 120 + 300 * (0.5 + 0.5 * sin(t * 3.1 + cos(t * 7.5)))
                    let x = width / 2 + cos(t * 41) * r
                    let y = height / 2 + sin(t * 29) * r
                    drawCircle(x, y, 3 + 5 * (0.5 + 0.5 * cos(t * 13)))
                }
            }
        }
        """
        func build(of sketch: Sketch) -> Double {
            guard let handle = sketch.parameters().first(where: { $0.name == "build" }),
                  case .number(let v) = handle.param.stored else { return .nan }
            return v
        }
        // Decoded pixels, never a file's bytes: an exported PNG carries the
        // recipe with the parameter values, and `build` reads differently on
        // purpose, so the two files would differ while the pictures do not.
        func render(_ sketch: Sketch) -> [UInt8] {
            guard let image = try? OllinApp.image(of: sketch) else { return [] }
            let width = image.width, height = image.height
            var pixels = [UInt8](repeating: 0, count: width * height * 4)
            guard let space = CGColorSpace(name: CGColorSpace.sRGB),
                  let context = CGContext(data: &pixels, width: width, height: height,
                                          bitsPerComponent: 8, bytesPerRow: width * 4, space: space,
                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
            else { return [] }
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return pixels
        }
        func wait(_ what: String, until done: @MainActor () -> Bool) async {
            for _ in 0..<6000 {   // a compile is a second or two; cap at a minute
                if done() { return }
                try? await Task.sleep(for: .milliseconds(10))
            }
            fail("\(what) never happened")
        }

        print("OllinLiveCoding selftest: two-speed evaluation, the plain build first …")
        let session = SketchSession(keepClock: true, landsPlainBuildFirst: true)
        let started = Date()
        // The host hears about the first landing through `onSuccess`, once;
        // reading there is the only sure way to catch the plain build, since
        // on a sketch this small the optimized one lands a few tens of
        // milliseconds behind it, inside any poll.
        var landings = 0
        var plainSeconds = 0.0
        var plain: Sketch?
        var optimizingAtLanding = false
        session.evaluate(loader, input: .source(source)) { sketch in
            landings += 1
            plainSeconds = Date().timeIntervalSince(started)
            plain = sketch
            optimizingAtLanding = session.isOptimizing
        }
        await wait("the evaluation settling") { session.isSettled }
        let optimizedSeconds = Date().timeIntervalSince(started)
        guard case .idle = session.phase, let plain else {
            fail("the two-speed evaluation failed: \(session.phase)")
        }
        guard landings == 1 else { fail("the host was told about \(landings) landings, expected one") }
        guard optimizingAtLanding else {
            fail("the plain build landed without an optimized build reported behind it")
        }
        let plainFrame = render(plain)
        guard build(of: plain) == 1 else {
            fail("the first build to land reads as build \(build(of: plain)), expected the plain one (1)")
        }
        guard let optimized = session.sketch, optimized !== plain else {
            fail("the optimized build did not replace the plain one")
        }
        let optimizedFrame = render(optimized)
        guard build(of: optimized) == 2 else {
            fail("the second build to land reads as build \(build(of: optimized)), expected the optimized one (2)")
        }
        guard !plainFrame.isEmpty, plainFrame == optimizedFrame else {
            fail("the plain and optimized builds rendered different pixels; the second swap would show")
        }

        print("OllinLiveCoding selftest: the single optimized build, for the comparison …")
        let single = SketchSession(keepClock: true)
        let singleStarted = Date()
        single.evaluate(loader, input: .source(source))
        await wait("the single build landing") { single.phase != .compiling }
        let singleSeconds = Date().timeIntervalSince(singleStarted)
        guard case .idle = single.phase, let only = single.sketch else {
            fail("the single-build evaluation failed: \(single.phase)")
        }
        let singleFrame = render(only)   // runs its setup(), which reads the build level
        guard !single.isOptimizing, build(of: only) == 2 else {
            fail("the single-build session did not land one optimized build (optimizing \(single.isOptimizing), build \(build(of: only)))")
        }
        guard singleFrame == optimizedFrame else {
            fail("the single optimized build rendered different pixels from the two-speed one")
        }
        print("  plain build on stage at \(String(format: "%.2f", plainSeconds)) s, "
            + "optimized build in at \(String(format: "%.2f", optimizedSeconds)) s; "
            + "the single optimized build alone took \(String(format: "%.2f", singleSeconds)) s")
    }

    // MARK: - Evaluating what changed

    /// The reading half, on text alone: the block under the caret at several
    /// places in one buffer, and what each kind of edit does to the run. The
    /// invariants themselves are pinned in `SourceRegionsTests`; what this phase adds
    /// is that the host's own evaluate path is looking at the same answers.
    @MainActor
    private static func checkRegionsAndChange() {
        print("OllinLiveCoding selftest: the block under the caret, and what an edit changed …")
        let source = """
        import Ollin
        final class Live: Sketch {
            @Saved var walked = 0.0
            override func setup() {
                noClear()
            }
            override func draw() {
                walked += 1
                drawCircle(walked, height / 2, 20)
            }
        }
        """
        let text = source as NSString
        for (needle, expected) in [("noClear()", "setup()"), ("walked += 1", "draw()"),
                                   ("@Saved var walked", "walked"),
                                   ("final class Live", "Live"), ("import Ollin", "Ollin")] {
            let caret = text.range(of: needle).location + 2
            let found = SourceRegions.region(in: source, containingOffset: caret)?.name
            guard found == expected else {
                fail("the caret in `\(needle)` found \(found ?? "nothing"), expected \(expected)")
            }
        }

        let bodyEdit = source.replacingOccurrences(of: "height / 2, 20", with: "height / 2, 60")
        guard SourceRegions.change(from: source, to: bodyEdit) == .bodies(["draw()"]) else {
            fail("a body edit read as \(SourceRegions.change(from: source, to: bodyEdit))")
        }
        let declarationEdit = source.replacingOccurrences(of: "@Saved var walked = 0.0",
                                                         with: "@Saved var walked = 40.0")
        guard !SourceRegions.change(from: source, to: declarationEdit).keepsTheRun else {
            fail("a stored-property edit must start the run over")
        }
        let setupEdit = source.replacingOccurrences(of: "noClear()", with: "noClear()\n        seed(3)")
        guard !SourceRegions.change(from: source, to: setupEdit).keepsTheRun else {
            fail("an edit to setup() must start the run over")
        }
    }

    /// The swapping half, through a real runner with no window: a sketch that
    /// piles onto its canvas, swapped once carrying the run and once not.
    ///
    /// Carrying it, the pile is still there and `setup()` did not run (its
    /// `background` would have wiped the pile), the `@Saved` state came across,
    /// and the clock kept going. Starting over, the canvas is back to one
    /// frame's worth and the state is back to its declared value, which is what
    /// a swap has always done.
    @MainActor
    private static func checkCarryingTheRun(loader: SketchLoader) {
        print("OllinLiveCoding selftest: carrying the run across a swap …")
        func load(_ text: String) -> Sketch {
            switch loader.compile(.source(text)) {
            case .success(let dylib):
                switch loader.instantiate(dylibPath: dylib) {
                case .success(let sketch): return sketch
                case .failure(let error): fail("the probe did not load: \(error)")
                }
            case .failure(let error): fail("the probe did not compile: \(error)")
            }
        }
        guard let view = HeadlessStage.view(side: 256), let device = view.device else {
            fail("no Metal device")
        }
        let sink = FrameSink()
        // Attached to the first instance only: a swap that carries the run must
        // bring it across, because the `extend` call that installed it lives in
        // a `setup()` that is not going to run again.
        let counter = FrameCounter()
        let first = load(HeadlessStage.pilingProbe(mark: 8))
        first.extend(sink)
        first.extend(counter)
        let runner = SketchRunner(sketch: first, view: view, device: device)
        for _ in 0..<5 where !HeadlessStage.step(runner, view, first) {
            fail("the runner never drew a frame")
        }
        let clockBeforeSwap = first.time
        let framesCountedBeforeSwap = counter.frames
        guard HeadlessStage.saved("frames", of: first) == 5 else {
            fail("the probe drew \(HeadlessStage.saved("frames", of: first) ?? -1) frames "
                + "before the swap, expected five")
        }

        // The same text with one number moved inside `draw()`: the edit the
        // classification calls a body edit, so the run carries on. The frame
        // that shows it is the one grabbed, so it is the sixth and no other.
        let carried = load(HeadlessStage.pilingProbe(mark: 12))
        carried.extend(sink)
        runner.reload(to: carried, keepClock: true, keepRun: true)
        guard let carriedFrame = HeadlessStage.grab(sink, runner, view, carried) else {
            fail("no frame came back from the carried run")
        }
        guard HeadlessStage.saved("frames", of: carried) == 6 else {
            fail("the carried run is at frame \(HeadlessStage.saved("frames", of: carried) ?? -1), "
                + "expected the sixth: the `@Saved` state did not come across")
        }
        guard carried.time >= clockBeforeSwap else {
            fail("the carried run restarted its clock (\(carried.time) vs \(clockBeforeSwap))")
        }
        let carriedBars = HeadlessStage.bars(of: carriedFrame)
        guard carriedBars == 6 else {
            fail("the carried run shows \(carriedBars) bars, expected the six it has drawn "
                + "(a wiped canvas means setup() ran again)")
        }
        let countedAfterCarry = counter.frames
        guard countedAfterCarry > framesCountedBeforeSwap else {
            fail("the extension the sketch installed for itself was lost in the swap "
                + "(still at \(countedAfterCarry) frames)")
        }
        // And the one the fresh instance already held was not doubled: a grab
        // delivers one frame, not one per copy of the extension.
        guard sink.images.count == 1 else {
            fail("the grab arrived \(sink.images.count) times; an adopted extension was doubled")
        }

        // The same swap without carrying it, the clock held either way so the
        // one difference is the one being read: `setup()` runs, its background
        // wipes the pile, and the state is back where the file puts it.
        let restarted = load(HeadlessStage.pilingProbe(mark: 12))
        restarted.extend(sink)
        runner.reload(to: restarted, keepClock: true)
        guard let restartedFrame = HeadlessStage.grab(sink, runner, view, restarted) else {
            fail("no frame came back from the restarted run")
        }
        guard HeadlessStage.saved("frames", of: restarted) == 1 else {
            fail("the restarted run is at frame "
                + "\(HeadlessStage.saved("frames", of: restarted) ?? -1), expected its first")
        }
        let restartedBars = HeadlessStage.bars(of: restartedFrame)
        guard restartedBars == 1 else {
            fail("the restarted run shows \(restartedBars) bars, expected the one it has drawn")
        }
        print("  six bars carried across the swap, one after a restart; the clock went on "
            + "from \(String(format: "%.3f", clockBeforeSwap)) s, and the sketch's own "
            + "extension counted \(counter.frames) frames through it")
    }

    private static func fail(_ message: String) -> Never {
        FileHandle.standardError.write(Data("OllinLiveCoding selftest FAILED: \(message)\n".utf8))
        exit(1)
    }
}
