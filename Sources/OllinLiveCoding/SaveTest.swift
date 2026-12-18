import AppKit
import Foundation
import Ollin
import OllinRuntime

/// `swift run OllinLiveCoding --savetest`: parameters saved into the code on
/// the stage, headless.
///
/// A save here writes the buffer and nothing else, and the sketch on stage
/// already holds what was written. So everything after the save has to treat
/// the saved lines as the sketch's own, with no evaluation in between:
///
/// - the buffer holds the number the sketch held, the file on disk is
///   untouched, and the same sketch is still on stage;
/// - a reset goes to the saved value;
/// - a drag of a shape lands on the shape's line, though the save took lines
///   out of the code above it, and the evaluation it causes carries the run;
/// - an evaluation after a save carries the run on rather than starting over;
/// - Command-Z on the save takes its text back and turns the parameter again
///   at the value it holds, Shift-Command-Z lets it go, and both still hold
///   after the code has been evaluated with the save in it;
/// - a new default typed through the old one is typing, never an undo;
/// - the old value saved back is two saves, undone and redone one at a time;
/// - a save made while a build compiles is on the stage that build becomes;
/// - a save that changes no text takes no undo step, and an undo or a redo
///   made while a build compiles is on the stage that build becomes;
/// - another document opens with nothing carried into it, and a save before
///   it has reached the stage is refused in a sentence;
/// - with a real text view under the editor, in a window that is never
///   shown, one undo and one redo on the window's list do the same.
///
/// A save made while the optimized build is still on its way is the session
/// test's (`--sessiontest`), which can stand on the plain build's landing.
///
/// No window is shown: the buffer is the editor's text with no view over it,
/// until the last part mounts one off screen.
enum SaveTest {
    @MainActor
    static func run() -> Never {
        Task { @MainActor in
            await check()
        }
        RunLoop.main.run()   // pumped until a check calls exit()
        exit(1)
    }

    private static let source = """
    import Ollin

    final class StageSaveSketch: Sketch {
        @Param(0 ... 200) var speed = 10.0
        @Param var caption = \"\"\"
            one
            two
            \"\"\"
        @Param(0 ... 9) var count = 3
        @Saved var frames = 0
        override var canvasSize: CanvasSize { .square(600) }
        override var title: String { _isDebugAssertConfiguration() ? "plain" : "optimized" }
        override func draw() {
            frames += 1
            background(.white)
            fill(.black)
            drawCircle(200, 200, 60)          // the one that moves
            drawRect(400, 400, 120, 80)
        }
    }

    """

    /// Another document, with a parameter of the same name and another value.
    private static let other = """
    import Ollin

    final class OtherSketch: Sketch {
        @Param(0 ... 200) var speed = 20.0
        override var canvasSize: CanvasSize { .square(600) }
        override func draw() { background(.white) }
    }

    """

    @MainActor
    private static func check() async {
        let dir = (NSTemporaryDirectory() as NSString).appendingPathComponent("OllinLiveCoding-savetest")
        try? FileManager.default.removeItem(atPath: dir)
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        let file = (dir as NSString).appendingPathComponent("Sketch.swift")
        let otherFile = (dir as NSString).appendingPathComponent("Other.swift")
        try! source.write(toFile: file, atomically: true, encoding: .utf8)
        try! other.write(toFile: otherFile, atomically: true, encoding: .utf8)
        func onDisk() -> String { try! String(contentsOfFile: file, encoding: .utf8) }

        // One build to an evaluation first, so each step has one landing; the
        // two-speed part has a session of its own below.
        let session = PerformanceSession(
            fileURL: URL(fileURLWithPath: file), landsPlainBuildFirst: false,
            supportDirectory: URL(fileURLWithPath: (dir as NSString).appendingPathComponent("Support")))
        let controller = ShapeDragController(session: session, hostName: "OllinLiveCoding")

        func handle(_ name: String) -> ParamHandle {
            guard let handle = session.core.params.first(where: { $0.name == name }) else {
                fail("the stage lists no parameter named \(name)")
            }
            return handle
        }
        func declared(_ name: String) -> ParamStored? {
            (handle(name).param as? any ParamSourceSpelling)?.declaredStored
        }
        /// Turn a parameter the way an inspector row does: write it, then
        /// tell the host.
        func turn(_ name: String, to stored: ParamStored) {
            check(handle(name).param.restore(stored), "\(name) would not take \(stored)")
            session.core.recordParam(name, handle(name).param.stored)
        }
        func save() -> String { session.saveAction.perform() ?? "" }
        /// The sketch on stage with one tracked frame drawn, so a pick answers.
        func tracked() -> Sketch {
            guard let sketch = session.core.currentSketch else { fail("nothing is on stage") }
            sketch.tracksSourceSites = true
            do {
                _ = try OllinApp.image(of: sketch, frame: 0)
            } catch {
                fail("the frame did not render: \(error)")
            }
            return sketch
        }

        print("OllinLiveCoding savetest: open the file into the buffer and evaluate it …")
        session.start()
        await settle(session)
        guard case .idle = session.core.phase else { fail("the first evaluation failed: \(session.core.phase)") }
        let first = session.core.currentSketch

        print("OllinLiveCoding savetest: a save writes the buffer, and the stage is left as it is …")
        let long = 73.22834645669292
        turn("speed", to: .number(long))
        check(session.core.tunedNames == ["speed"], "the turned parameter should be marked")
        let said = save()
        check(said.hasPrefix("Saved 1 value into the code. Press Command-S to keep them."), "the save said: \(said)")
        let saved = session.editor.text()
        check(saved == source.replacingOccurrences(of: "var speed = 10.0", with: "var speed = \(long)"),
              "the buffer does not hold the number the sketch held:\n\(saved)")
        check(onDisk() == source, "a save into the code must never write the file")
        check(session.core.phase == .idle, "a save into the code is not an evaluation: \(session.core.phase)")
        check(session.core.currentSketch === first, "a save into the code replaced the sketch on stage")
        check(session.core.tunedNames.isEmpty, "a written parameter should leave the tuned set")
        check(declared("speed") == .number(long), "the saved value should be the declared one, not \(String(describing: declared("speed")))")
        turn("speed", to: .number(5))
        session.core.resetParams(["speed"])
        check(handle("speed").param.stored == .number(long),
              "after a save, a reset should go to the saved value, not \(handle("speed").param.stored)")
        check(session.core.tunedNames.isEmpty, "a reset should leave nothing marked")

        print("OllinLiveCoding savetest: a save that takes lines out of the code, then a drag below it …")
        turn("caption", to: .text("three"))
        let shorter = save()
        check(shorter.hasPrefix("Saved 1 value into the code."), "the second save said: \(shorter)")
        let folded = session.editor.text()
        check(folded.contains("@Param var caption = \"three\"\n"), "the caption was not written on one line:\n\(folded)")
        let linesGone = source.split(separator: "\n", omittingEmptySubsequences: false).count
            - folded.split(separator: "\n", omittingEmptySubsequences: false).count
        check(linesGone == 3, "the save should have taken three lines out of the code, not \(linesGone)")
        check(session.core.currentSketch === first, "the second save replaced the sketch on stage")
        // The stage was built from the text before both saves, and the circle's
        // place is a line of that text. In the buffer it stands three lines up.
        let builtLine = 17, bufferLine = builtLine - linesGone
        _ = tracked()
        controller.modifierChanged(held: true, at: Vector2(200, 200))
        check(controller.label == "Sketch.swift:\(bufferLine)",
              "the outline should name the line as the code reads now (\(bufferLine)), not \(controller.label ?? "nothing")")
        check(controller.dragBegan(at: Vector2(200, 200)), "the press on the circle was not taken")
        controller.dragMoved(to: Vector2(300, 250))
        controller.dragEnded()
        check(controller.note == nil, "a drag after a save should say nothing, not \(controller.note ?? "")")
        let dragged = session.editor.text()
        check(dragged == folded.replacingOccurrences(of: "drawCircle(200, 200, 60)", with: "drawCircle(300, 250, 60)"),
              "the drag did not change the circle's line and that line alone:\n\(dragged)")
        check(session.core.phase == .compiling, "the drag should have evaluated the buffer")
        await landed(session)
        check(session.lastChange?.keepsTheRun == true,
              "an evaluation after two saves and a drag should carry the run, not \(String(describing: session.lastChange))")
        check(handle("speed").param.stored == .number(long), "the saved speed did not reach the new build")
        check(handle("caption").param.stored == .text("three"), "the saved caption did not reach the new build")
        check(session.core.tunedNames.isEmpty, "nothing is turned, and the stage marks \(session.core.tunedNames)")
        let moved = tracked()
        check(moved.sourcePick(at: Vector2(300, 250))?.site.line == bufferLine,
              "the circle should be found where the drag left it, on line \(bufferLine)")
        controller.modifierChanged(held: false, at: nil)

        print("OllinLiveCoding savetest: an evaluation after a save carries the run on …")
        turn("count", to: .number(7))
        check(save().hasPrefix("Saved 1 value into the code."), "the count was not saved")
        let body = session.editor.text()
            .replacingOccurrences(of: "drawRect(400, 400, 120, 80)", with: "drawRect(400, 400, 100, 80)")
        session.editor.replaceBuffer(with: body)
        session.evaluate()
        await landed(session)
        check(session.lastChange == .bodies(["draw()"]),
              "a body edit after a save should read as one, not \(String(describing: session.lastChange))")
        check(handle("count").param.stored == .number(7), "the saved count did not reach the new build")

        print("OllinLiveCoding savetest: the save undone turns the parameter again, and redone lets it go …")
        let before = session.editor.text()
        turn("speed", to: .number(150))
        check(save().hasPrefix("Saved 1 value into the code."), "the speed was not saved again")
        let after = session.editor.text()
        check(after != before && session.core.tunedNames.isEmpty && declared("speed") == .number(150),
              "the save did not land as a save")
        // Command-Z: one step takes the text back and what the save did to
        // the stage with it, and the sentence under the button is retired.
        let revision = session.saveAction.revision
        session.editor.undo()
        check(session.editor.text() == before, "one undo should take the whole save back")
        check(session.saveAction.revision != revision,
              "the save's sentence should be retired when the save is undone")
        check(session.core.tunedNames == ["speed"],
              "with its text taken back, the value the code no longer says should be turned again: \(session.core.tunedNames)")
        check(handle("speed").param.stored == .number(150), "the value on stage moved with the text")
        check(declared("speed") == .number(long), "the declared value should be what the line says again")
        check(session.core.tunedWrites.map(\.name) == ["speed"], "the save button should offer the value again")
        // Shift-Command-Z.
        session.editor.redo()
        check(session.editor.text() == after, "redo should put the save's text back")
        check(session.core.tunedNames.isEmpty, "with its text back, the value is the code's again")
        check(declared("speed") == .number(150), "the declared value should follow the text back")
        // Undone and evaluated: the value on stage stays, as a turned one.
        session.editor.undo()
        session.evaluate()
        await landed(session)
        check(session.lastChange == .nothing, "taking a save back is no edit of the run: \(String(describing: session.lastChange))")
        check(handle("speed").param.stored == .number(150), "the turned value was lost with the save's text")
        check(session.core.tunedNames == ["speed"], "the value should still be marked as turned")
        check(declared("speed") == .number(long), "the new build declares what its text says")
        session.core.resetParams(["speed"])

        print("OllinLiveCoding savetest: a save undone after the code was evaluated with it …")
        turn("count", to: .number(4))
        check(save().hasPrefix("Saved 1 value into the code."), "the count was not saved")
        session.evaluate()
        await landed(session)
        check(session.lastChange == .nothing && declared("count") == .number(4) && session.core.tunedNames.isEmpty,
              "the saved code evaluated should read as no change: \(String(describing: session.lastChange))")
        // The build on stage was compiled from the saved line. Undo still
        // has the save's step, and the value it wrote is the stage's.
        session.editor.undo()
        check(session.editor.text().contains("var count = 7"), "the undo did not take the save's text back")
        check(session.core.tunedNames == ["count"] && handle("count").param.stored == .number(4),
              "undone after an evaluation, the saved value should be turned again: \(session.core.tunedNames)")
        check(declared("count") == .number(7), "the declared value should be what the line says again")
        // Redone and undone once more, on the stage that was built from it.
        session.editor.redo()
        check(session.editor.text().contains("var count = 4") && session.core.tunedNames.isEmpty
              && declared("count") == .number(4), "redone after an evaluation, the save should stand again")
        session.editor.undo()
        check(session.core.tunedNames == ["count"] && declared("count") == .number(7),
              "undone again, the saved value should be turned again")
        session.evaluate()
        await landed(session)
        check(session.lastChange == .nothing, "the undone save evaluated should carry the run: \(String(describing: session.lastChange))")
        check(handle("count").param.stored == .number(4) && session.core.tunedNames == ["count"],
              "the value was lost at the evaluation after the undo")
        session.core.resetParams(["count"])
        check(handle("count").param.stored == .number(7), "a reset should go to what the code says")

        print("OllinLiveCoding savetest: a new default typed through the old one is the typist's …")
        // Save 7 to 5, then type 35 over the 5, a key at a time: on the way
        // the line reads 3, and then 35, and neither is an undo.
        turn("count", to: .number(5))
        check(save().hasPrefix("Saved 1 value into the code."), "the count was not saved")
        let five = session.editor.text()
        check(five.contains("var count = 5"), "the buffer does not hold the saved count")
        // What the line read before the save, standing there again by typing.
        session.editor.replaceBuffer(with: five.replacingOccurrences(of: "var count = 5", with: "var count = 7"))
        check(session.core.tunedNames.isEmpty,
              "typing the old value back is typing, and must not turn the parameter: \(session.core.tunedNames)")
        session.editor.replaceBuffer(with: five.replacingOccurrences(of: "var count = 5", with: "var count = 8"))
        session.evaluate()
        await landed(session)
        check(handle("count").param.stored == .number(8),
              "the typed default should be what runs, not \(handle("count").param.stored)")
        check(session.core.tunedNames.isEmpty, "nothing is turned after a typed default")

        print("OllinLiveCoding savetest: the old value saved back, undone and redone …")
        turn("count", to: .number(2))
        check(save().hasPrefix("Saved 1 value into the code."), "the first of the pair was not saved")
        turn("count", to: .number(8))
        check(save().hasPrefix("Saved 1 value into the code."), "the second of the pair was not saved")
        session.editor.undo()
        check(session.editor.text().contains("var count = 2") && session.core.tunedNames == ["count"]
              && declared("count") == .number(2), "the second save undone should leave 8 turned over a declared 2")
        // The first save undone as well: the code says 8 again, which is
        // what the sketch holds, and the dot the first undo gave goes.
        session.editor.undo()
        check(session.editor.text().contains("var count = 8") && declared("count") == .number(8),
              "both saves undone should leave the code as it was before the pair")
        check(session.core.tunedNames.isEmpty,
              "both saves undone, the value the code says again kept its dot: \(session.core.tunedNames)")
        session.editor.redo()
        check(session.editor.text().contains("var count = 2") && session.core.tunedNames == ["count"]
              && declared("count") == .number(2), "the first save redone should leave 8 turned over a declared 2")
        session.editor.redo()
        check(session.editor.text().contains("var count = 8") && session.core.tunedNames.isEmpty
              && declared("count") == .number(8), "redone, both saves stand and nothing is turned: \(session.core.tunedNames)")

        print("OllinLiveCoding savetest: a save that changes no text takes no undo step …")
        // The parameter is turned away and back, so it is marked at the very
        // value the code says. The save lets the mark go and writes nothing,
        // and Command-Z still reaches the step before it.
        turn("count", to: .number(3))
        turn("count", to: .number(8))
        check(session.core.tunedNames == ["count"], "the test's own premise: the row is marked at the declared value")
        let same = session.editor.text()
        check(save().hasPrefix("Saved 1 value into the code."), "the save of an unchanged value said otherwise")
        check(session.editor.text() == same && session.core.tunedNames.isEmpty, "a save of the value the code says changed the code")
        session.editor.undo()
        check(session.editor.text().contains("var count = 2"),
              "the undo after a save that wrote nothing should take back the step before it")
        session.editor.redo()
        check(session.editor.text() == same && session.core.tunedNames.isEmpty, "and redo should bring it back")

        print("OllinLiveCoding savetest: a save made while the build it will land on compiles …")
        let body2 = session.editor.text()
            .replacingOccurrences(of: "drawRect(400, 400, 100, 80)", with: "drawRect(400, 400, 90, 80)")
        session.editor.replaceBuffer(with: body2)
        session.evaluate()
        check(session.core.phase == .compiling, "the evaluation should be on its way")
        turn("count", to: .number(6))
        check(save().hasPrefix("Saved 1 value into the code."), "the save during the compile said otherwise")
        await landed(session)
        check(handle("count").param.stored == .number(6) && declared("count") == .number(6),
              "the build compiled before the save should land holding it: \(handle("count").param.stored)")
        check(session.core.tunedNames.isEmpty, "nothing is turned after the landing")
        // The stage stands for the buffer, save and all: a second save is not
        // refused as changed, and the next evaluation is no change.
        turn("count", to: .number(9))
        let onTop = save()
        check(onTop.hasPrefix("Saved 1 value into the code."), "a save after that landing said: \(onTop)")
        session.evaluate()
        await landed(session)
        check(session.lastChange == .nothing, "the saved code evaluated should read as no change, "
            + "not \(String(describing: session.lastChange))")

        print("OllinLiveCoding savetest: a save undone while the build that holds it compiles …")
        // The code says 9. The build on its way is compiled from that; the
        // undo lands before it does, and the stage it becomes has to stand
        // for the code as it reads now, with the 9 it holds as a turn.
        session.evaluate()
        check(session.core.phase == .compiling, "the evaluation should be on its way")
        session.editor.undo()
        check(session.editor.text().contains("var count = 6"), "the undo did not take the last save back")
        await landed(session)
        check(handle("count").param.stored == .number(9) && session.core.tunedNames == ["count"]
              && declared("count") == .number(6),
              "landed after the undo, the stage should hold 9 as a turn over a declared 6 "
              + "(holds \(handle("count").param.stored), declares \(String(describing: declared("count"))), marks \(session.core.tunedNames))")
        session.evaluate()
        await landed(session)
        check(session.lastChange == .nothing, "the stage did not stand for the code after an undo made during its compile: "
            + "\(String(describing: session.lastChange))")
        let again = save()
        check(again.hasPrefix("Saved 1 value into the code."), "a save after that landing said: \(again)")
        check(session.editor.text().contains("var count = 9"), "the turned value was not written")

        print("OllinLiveCoding savetest: a save redone while a build of other code compiles …")
        // Save 9 as 4, type 5 over it and evaluate: the stage declares 5, and
        // the save is no longer what stands there. Undo the typing and the
        // save (the code says 9), evaluate that, and redo the save before it
        // lands: the code says 4, the build holds 9, and the stage it becomes
        // has to say so, with a dot.
        turn("count", to: .number(4))
        check(save().hasPrefix("Saved 1 value into the code."), "the count was not saved")
        session.editor.replaceBuffer(with: session.editor.text().replacingOccurrences(of: "var count = 4", with: "var count = 5"))
        session.evaluate()
        await landed(session)
        check(handle("count").param.stored == .number(5), "the typed default should be on stage")
        session.editor.undo()
        session.editor.undo()
        check(session.editor.text().contains("var count = 9"), "two undos should have put the 9 back")
        check(session.core.tunedNames.isEmpty && declared("count") == .number(5),
              "a save undone on a stage built from other code should touch nothing")
        session.evaluate()
        check(session.core.phase == .compiling, "the evaluation should be on its way")
        session.editor.redo()
        check(session.editor.text().contains("var count = 4"), "the redo did not bring the save's text back")
        await landed(session)
        check(declared("count") == .number(4), "the stage should declare what the code says, not \(String(describing: declared("count")))")
        check(handle("count").param.stored == .number(9) && session.core.tunedNames == ["count"],
              "the stage holds \(handle("count").param.stored) under code that says 4, and has to mark it: \(session.core.tunedNames)")
        session.evaluate()
        await landed(session)
        check(session.lastChange == .nothing, "the stage did not stand for the code after a redo made during its compile: "
            + "\(String(describing: session.lastChange))")
        session.core.resetParams(["count"])

        print("OllinLiveCoding savetest: a save undone on a line that has been retyped since …")
        // Save 4 as 7, then give the line another range and evaluate. The
        // stage's line is no longer the one the save wrote, though it still
        // declares 7. Undo the retyping and the save: the save's record does
        // not fit the stage's text, so the running parameter is left alone,
        // where moving it would land on a value neither line gives.
        turn("count", to: .number(7))
        check(save().hasPrefix("Saved 1 value into the code."), "the count was not saved")
        let ranged = session.editor.text().replacingOccurrences(of: "@Param(0 ... 9) var count = 7",
                                                               with: "@Param(6 ... 9) var count = 7")
        check(ranged != session.editor.text(), "the test's own sketch lost the line it retypes")
        session.editor.replaceBuffer(with: ranged)
        session.evaluate()
        await landed(session)
        session.editor.undo()
        session.editor.undo()
        check(session.editor.text().contains("@Param(0 ... 9) var count = 4"), "two undos should have put the old line back")
        check(declared("count") == .number(7) && session.core.tunedNames.isEmpty,
              "a save undone on a retyped line moved the stage: declares \(String(describing: declared("count"))), "
              + "marks \(session.core.tunedNames)")
        session.evaluate()
        await landed(session)
        check(handle("count").param.stored == .number(4), "the code evaluated should be what runs")

        print("OllinLiveCoding savetest: another document opens with nothing carried into it …")
        session.core.recordSeed(1_234_567_890)
        session.open(URL(fileURLWithPath: otherFile))
        check(session.core.tunedNames.isEmpty, "the old document's marks were carried into the new one")
        // The old sketch is on stage until the new one lands. A row turned
        // there, and a save pressed there, belong to the old document.
        check(handle("speed").param.restore(.number(77)), "the old stage would not take a value")
        session.core.recordParam("speed", .number(77))
        let early = save()
        check(early.contains("Nothing from this document is on stage yet"), "a save before the landing said: \(early)")
        check(session.editor.text() == other, "a save before the landing wrote into the new document")
        await settle(session)
        guard case .idle = session.core.phase else { fail("the other document did not evaluate: \(session.core.phase)") }
        check(handle("speed").param.stored == .number(20),
              "the other document's speed should be its own 20, not \(handle("speed").param.stored)")
        check(session.core.tunedNames.isEmpty, "the other document opened with \(session.core.tunedNames) marked")
        check(session.core.currentSketch?.variation != 1_234_567_890, "the old document's variation was carried over")
        check(save().hasPrefix("No parameter has changed yet"), "nothing was turned in the new document")

        await mounted(dir: dir)

        print("OllinLiveCoding savetest: PASS: a save wrote the buffer with the number held and left the "
            + "stage and the file alone, a reset went to the saved value, a drag below a save that took "
            + "lines out landed on its own line and carried the run, an evaluation after a save carried "
            + "the run, a save undone turned the parameter again and redone let it go, before and after "
            + "an evaluation, a default typed through the old one stayed the typist's, the old value "
            + "saved back undid and redid as its own step both ways, a save of an unchanged value took "
            + "no step, a save, an undo, and a redo made during a compile were each on the stage that "
            + "landed, another document opened with nothing carried, and a text view in a window undid "
            + "and redid the save in one step.")
        exit(0)
    }

    /// The same save, undo, and redo with a real text view under the editor,
    /// in a window that is never shown. Everything above ran on a buffer with
    /// no view, whose undo list is the controller's own; a window's list
    /// groups by event, and the text view registers the undo of an edit
    /// itself. What has to hold is that one undo takes back both the text and
    /// what the save did to the stage, and one redo brings both back.
    @MainActor
    private static func mounted(dir: String) async {
        print("OllinLiveCoding savetest: the same undo through a text view in a window …")
        let file = (dir as NSString).appendingPathComponent("Mounted.swift")
        try! source.write(toFile: file, atomically: true, encoding: .utf8)
        _ = NSApplication.shared
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 480, height: 320),
                              styleMask: [.titled], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 480, height: 320))
        let textView = NSTextView(frame: scroll.bounds)
        textView.isRichText = false
        textView.allowsUndo = true
        scroll.documentView = textView
        window.contentView = scroll
        let session = PerformanceSession(
            fileURL: URL(fileURLWithPath: file), landsPlainBuildFirst: false,
            supportDirectory: URL(fileURLWithPath: (dir as NSString).appendingPathComponent("Support3")))
        session.editor.attach(textView, host: scroll)
        session.start()
        await settle(session)
        guard case .idle = session.core.phase else { fail("the mounted document did not evaluate: \(session.core.phase)") }
        guard let manager = textView.undoManager, manager === window.undoManager else {
            fail("the text view's undo list is not the window's")
        }
        check(textView.string == source, "the text view does not hold the document")
        check(!manager.canUndo, "a document just opened has nothing to undo")

        guard let speed = session.core.params.first(where: { $0.name == "speed" }) else {
            fail("the stage lists no speed")
        }
        check(speed.param.restore(.number(64)), "the stage would not take a value")
        session.core.recordParam("speed", speed.param.stored)
        let said = session.saveAction.perform() ?? ""
        check(said.hasPrefix("Saved 1 value into the code."), "the mounted save said: \(said)")
        let saved = source.replacingOccurrences(of: "var speed = 10.0", with: "var speed = 64.0")
        check(textView.string == saved, "the text view does not hold the saved code:\n\(textView.string)")
        check(session.core.tunedNames.isEmpty, "a written parameter should leave the tuned set")
        // The event the save happened in ends, and with it the list's group.
        try? await Task.sleep(for: .milliseconds(50))
        check(manager.canUndo, "the save left nothing to undo")

        manager.undo()
        check(textView.string == source, "one undo should take the save's text back:\n\(textView.string)")
        check(session.core.tunedNames == ["speed"],
              "the same undo should turn the parameter again: \(session.core.tunedNames)")
        check(!manager.canUndo, "the save was more than one step on the window's list")
        try? await Task.sleep(for: .milliseconds(50))
        manager.redo()
        check(textView.string == saved, "one redo should bring the save's text back:\n\(textView.string)")
        check(session.core.tunedNames.isEmpty, "the same redo should let the parameter go: \(session.core.tunedNames)")
        try? await Task.sleep(for: .milliseconds(50))
        manager.undo()
        check(textView.string == source && session.core.tunedNames == ["speed"], "a second undo should do what the first did")
        window.close()
    }

    /// Wait for the evaluation to land, and stop if it did not: a failed
    /// evaluation leaves the old sketch on stage, where the checks that
    /// follow could pass on what was there before.
    @MainActor
    private static func landed(_ session: PerformanceSession) async {
        let count = session.evaluateCount
        await settle(session)
        guard case .idle = session.core.phase, session.evaluateCount == count + 1 else {
            fail("the evaluation did not land: \(session.core.phase)")
        }
    }

    /// Wait for the in-flight evaluation to resolve, its optimized build
    /// included.
    @MainActor
    private static func settle(_ session: PerformanceSession) async {
        for _ in 0 ..< 900 {   // a compile is seconds; cap at a minute and a half
            if session.core.isSettled { return }
            try? await Task.sleep(for: .milliseconds(100))
        }
        fail("evaluation never settled")
    }

    private static func check(_ condition: Bool, _ message: @autoclosure () -> String) {
        if !condition { fail(message()) }
    }

    private static func fail(_ message: String) -> Never {
        FileHandle.standardError.write(Data("OllinLiveCoding savetest: FAIL: \(message)\n".utf8))
        exit(1)
    }
}
