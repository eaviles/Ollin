import Foundation
import Ollin
import OllinRuntime

/// `swift run OllinLive --dragtest`: the whole shape-drag loop, headless.
///
/// It writes a sketch, compiles and loads it, draws a frame, picks the shape at
/// a known place, moves it by editing the file the way a released drag does,
/// then compiles and draws again and finds the shape at its new place. That is
/// the part no unit test can prove on its own: the site a running sketch
/// reports has to match the numbers standing in the file it was built from.
/// The same loop then resizes a shape by a corner, turns a line by its knob,
/// and drags one placed by a parameter's name, which sets the parameter instead.
///
/// No window and no render: a frame is recorded, not drawn to a screen.
enum DragTest {
    @MainActor
    static func run() -> Never {
        let dir = (NSTemporaryDirectory() as NSString).appendingPathComponent("OllinLive-dragtest")
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        let file = (dir as NSString).appendingPathComponent("Sketch.swift")
        let name = "Sketch.swift"

        let source = """
        import Ollin

        final class DragTestSketch: Sketch {
            @Param(0 ... 600) var cx = 300.0
            override var canvasSize: CanvasSize { .square(600) }
            override func draw() {
                background(.white)
                fill(.black)
                drawCircle(200, 200, 60)          // the one that moves
                drawRect(400, 400, 120, 80)
                drawCircle(width / 2, 500, 30)    // no numbers to move
                drawCircle(cx, 100, 25)           // placed by a parameter
                stroke(.black)
                strokeWeight(6)
                drawLine(80, 400, 220, 400)
            }
        }
        """
        // Where each of them stands in the text above.
        let circleLine = 9, parameterLine = 12, lineLine = 15

        /// Compile the file, draw one frame with tracking on, and hand back the
        /// sketch to ask about. The frame is the real one an export renders, so
        /// what the pick answers is what a window would have shown.
        func drawOnce() -> Sketch {
            switch SketchLoader(sketchPath: file).load() {
            case .success(let sketch):
                sketch.tracksSourceSites = true
                do {
                    _ = try OllinApp.image(of: sketch, frame: 0)
                } catch {
                    fail("the frame did not render: \(error)")
                }
                return sketch
            case .failure(let error):
                fail("the sketch would not compile: \(error)")
            }
        }

        /// Put the sketch back the way it was written, for a phase that wants a
        /// file nothing has edited yet.
        func restore() -> Sketch {
            try! source.write(toFile: file, atomically: true, encoding: .utf8)
            return drawOnce()
        }

        /// The sketch as written, compiled and not yet drawn: what a rebuild
        /// puts on stage before its first frame.
        func restoreWithoutTracking() -> Sketch {
            try! source.write(toFile: file, atomically: true, encoding: .utf8)
            switch SketchLoader(sketchPath: file).load() {
            case .success(let sketch): return sketch
            case .failure(let error): fail("the sketch would not compile: \(error)")
            }
        }

        func text() -> String { try! String(contentsOfFile: file, encoding: .utf8) }

        print("OllinLive dragtest: compile, draw, and find the shape under the pointer …")
        let first = restore()
        guard let pick = first.sourcePick(at: Vector2(200, 200)) else {
            fail("nothing was found where the circle was drawn")
        }
        check(pick.site.fileName == name, "the shape says it comes from \(pick.site.fileName)")
        check(pick.site.line == circleLine,
              "the circle is on line \(circleLine), not \(pick.site.line)")
        check(pick.site.move == .xy(radius: 2),
              "the circle should be placed by two bare numbers and sized by one")

        // A drag of 100 by 50 canvas points, with no transform in the way.
        let delta = pick.numbersDelta(forCanvasDelta: Vector2(100, 50))
        check(abs(delta.x - 100) < 1e-9 && abs(delta.y - 50) < 1e-9,
              "an untransformed drag should move the numbers by the same amount")

        print("OllinLive dragtest: write the new numbers into the file …")
        guard let edited = try? SourceEdit.moving(text(), line: pick.site.line,
                                                  column: pick.site.column,
                                                  move: pick.site.move, by: delta) else {
            fail("the edit was refused")
        }
        check(edited.contains("drawCircle(300, 250, 60)"),
              "the circle's numbers did not become 300, 250")
        check(edited.contains("// the one that moves"), "the author's comment did not survive")
        check(edited.contains("drawRect(400, 400, 120, 80)"), "another call was touched")
        try! edited.write(toFile: file, atomically: true, encoding: .utf8)

        print("OllinLive dragtest: reload, and find the shape where the drag left it …")
        let second = drawOnce()
        check(second.sourcePick(at: Vector2(200, 200)) == nil, "the circle is still where it was")
        guard let moved = second.sourcePick(at: Vector2(300, 250)) else {
            fail("the circle is not where the drag left it")
        }
        check(moved.site.line == circleLine, "the moved circle should still be line \(circleLine)")

        // A shape placed by an expression has no number to change, and says so
        // by naming what stands there.
        print("OllinLive dragtest: a computed coordinate is refused by name …")
        guard let computed = second.sourcePick(at: Vector2(300, 500)) else {
            fail("the computed circle was not found")
        }
        do {
            _ = try SourceEdit.moving(text(), line: computed.site.line, column: computed.site.column,
                                      move: computed.site.move, by: Vector2(10, 10))
            fail("moving a computed coordinate should have been refused")
        } catch let failure as SourceEdit.Failure {
            check(failure == .computed(argument: "width / 2"),
                  "the refusal should name width / 2, not \(failure)")
            let sentence = ShapeDragController.sentence(for: failure, at: computed.site.line,
                                                        in: name)
            check(sentence.contains("width / 2"), "the message should name what stands there")
        } catch {
            fail("unexpected error: \(error)")
        }

        // A corner handle scales the size numbers and leaves the position alone.
        print("OllinLive dragtest: a corner handle resizes the shape …")
        let third = restore()
        guard let circle = third.sourcePick(at: Vector2(200, 200)) else {
            fail("the circle was not found for the resize")
        }
        check(circle.handles.filter { $0.kind == .resize }.count == 4,
              "a circle placed by its middle should offer four corners")
        guard let corner = circle.handle(at: Vector2(260, 260), within: 4) else {
            fail("no corner handle stands at the bottom right of the circle")
        }
        check(corner.kind == .resize, "the corner should be a resize handle")
        guard let grown = circle.sizeFactor(for: corner, canvasDelta: Vector2(30, 30)) else {
            fail("the corner gave no factor")
        }
        check(abs(grown.x - 1.5) < 1e-9, "60 pulled out to 90 is one and a half, not \(grown.x)")
        let resized = try! SourceEdit.resizing(text(), line: circle.site.line,
                                               column: circle.site.column,
                                               move: circle.site.move, by: grown)
        check(resized.contains("drawCircle(200, 200, 90)"),
              "the resize should have written a radius of 90")
        // The shape a resize cannot touch says so rather than writing anything.
        guard let straight = third.sourcePick(at: Vector2(150, 400)) else {
            fail("the line was not found")
        }
        do {
            _ = try SourceEdit.resizing(text(), line: straight.site.line,
                                        column: straight.site.column,
                                        move: straight.site.move, by: Vector2(2, 2))
            fail("a line has no size argument, so a resize should have been refused")
        } catch let failure as SourceEdit.Failure {
            check(failure == .nothingToSize, "the refusal should be nothingToSize, not \(failure)")
        } catch {
            fail("unexpected error: \(error)")
        }

        // The knob above a two-ended shape swings it about its own middle.
        print("OllinLive dragtest: the turn knob swings a line about its middle …")
        check(straight.site.line == lineLine, "the line is on line \(lineLine), not \(straight.site.line)")
        guard let knob = straight.handles.first(where: { $0.kind == .turn }) else {
            fail("a line should offer a turn knob")
        }
        check(straight.handles.allSatisfy { $0.kind == .turn },
              "a line has no size on its line, so it should offer no corner")
        let quarter = straight.turnAngle(from: knob.position, to: Vector2(181, 400))
        check(abs(quarter - .pi / 2) < 1e-6,
              "a quarter turn should read as \(Double.pi / 2), not \(quarter)")
        let turned = try! SourceEdit.turning(text(), line: straight.site.line,
                                             column: straight.site.column,
                                             move: straight.site.move, by: quarter)
        check(turned.contains("drawLine(150, 330, 150, 470)"),
              "the turned line should stand upright about its middle")

        // A coordinate that is a parameter's name adjusts the parameter, and the file stays
        // as it was: there is no number on that line to write.
        print("OllinLive dragtest: a coordinate that is a parameter's name sets the parameter …")
        guard let byParameter = third.sourcePick(at: Vector2(300, 100)) else {
            fail("the circle placed by a parameter was not found")
        }
        check(byParameter.site.line == parameterLine, "the parameter circle is on line \(parameterLine)")
        let plan = try! SourceEdit.planningMove(text(), line: byParameter.site.line,
                                                column: byParameter.site.column,
                                                move: byParameter.site.move, by: Vector2(40, 15))
        check(plan.refused == nil, "a bare name is not a refusal")
        check(plan.names.count == 1 && plan.names[0].name == "cx" && plan.names[0].isAcross,
              "the plan should name cx as the x coordinate, not \(plan.names)")
        check(abs(plan.names[0].delta - 40) < 1e-9, "cx should be asked to move by 40")
        check(plan.text.contains("drawCircle(cx, 115, 25)"),
              "the y coordinate is a number, so it should have been written")

        // The controller the canvas drives, put through a whole gesture: the
        // modifier down, a press on the shape, a drag, and the release that
        // writes. This is the host half, with no window in the way.
        print("OllinLive dragtest: the same gesture, through the controller …")
        let host = StubHost(sketch: restore(), path: file)
        let controller = ShapeDragController(session: host, hostName: "OllinLive")

        controller.modifierChanged(held: true, at: Vector2(200, 200))
        check(!controller.outline.isEmpty, "holding the modifier should outline the shape")
        check(controller.handles.count == 4, "the circle should show its four corners")
        check(controller.label == "\(name):\(circleLine)",
              "the outline should be labeled \(name):\(circleLine), not \(controller.label ?? "nothing")")

        check(!controller.dragBegan(at: Vector2(50, 50)),
              "a press on empty canvas belongs to the sketch")
        check(controller.dragBegan(at: Vector2(200, 200)), "the press on the circle was not taken")
        controller.dragMoved(to: Vector2(300, 250))
        check(controller.isDragging && controller.offset == Vector2(100, 50),
              "the drag did not carry its distance")
        controller.dragEnded()
        let after = text()
        check(after.contains("drawCircle(300, 250, 60)"),
              "the released drag did not write the new numbers")
        check(controller.note == nil, "a drag that worked should say nothing")

        // And the drag that cannot be written says why, without touching the file.
        _ = controller.dragBegan(at: Vector2(300, 500))
        controller.dragMoved(to: Vector2(320, 500))
        controller.dragEnded()
        check(controller.note?.contains("width / 2") == true,
              "the refusal should name what stands there, not \(controller.note ?? "nothing")")
        check(text() == after, "a refused drag must leave the file alone")

        // A corner grabbed through the controller, on the file as it now stands.
        print("OllinLive dragtest: a corner drag, through the controller …")
        host.currentSketch = restore()
        controller.modifierChanged(held: true, at: Vector2(200, 200))
        controller.pointerHovered(at: Vector2(260, 260))
        check(controller.handleUnderPointer?.kind == .resize,
              "the pointer on a corner should find its handle")
        check(controller.dragBegan(at: Vector2(260, 260)), "the press on the corner was not taken")
        controller.dragMoved(to: Vector2(290, 290))
        controller.dragEnded()
        check(text().contains("drawCircle(200, 200, 90)"),
              "the corner drag did not write the new radius")

        // And the parameter drag, which writes nothing and sets the parameter instead.
        print("OllinLive dragtest: a parameter drag, through the controller …")
        let parameterSketch = restore()
        host.currentSketch = parameterSketch
        controller.modifierChanged(held: true, at: Vector2(300, 100))
        check(controller.dragBegan(at: Vector2(300, 100)), "the press on the parameter circle was not taken")
        controller.dragMoved(to: Vector2(360, 100))
        controller.dragEnded()
        check(text() == source, "a drag that only sets a parameter must leave the file alone")
        check(host.recorded["cx"] != nil, "the changed parameter should have been recorded")
        guard let cx = parameterSketch.parameters().first(where: { $0.name == "cx" }),
              case .slider(let slider) = cx.control else {
            fail("the sketch lost its cx parameter")
        }
        check(abs(slider.read() - 360) < 1e-6, "cx should now hold 360, not \(slider.read())")

        // A drag straight down moves the number and leaves the parameter
        // alone: a parameter the drag did not move is not marked as turned.
        print("OllinLive dragtest: what a drag does not move, it does not mark …")
        func cxValue(of sketch: Sketch) -> Double {
            guard let handle = sketch.parameters().first(where: { $0.name == "cx" }),
                  case .slider(let slider) = handle.control else { fail("the sketch lost its cx parameter") }
            return slider.read()
        }
        let straightDown = restore()
        host.currentSketch = straightDown
        host.recorded = [:]
        controller.modifierChanged(held: true, at: Vector2(300, 100))
        check(controller.dragBegan(at: Vector2(300, 100)), "the press on the parameter circle was not taken")
        controller.dragMoved(to: Vector2(300, 140))
        controller.dragEnded()
        check(text().contains("drawCircle(cx, 140, 25)"), "the drag straight down did not write the new y")
        check(host.recorded["cx"] == nil && cxValue(of: straightDown) == 300,
              "a drag straight down turned cx, which it did not move")

        // A write that fails leaves the parameter where it was, or the drag
        // would have half happened: the number refused and the parameter moved.
        print("OllinLive dragtest: a write that fails moves nothing …")
        let unwritable = restore()
        host.currentSketch = unwritable
        host.recorded = [:]
        host.failsWrites = true
        controller.modifierChanged(held: true, at: Vector2(300, 100))
        _ = controller.dragBegan(at: Vector2(300, 100))
        controller.dragMoved(to: Vector2(360, 120))
        controller.dragEnded()
        host.failsWrites = false
        check(text() == source, "a write that failed must leave the file as it was")
        check(controller.note?.contains("Could not write") == true,
              "the failed write should be said, not \(controller.note ?? "nothing")")
        check(host.recorded["cx"] == nil && cxValue(of: unwritable) == 300,
              "the write failed and cx moved anyway, to \(cxValue(of: unwritable))")

        // One parameter standing at both coordinates has one distance to
        // take. A drag that asks it for two is refused whole; one that asks
        // for the same distance both ways moves it once.
        print("OllinLive dragtest: one parameter at both coordinates …")
        let twice = source.replacingOccurrences(of: "drawCircle(cx, 100, 25)           // placed by a parameter",
                                                with: "drawCircle(cx, cx, 25)            // placed twice by one parameter")
        check(twice != source, "the sketch no longer holds the line this phase rewrites")
        try! twice.write(toFile: file, atomically: true, encoding: .utf8)
        let both = drawOnce()
        host.currentSketch = both
        host.recorded = [:]
        controller.modifierChanged(held: true, at: Vector2(300, 300))
        check(controller.dragBegan(at: Vector2(300, 300)), "the press on the circle placed twice was not taken")
        controller.dragMoved(to: Vector2(340, 310))
        controller.dragEnded()
        check(controller.note?.contains("both across and down") == true,
              "a drag asking one parameter for two distances should say so, not \(controller.note ?? "nothing")")
        check(text() == twice && host.recorded["cx"] == nil && cxValue(of: both) == 300,
              "a refused drag moved something: cx is \(cxValue(of: both))")
        controller.modifierChanged(held: true, at: Vector2(300, 300))
        _ = controller.dragBegan(at: Vector2(300, 300))
        controller.dragMoved(to: Vector2(340, 340))
        controller.dragEnded()
        check(abs(cxValue(of: both) - 340) < 1e-6, "the same distance both ways should move cx once, to 340, not \(cxValue(of: both))")
        // A drag straight across asks it to move one way and stay the other,
        // which is two distances all the same.
        try! twice.write(toFile: file, atomically: true, encoding: .utf8)
        let across = drawOnce()
        host.currentSketch = across
        host.recorded = [:]
        controller.modifierChanged(held: true, at: Vector2(300, 300))
        check(controller.dragBegan(at: Vector2(300, 300)), "the press for the drag straight across was not taken")
        controller.dragMoved(to: Vector2(340, 300))
        controller.dragEnded()
        check(controller.note?.contains("both across and down") == true && cxValue(of: across) == 300
              && host.recorded["cx"] == nil,
              "a drag straight across moved a parameter that stands at both coordinates, to \(cxValue(of: across))")

        // A shape held while the sketch is rebuilt under it belongs to a
        // sketch that is gone: its place is a line of the old text, so the
        // release writes nothing.
        print("OllinLive dragtest: a shape held while the sketch is rebuilt writes nothing …")
        let held = restore()
        host.currentSketch = held
        controller.modifierChanged(held: true, at: Vector2(200, 200))
        check(controller.dragBegan(at: Vector2(200, 200)), "the press on the circle was not taken")
        controller.dragMoved(to: Vector2(260, 230))
        let rebuilt = drawOnce()                 // the same text, another sketch
        host.currentSketch = rebuilt
        controller.dragEnded()
        check(controller.note?.contains("rebuilt while the shape was held") == true,
              "a drag across a rebuild should say so, not \(controller.note ?? "nothing")")
        check(text() == source, "a drag across a rebuild wrote to the file")
        // The same for a shape outlined before the rebuild and moved by key after it.
        controller.modifierChanged(held: true, at: Vector2(200, 200))
        check(!controller.outline.isEmpty, "the circle should be outlined again")
        // The sketch on stage after the rebuild has drawn a tracked frame, so
        // the key looks again where the pointer is and moves the shape there:
        // a second press after the first one's reload, with the pointer still.
        host.currentSketch = drawOnce()
        check(controller.reorderHovered(.forward), "the key should still be taken")
        check(text() != source && text().contains("drawRect(400, 400, 120, 80)\n        drawCircle(200, 200, 60)"),
              "a key after a rebuild should find the shape again under the pointer and move it:\n\(text())")
        // One that has not drawn a tracked frame yet has nothing to say, and
        // the key says so and writes nothing.
        let unmoved = text()
        controller.modifierChanged(held: true, at: Vector2(200, 200))
        let fresh = restoreWithoutTracking()
        host.currentSketch = fresh
        check(controller.reorderHovered(.forward), "the key should still be taken")
        check(controller.note?.contains("rebuilt since this shape was outlined") == true,
              "a key before the new sketch has drawn should say so, not \(controller.note ?? "nothing")")
        check(text() == source && unmoved != source, "a key before the new sketch has drawn wrote to the file")
        check(fresh.tracksSourceSites, "the new sketch should have been asked to start tracking")
        withExtendedLifetime(held) {}

        // Two overlapping circles, and the key that swaps which one is on top.
        // This is the one proof no text check can make: after the file
        // changes and the sketch recompiles, the pick at the overlap answers
        // the other shape.
        print("OllinLive dragtest: bring a covered shape forward with the bracket key …")
        let overlapping = """
        import Ollin

        final class ReorderTestSketch: Sketch {
            override var canvasSize: CanvasSize { .square(600) }
            override func draw() {
                background(.white)
                fill(.black)
                drawCircle(200, 300, 80)      // under
                fill(.red)
                drawCircle(260, 300, 80)      // over
                drawRect(500, 500, 40, 40)
            }
        }
        """
        let underLine = 8, overLine = 10
        try! overlapping.write(toFile: file, atomically: true, encoding: .utf8)
        let stacked = drawOnce()
        guard let onTop = stacked.sourcePick(at: Vector2(240, 300)) else {
            fail("nothing was found where the two circles overlap")
        }
        check(onTop.site.line == overLine, "the later circle should be on top, not line \(onTop.site.line)")
        host.currentSketch = stacked
        controller.modifierChanged(held: true, at: Vector2(140, 300))
        check(controller.label == "\(name):\(underLine)",
              "the pointer on the uncovered edge should outline the under circle, not \(controller.label ?? "nothing")")
        let noteBefore = controller.note   // an earlier refusal's note lingers a few seconds
        check(controller.reorderHovered(.forward), "the key should be taken while a shape is outlined")
        let reordered = text()
        check(reordered.contains("drawCircle(260, 300, 80)      // over\n        fill(.black)\n        drawCircle(200, 300, 80)      // under\n        fill(.red)\n        drawRect"),
              "the under circle should now follow the over one, carrying its fill and putting the red back:\n\(reordered)")
        check(controller.note == noteBefore, "a move that worked should say nothing new, not \(controller.note ?? "")")
        let swapped = drawOnce()
        guard let nowOnTop = swapped.sourcePick(at: Vector2(240, 300)) else {
            fail("nothing was found at the overlap after the reorder")
        }
        check(nowOnTop.site.line == underLine + 2,
              "after the move the once-covered circle should be on top, at line \(underLine + 2), not \(nowOnTop.site.line)")
        // The rect kept its red: the fill put back after the moved line.
        guard let rect = swapped.sourcePick(at: Vector2(520, 520)) else { fail("the rect vanished") }
        check(rect.site.line == 12, "the rect should have moved down two lines, not to \(rect.site.line)")
        // And back, which leaves the file as it was written.
        host.currentSketch = swapped
        controller.modifierChanged(held: true, at: Vector2(240, 300))
        check(controller.label == "\(name):\(underLine + 2)",
              "the overlap should now outline the moved circle, not \(controller.label ?? "nothing")")
        check(controller.reorderHovered(.backward), "the key should be taken")
        check(text() == overlapping, "moving back should leave the file exactly as written:\n\(text())")
        // A shape with nothing outlined leaves the key alone.
        controller.modifierChanged(held: false, at: nil)
        check(!controller.reorderHovered(.forward), "with nothing outlined the key is not the host's")

        staleText(source: source)
        afterASave()

        print("OllinLive dragtest: PASS: the shape was found, moved by editing the file, "
            + "found again where the drag left it, resized by a corner, turned about its "
            + "middle, a parameter's name set the parameter instead of the text, a "
            + "covered shape came forward by its line moving past its neighbor's, the "
            + "live session refused a drag against a file that had changed under it, and "
            + "a drag after a save of parameters landed on the shape's own line and kept "
            + "the variation through its reload.")
        exit(0)
    }

    /// The live session after a save of parameters. Nothing is rebuilt for a
    /// save, so the sketch on screen is still the one built from the text
    /// before it, and a shape's place is a line of that text; the save here
    /// takes three lines out of the file above the shape. The drag has to
    /// land on the shape's line as the file reads now, and the reload it
    /// causes has to keep the variation the shape was being placed in.
    @MainActor
    private static func afterASave() {
        print("OllinLive dragtest: a drag after a save of parameters, with no rebuild between …")
        let dir = (NSTemporaryDirectory() as NSString)
            .appendingPathComponent("OllinLive-dragtest-saved-\(UUID().uuidString)")
        try! FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        let file = (dir as NSString).appendingPathComponent("Sketch.swift")
        let source = """
        import Ollin

        final class DragAfterSave: Sketch {
            @Param var caption = \"\"\"
                one
                two
                \"\"\"
            @Param(0 ... 600) var cx = 300.0
            override var canvasSize: CanvasSize { .square(600) }
            override func draw() {
                background(.white)
                fill(.black)
                drawCircle(200, 200, 60)          // the one that moves
                drawRect(400, 400, 120, 80)
            }
        }

        """
        let circleLine = 13
        try! source.write(toFile: file, atomically: true, encoding: .utf8)
        func onDisk() -> String { try! String(contentsOfFile: file, encoding: .utf8) }
        let session = LiveSession(loader: SketchLoader(sketchPath: file), sketchPath: file,
                                  displayName: "Sketch.swift", keepClock: false)
        session.start()
        wait("the first compile") { session.core.isSettled && session.core.currentSketch != nil }
        guard let onScreen = session.core.currentSketch else { fail("nothing is on screen") }

        guard let caption = session.core.params.first(where: { $0.name == "caption" }) else {
            fail("the session lists no caption")
        }
        check(caption.param.restore(.text("three")), "the caption would not take a value")
        session.recordParam("caption", caption.param.stored)
        let said = session.saveAction.perform() ?? ""
        check(said.hasPrefix("Saved 1 value into Sketch.swift."), "the save said: \(said)")
        let saved = onDisk()
        check(saved.contains("@Param var caption = \"three\"\n"), "the caption was not written on one line:\n\(saved)")
        // Long enough for the watcher to have said its piece about the write.
        let until = Date().addingTimeInterval(2)
        while Date() < until { RunLoop.main.run(until: Date().addingTimeInterval(0.02)) }
        check(session.core.currentSketch === onScreen, "the save restarted the piece")

        onScreen.tracksSourceSites = true
        do {
            _ = try OllinApp.image(of: onScreen, frame: 0)
        } catch {
            fail("the frame did not render: \(error)")
        }
        check(onScreen.sourcePick(at: Vector2(200, 200))?.site.line == circleLine,
              "the sketch on screen should place the circle on the line it was built from")
        let variation = onScreen.variation
        let controller = ShapeDragController(session: session, hostName: "OllinLive")
        controller.modifierChanged(held: true, at: Vector2(200, 200))
        check(controller.label == "Sketch.swift:\(circleLine - 3)",
              "the outline should name the line as the file reads now, not \(controller.label ?? "nothing")")
        check(controller.dragBegan(at: Vector2(200, 200)), "the press on the circle was not taken")
        controller.dragMoved(to: Vector2(300, 250))
        controller.dragEnded()
        check(controller.note == nil, "a drag after a save should say nothing, not \(controller.note ?? "")")
        check(onDisk() == saved.replacingOccurrences(of: "drawCircle(200, 200, 60)", with: "drawCircle(300, 250, 60)"),
              "the drag did not change the circle's line and that line alone:\n\(onDisk())")

        wait("the reload after the drag", seconds: 60) {
            session.core.isSettled && session.core.currentSketch !== onScreen
        }
        guard case .idle = session.core.phase, let reloaded = session.core.currentSketch else {
            fail("the dragged file did not reload: \(session.core.phase)")
        }
        check(reloaded.variation == variation,
              "the reload a drag caused rolled a new variation (\(reloaded.variation), was \(variation))")
        check(session.core.params.first { $0.name == "caption" }?.param.stored == .text("three"),
              "the saved caption did not come back from the file")
        controller.modifierChanged(held: false, at: nil)
    }

    /// The live session's own half: a shape's place is a line of the text the
    /// sketch on screen was built from, so a file that has changed since
    /// (still compiling, or not compiling at all) is refused in a sentence
    /// before any number is replaced.
    @MainActor
    private static func staleText(source: String) {
        print("OllinLive dragtest: a drag against a file that changed under the sketch is refused …")
        let dir = (NSTemporaryDirectory() as NSString)
            .appendingPathComponent("OllinLive-dragtest-live-\(UUID().uuidString)")
        try! FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        let file = (dir as NSString).appendingPathComponent("Sketch.swift")
        try! source.write(toFile: file, atomically: true, encoding: .utf8)
        let session = LiveSession(loader: SketchLoader(sketchPath: file), sketchPath: file,
                                  displayName: "Sketch.swift", keepClock: false)
        session.start()
        wait("the first compile") { session.core.isSettled && session.core.currentSketch != nil }
        guard let read = try? session.readSource(), read == source else {
            fail("the session should hand over the text its sketch was built from")
        }

        // A line added above every shape, with a mistake in it: every site now
        // names the line above the one it meant.
        let changed = "let broken: Int = \"no\"\n" + source
        try! changed.write(toFile: file, atomically: true, encoding: .utf8)
        func refusal() -> String {
            do {
                _ = try session.readSource()
                fail("the session handed over a file that is not what its sketch was built from")
            } catch let refusal as ShapeDragRefusal {
                return refusal.sentence
            } catch {
                fail("the refusal should be a sentence, not \(error)")
            }
        }
        let first = refusal()
        check(first.contains("has changed") || first.contains("being rebuilt"),
              "the refusal should say the file changed: \(first)")
        wait("the compile that fails") {
            if case .failed = session.core.phase { return true }
            return false
        }
        let second = refusal()
        check(second.contains("does not compile yet"), "the refusal should say it does not compile: \(second)")
        check((try? String(contentsOfFile: file, encoding: .utf8)) == changed, "a refused drag wrote to the file")

        // Mended into a text that is neither of the two before it, it
        // reloads, and that text is the one handed over: the text on stage
        // moves with each compile that lands, and is not the first one kept.
        let mended = source + "// mended, with a cafe\u{301} in a note\n"
        try! mended.write(toFile: file, atomically: true, encoding: .utf8)
        wait("the reload of the mended file") {
            guard session.core.isSettled, case .idle = session.core.phase else { return false }
            return (try? session.readSource()).map { Array($0.utf8) == Array(mended.utf8) } == true
        }

        // The same text to Swift, and other bytes: the accent in the note
        // written as one scalar where it was two. Every place after it is a
        // byte earlier, so the file is not the text on stage.
        let respelled = source + "// mended, with a caf\u{e9} in a note\n"
        check(respelled == mended && Array(respelled.utf8) != Array(mended.utf8),
              "the two spellings should be equal as text and different as bytes")
        try! Data(respelled.utf8).write(to: URL(fileURLWithPath: file))
        let third = refusal()
        check(third.contains("has changed") || third.contains("being rebuilt"),
              "a file respelled under the sketch should be refused: \(third)")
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

    /// Stands in for the live session: the sketch that is running, the file it
    /// came from, and the tuned parameters it would carry across a reload.
    @MainActor
    private final class StubHost: ShapeDragHost {
        var currentSketch: Sketch?
        let sourcePath: String
        var recorded: [String: ParamStored] = [:]
        /// Whether the next writes are refused, as a file that cannot be
        /// written would refuse them.
        var failsWrites = false
        init(sketch: Sketch, path: String) {
            self.currentSketch = sketch
            self.sourcePath = path
        }
        var sourceName: String { (sourcePath as NSString).lastPathComponent }
        func readSource() throws -> String {
            try String(contentsOfFile: sourcePath, encoding: .utf8)
        }
        func writeSource(_ text: String) throws {
            if failsWrites { throw SourceFile.Failure.readOnly }
            try text.write(toFile: sourcePath, atomically: true, encoding: .utf8)
        }
        func recordParam(_ name: String, _ value: ParamStored) { recorded[name] = value }
    }

    private static func check(_ condition: Bool, _ message: @autoclosure () -> String) {
        if !condition { fail(message()) }
    }

    private static func fail(_ message: String) -> Never {
        FileHandle.standardError.write(Data("OllinLive dragtest: FAIL: \(message)\n".utf8))
        exit(1)
    }
}
