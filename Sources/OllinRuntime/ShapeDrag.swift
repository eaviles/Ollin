// Dragging a shape on the canvas and having its source change.
//
// The framework says which shape the pointer is over, which line drew it, and
// where its handles are (`SourcePick`); the rewriter turns a distance into new
// numbers in the text (`SourceEdit`). This is what joins them: it holds the
// drag and hands the edited text to the host, which puts it wherever its
// source lives. Under the live host that is the file, and the watcher reloads
// it like any other save; on the performance stage it is the editor's buffer,
// and the host evaluates it.
//
// Nothing here reaches into the sketch's memory to move anything. The text is
// the only thing that changes, which is why the shape stays where the drag
// left it after a reload, and why undo is the editor's own undo. The one
// exception is a coordinate written as a parameter's name, which adjusts that
// parameter instead: there is no number on the line to write, and the
// parameter is where the value lives.

import AppKit
import Foundation
import Observation
import Ollin
import SwiftUI

/// What the dragger needs from the host around it: the sketch running right
/// now, the text it was built from, wherever that text lives, and somewhere
/// to record a parameter it turns. A protocol so both live hosts share one
/// controller, and so a headless test can drive the whole of it without a
/// window.
@MainActor
package protocol ShapeDragHost: AnyObject {
    var currentSketch: Sketch? { get }
    /// The name the source goes by (`Sketch.swift`). A shape's site is matched
    /// by that name and never by a path, since a live compile builds from a
    /// copy.
    var sourceName: String { get }
    /// The text the sketch on stage was built from, as it stands now. A host
    /// that cannot hand it over throws a `ShapeDragRefusal` saying why.
    func readSource() throws -> String
    /// Where a place in the text the sketch was built from stands in the text
    /// `readSource()` hands over. The two are one text until the host saves
    /// parameter values into it without rebuilding; after that a line above
    /// the shape may have grown or shrunk, and the host is the one that knows
    /// by how much. `nil` when what stood at that place was itself replaced.
    func place(line: Int, column: Int) -> (line: Int, column: Int)?
    /// Put the edited text where the source lives: the file, or the editor's
    /// buffer. What follows (a reload, an evaluation) is the host's to do.
    func writeSource(_ text: String) throws
    func recordParam(_ name: String, _ value: ParamStored)
}

extension ShapeDragHost {
    /// A host whose source is always the built text: every place is its own.
    package func place(line: Int, column: Int) -> (line: Int, column: Int)? { (line, column) }
}

/// Why a host would not hand its source over or take an edit, in one sentence
/// for the person at the pointer.
package struct ShapeDragRefusal: Error {
    package let sentence: String
    package init(_ sentence: String) { self.sentence = sentence }
}

/// The live hosts' shape dragger: hold Command to see what the pointer is
/// over, drag the shape to move it, a corner to resize it, or the knob above it
/// to turn it, and the numbers in the source change. With the shape outlined,
/// `⌘]` and `⌘[` move its line past the neighboring shape's, and with Shift
/// held all the way to the front or the back.
@MainActor
@Observable
package final class ShapeDragController: ShapeDragging {

    /// Which of the three things a press started.
    package enum Gesture: Equatable {
        case move
        case resize(SourceHandle)
        case turn(SourceHandle)
    }

    /// The shape under the pointer, as a closed outline in canvas points.
    package private(set) var outline: [Vector2] = []
    /// Where the drag would leave the shape, while one is under way.
    package private(set) var preview: [Vector2] = []
    /// What can be taken hold of on that shape, in canvas points.
    package private(set) var handles: [SourceHandle] = []
    /// The handle under the pointer right now, if any.
    package private(set) var handleUnderPointer: SourceHandle?
    /// `Sketch.swift:42`, the place the shape was written.
    package private(set) var label: String?
    /// How far the shape has been dragged so far, in canvas points.
    package private(set) var offset = Vector2.zero
    package private(set) var isDragging = false
    /// Why the last drag could not be written, in one sentence.
    package private(set) var note: String?
    /// Whether the modifier is held (or a drag is under way), which is when
    /// the running sketch records where each shape was written. A host whose
    /// pointer is usually somebody else's, the editor over the stage, reads
    /// this to let the pointer through to the canvas. A drag that outlives
    /// the modifier keeps it armed until the drag ends, and no longer.
    package private(set) var isArmed = false
    /// Whether the modifier is held right now, as the canvas last said. Kept
    /// apart from `isArmed`, which a drag under way holds up on its own, so
    /// that the drag's end can read whether the modifier went up during it.
    @ObservationIgnored private var modifierHeld = false

    /// How near a handle the pointer has to be, in canvas points.
    package static let grabRadius = 11.0

    @ObservationIgnored private let session: any ShapeDragHost
    /// The host's name, for what it prints when a drag lands.
    @ObservationIgnored private let hostName: String
    @ObservationIgnored private var pick: SourcePick?
    @ObservationIgnored private var hovered: SourcePick?
    /// The sketch each of those was picked from. A pick names a line of the
    /// text that sketch was built from, so it is good for that sketch alone:
    /// a reload that lands while a shape is held puts another sketch on
    /// stage, built from other text, and the held pick's line means something
    /// else there. Held weakly, so a sketch that is gone compares as gone
    /// rather than as whatever was allocated where it stood.
    @ObservationIgnored private weak var pickedFrom: Sketch?
    @ObservationIgnored private weak var hoveredFrom: Sketch?
    /// Where the pointer last was, so a shape can be found again under it
    /// after the sketch has been rebuilt with the pointer still.
    @ObservationIgnored private var lastPointer: Vector2?
    @ObservationIgnored private var gesture = Gesture.move
    @ObservationIgnored private var start = Vector2.zero
    @ObservationIgnored private var factor = Vector2(1, 1)
    @ObservationIgnored private var angle = 0.0
    @ObservationIgnored private var noteHide: Task<Void, Never>?

    package init(session: any ShapeDragHost, hostName: String = "Ollin") {
        self.session = session
        self.hostName = hostName
    }

    // MARK: What the canvas tells it

    package func modifierChanged(held: Bool, at canvasPoint: Vector2?) {
        modifierHeld = held
        arm(held || isDragging)
        guard held else {
            if !isDragging { clear() }
            return
        }
        if let canvasPoint { pointerHovered(at: canvasPoint) }
    }

    package func pointerHovered(at canvasPoint: Vector2) {
        lastPointer = canvasPoint
        guard let sketch = session.currentSketch else { return }
        // A reload brings a new sketch that is not recording yet; arming it
        // here means the next frame answers, which is the next few
        // milliseconds.
        guard sketch.tracksSourceSites else { arm(true); return }
        // A handle stands outside the shape it belongs to, so the pointer over
        // one finds nothing underneath. Keep the shape that put it there.
        if let hovered, let handle = hovered.handle(at: canvasPoint, within: Self.grabRadius) {
            handleUnderPointer = handle
            return
        }
        handleUnderPointer = nil
        let found = sketch.sourcePick(at: canvasPoint)
        // Between the shape and its handles the pointer is over nothing at
        // all. Keep the outline there, or a corner could never be reached;
        // another shape under the pointer still takes over.
        if found == nil, let hovered, hovered.keepsHover(at: canvasPoint, slack: Self.grabRadius) {
            return
        }
        show(found, from: sketch)
    }

    package func dragBegan(at canvasPoint: Vector2) -> Bool {
        guard let sketch = session.currentSketch else { return false }
        guard sketch.tracksSourceSites else { arm(true); return false }
        // A handle of the shape already outlined takes the press first.
        if let hovered, let handle = hovered.handle(at: canvasPoint, within: Self.grabRadius) {
            // The outlined shape is still the one picked from the sketch
            // that outlined it, which may no longer be the one on stage.
            begin(hovered, handle.kind == .resize ? .resize(handle) : .turn(handle), at: canvasPoint,
                  from: hoveredFrom)
            return true
        }
        guard let found = sketch.sourcePick(at: canvasPoint) else {
            clear()
            return false                      // nothing here: leave the click alone
        }
        begin(found, .move, at: canvasPoint, from: sketch)
        return true
    }

    package func dragMoved(to canvasPoint: Vector2) {
        guard isDragging, let pick else { return }
        offset = canvasPoint - start
        switch gesture {
        case .move:
            preview = outline.map { $0 + offset }
        case .resize(let handle):
            factor = pick.sizeFactor(for: handle, canvasDelta: offset) ?? Vector2(1, 1)
            preview = pick.resized(by: factor)
        case .turn:
            angle = pick.turnAngle(from: start, to: canvasPoint)
            preview = pick.turned(by: angle)
        }
    }

    package func dragEnded() {
        isDragging = false
        let landed = preview
        defer {
            offset = .zero; preview = []; factor = Vector2(1, 1); angle = 0; pick = nil
            // A modifier released during the drag held the arming up for the
            // drag alone: with the drag over, the controller stands down as it
            // would have on the release, or the editor would go on ignoring
            // clicks until the next modifier event.
            if !modifierHeld { arm(false); clear() }
        }
        guard let pick else { return }
        guard pickedFrom === session.currentSketch else {
            say("The sketch was rebuilt while the shape was held, so the drag has nothing to write to. Drag again.")
            return
        }
        let wrote: Bool
        switch gesture {
        case .move:
            guard offset.length > 0.01 else { return }
            wrote = writeMove(pick, by: pick.numbersDelta(forCanvasDelta: offset))
        case .resize:
            guard abs(factor.x - 1) > 1e-4 || abs(factor.y - 1) > 1e-4 else { return }
            let size = factor
            wrote = write(pick) { text, place in
                try SourceEdit.resizing(text, line: place.line, column: place.column,
                                        move: pick.site.move, by: size)
            }
        case .turn:
            guard abs(angle) > 1e-4 else { return }
            let turn = angle
            wrote = write(pick) { text, place in
                try SourceEdit.turning(text, line: place.line, column: place.column,
                                       move: pick.site.move, by: turn)
            }
        }
        // The outline follows the shape to where the drag left it, so the
        // moment between the save and the reload does not read as a snap back.
        if wrote, !landed.isEmpty {
            outline = landed
            hovered = nil
            handles = []
        }
    }

    package func reorderHovered(_ step: SourceReorderStep) -> Bool {
        guard var hovered, !isDragging else { return false }
        if hoveredFrom !== session.currentSketch {
            // The outline is the last sketch's (a key pressed a second time,
            // after the first one's rebuild landed, with the pointer still).
            // Look again where the pointer is, in the sketch on stage now;
            // one that has not drawn a tracked frame yet has nothing to say,
            // and is asked to start.
            guard let sketch = session.currentSketch, let point = lastPointer,
                  sketch.tracksSourceSites, let found = sketch.sourcePick(at: point) else {
                if session.currentSketch?.tracksSourceSites == false { arm(true) }
                say("The sketch was rebuilt since this shape was outlined. Press again, or point at it again.")
                clear()
                return true
            }
            show(found, from: sketch)
            hovered = found
        }
        guard let source = read(hovered) else { return true }
        let place = source.place
        do {
            let moved = try SourceEdit.reordering(source.text, line: place.line,
                                                  column: place.column, by: step)
            try session.writeSource(moved.text)
            let way = (step == .forward || step == .toFront) ? "forward" : "back"
            let count = moved.steps == 1 ? "one shape" : "\(moved.steps) shapes"
            print("\(hostName): moved the shape at \(source.name):\(place.line) \(way) past \(count) ✓")
            if let stopped = moved.stoppedBy {
                say("Moved \(way) past \(count), then stopped at \(stopped).")
            }
            // The line the outline names has moved; the reload will re-pick.
            label = "\(source.name):\(moved.line)"
        } catch let failure as SourceEdit.Failure {
            say(Self.sentence(for: failure, at: place.line, in: source.name))
        } catch let refusal as ShapeDragRefusal {
            say(refusal.sentence)
        } catch {
            say("Could not write \(source.name): \(error.localizedDescription)")
        }
        return true
    }

    // MARK: Writing it down

    /// Hand the new text to the host, and say whether anything changed. The
    /// live host saves it and its watcher reloads the sketch, the same path any
    /// other edit takes; the performance host puts it in the buffer and
    /// evaluates.
    @discardableResult
    private func write(_ pick: SourcePick,
                       _ change: (String, (line: Int, column: Int)) throws -> String) -> Bool {
        guard let source = read(pick) else { return false }
        do {
            let edited = try change(source.text, source.place)
            // A drag too small to change a whole number writes nothing at all.
            guard edited != source.text else { return false }
            try session.writeSource(edited)
            print("\(hostName): changed the shape at \(source.name):\(source.place.line) ✓")
            return true
        } catch let failure as SourceEdit.Failure {
            say(Self.sentence(for: failure, at: source.place.line, in: source.name))
        } catch let refusal as ShapeDragRefusal {
            say(refusal.sentence)
        } catch {
            say("Could not write \(source.name): \(error.localizedDescription)")
        }
        return false
    }

    /// A move, which is the one gesture that has somewhere else to go: a
    /// coordinate written as a parameter's name adjusts that parameter instead of being
    /// refused, which costs no recompile.
    private func writeMove(_ pick: SourcePick, by delta: Vector2) -> Bool {
        guard let source = read(pick) else { return false }
        let line = source.place.line
        do {
            let plan = try SourceEdit.planningMove(source.text, line: line,
                                                   column: source.place.column,
                                                   move: pick.site.move, by: delta)
            if let refused = plan.refused {
                say(Self.sentence(for: .computed(argument: refused), at: line,
                                  in: source.name))
                return false
            }
            // One parameter standing at both coordinates can take one distance
            // only, and a drag asks it for two, a drag straight across
            // included: the coordinate it does not move is a distance of none.
            var asked: [String: Double] = [:]
            for named in plan.names {
                if let other = asked[named.name], abs(other - named.delta) > 1e-9 {
                    say("\(source.name):\(line) places this shape with \(named.name) both across "
                        + "and down, so one drag cannot move it two ways.")
                    return false
                }
                asked[named.name] = named.delta
            }
            // A name the drag does not move (the x of a drag straight down) is
            // not turned, and is not marked as if it had been.
            let moving = plan.names.filter { abs($0.delta) > 1e-9 }
            // Every name has to be a parameter before any of them moves, so a drag
            // that cannot be carried out whole changes nothing at all.
            if let missed = moving.first(where: { parameter($0, pick: pick) == nil }) {
                say(Self.sentence(for: .computed(argument: missed.name), at: line,
                                  in: source.name))
                return false
            }
            // Each parameter once, however many coordinates name it.
            var distances: [String: SourceEdit.MovePlan.Named] = [:]
            for named in moving where distances[named.name] == nil { distances[named.name] = named }
            // The text first: a write that fails must leave the parameters as
            // they were, or the drag would have half happened.
            if plan.text != source.text { try session.writeSource(plan.text) }
            var turned = false
            for named in moving where distances[named.name] == named {
                if setParameter(named, pick: pick) { turned = true }
                distances[named.name] = nil
            }
            // A drag that wrote nothing and turned nothing went nowhere (a
            // stepped parameter asked for less than half its step).
            guard plan.text != source.text else { return turned }
            print("\(hostName): moved the shape at \(source.name):\(line) ✓")
            return true
        } catch let failure as SourceEdit.Failure {
            say(Self.sentence(for: failure, at: line, in: source.name))
        } catch let refusal as ShapeDragRefusal {
            say(refusal.sentence)
        } catch {
            say("Could not write \(source.name): \(error.localizedDescription)")
        }
        return false
    }

    /// The source the shape was written in, when this host owns it and can
    /// hand it over right now, with the shape's place in it: the line and
    /// column the sketch gave, carried through whatever the host has saved
    /// into the text since the sketch was built.
    private func read(_ pick: SourcePick) -> (name: String, text: String, place: (line: Int, column: Int))? {
        let name = session.sourceName
        guard pick.site.fileName == name else {
            // A shape drawn from another file (a helper, or the framework's own
            // drawing) has numbers this host does not own.
            say("That shape is drawn in \(pick.site.fileName), not in \(name).")
            return nil
        }
        do {
            let text = try session.readSource()
            guard let place = session.place(line: pick.site.line, column: pick.site.column) else {
                say("\(name):\(pick.site.line) was written over by a save of parameters since this "
                    + "frame was drawn, so the shape's place in it is not known until the sketch is rebuilt.")
                return nil
            }
            return (name, text, place)
        } catch let refusal as ShapeDragRefusal {
            say(refusal.sentence)
        } catch {
            say("Could not read \(name).")
        }
        return nil
    }

    // MARK: A coordinate that is a parameter

    /// The `Param<Double>` a coordinate names, when the value it holds is the
    /// one the frame drew with. The equality is what keeps a local variable
    /// that shadows a parameter's name from moving the wrong thing.
    private func parameter(_ named: SourceEdit.MovePlan.Named,
                      pick: SourcePick) -> (ParamHandle, ParamControl.Slider)? {
        guard let sketch = session.currentSketch, let placedAt = pick.placedAt else { return nil }
        guard let handle = sketch.parameters().first(where: { $0.name == named.name }) else { return nil }
        guard case .slider(let slider) = handle.control else { return nil }
        let drawn = named.isAcross ? placedAt.x : placedAt.y
        guard abs(slider.read() - drawn) <= 1e-6 * Swift.max(1, abs(drawn)) else { return nil }
        return (handle, slider)
    }

    /// Turn it by the drag, the way the inspector row does, and remember the
    /// new value so the next reload keeps it. `false` when the parameter is
    /// where it was: its own step or its range held it, and a value that did
    /// not move is not a turn.
    @discardableResult
    private func setParameter(_ named: SourceEdit.MovePlan.Named, pick: SourcePick) -> Bool {
        guard let (handle, slider) = parameter(named, pick: pick) else { return false }
        // A pointer's travel is sixteen digits of canvas, and the parameter
        // would hold every one of them. It lands on the grid of the travel
        // itself: how far one canvas point moves this number, under whatever
        // transform the shape was drawn in.
        let before = slider.read()
        let perPoint = pick.numbersPerCanvasPoint(across: named.isAcross)
        slider.write(slider.landed(before + named.delta, perPoint: perPoint))
        guard slider.read() != before else { return false }
        session.recordParam(handle.name, handle.param.stored)
        print("\(hostName): turned \(handle.name) to "
            + SourceEdit.written(slider.read(), fractionDigits: 2) + " ✓")
        return true
    }

    /// What to tell someone whose drag went nowhere. Each one names the thing
    /// standing where a number would have to be, because that is the only way
    /// to see why the shape did not move.
    package static func sentence(for failure: SourceEdit.Failure, at line: Int, in file: String) -> String {
        switch failure {
        case .computed(let argument), .notAPoint(let argument):
            return "\(file):\(line) places this shape with \(argument), so there is no number to move."
        case .callNotFound:
            return "\(file):\(line) has changed since that frame was drawn."
        case .missingArgument:
            return "\(file):\(line) does not carry the numbers this shape needs."
        case .nothingToSize:
            return "\(file):\(line) does not say how big this shape is."
        case .nothingToTurn:
            return "\(file):\(line) does not say which way this shape faces."
        case .alreadyAtTheEdge:
            return "\(file):\(line) is already at that end of its block; nothing to move it past."
        case .blockedBy(let statement):
            return "\(file):\(line) cannot move past \(statement), which is more than a line of ink."
        case .inkUnknown(let statement):
            return "\(file):\(line) would cross \(statement), and nothing above says what this shape was drawn with."
        case .notAlone(let text):
            return "\(file):\(line) shares its line with more than the shape: \(text)"
        }
    }

    // MARK: State

    /// Turn per-shape recording on or off in the running sketch. Off is the
    /// resting state, so a sketch nobody is editing pays nothing for this.
    private func arm(_ on: Bool) {
        session.currentSketch?.tracksSourceSites = on
        isArmed = on
    }

    private func begin(_ found: SourcePick, _ gesture: Gesture, at canvasPoint: Vector2,
                       from sketch: Sketch?) {
        show(found, from: sketch)
        pick = found
        pickedFrom = sketch
        self.gesture = gesture
        start = canvasPoint
        offset = .zero
        factor = Vector2(1, 1)
        angle = 0
        preview = found.outline
        isDragging = true
    }

    private func show(_ found: SourcePick?, from sketch: Sketch?) {
        guard let found else { clear(); return }
        hovered = found
        hoveredFrom = sketch
        outline = found.outline
        handles = found.handles
        // The line as the source reads now, which is the one to look for.
        // Only the host's own source has moved under a save; a shape drawn
        // from another file stands on the line its site says.
        let own = found.site.fileName == session.sourceName
        let line = (own ? session.place(line: found.site.line, column: found.site.column)?.line : nil)
            ?? found.site.line
        label = "\(found.site.fileName):\(line)"
    }

    private func clear() {
        hovered = nil
        outline = []
        handles = []
        handleUnderPointer = nil
        label = nil
    }

    private func say(_ message: String) {
        note = message
        FileHandle.standardError.write(Data("\(hostName): \(message)\n".utf8))
        noteHide?.cancel()
        noteHide = Task { [weak self] in
            try? await Task.sleep(for: .seconds(4))
            guard !Task.isCancelled else { return }
            self?.note = nil
        }
    }
}

/// What a Command-drag looks like: the shape under the pointer outlined where
/// it stands, its handles on the corners and above it, and, while it is being
/// dragged, a second outline where it would land. A SwiftUI sibling of the
/// canvas, never drawn into it, so it cannot reach an export or a recording.
package struct ShapeDragOverlay: View {
    let controller: ShapeDragController
    /// The sketch's own size, which the outline is measured in.
    let canvas: CGSize
    /// The size the canvas is shown at, which may be smaller.
    let display: CGSize

    package init(controller: ShapeDragController, canvas: CGSize, display: CGSize) {
        self.controller = controller
        self.canvas = canvas
        self.display = display
    }

    package var body: some View {
        ZStack(alignment: .topLeading) {
            if !controller.outline.isEmpty {
                let scale = CGSize(width: display.width / max(canvas.width, 1),
                                   height: display.height / max(canvas.height, 1))
                let points = controller.outline.map { on(screen: $0, scale) }
                // Where the shape stands. It goes dashed and faint under a drag,
                // so the solid one is always the one that will be written.
                outline(points)
                    .stroke(OllinInspector.accent.opacity(controller.isDragging ? 0.35 : 0.9),
                            style: StrokeStyle(lineWidth: 1.5,
                                               dash: controller.isDragging ? [4, 3] : []))
                if controller.isDragging {
                    outline(controller.preview.map { on(screen: $0, scale) })
                        .stroke(OllinInspector.accent, lineWidth: 1.5)
                }
                if !controller.isDragging {
                    ForEach(Array(controller.handles.enumerated()), id: \.offset) { _, handle in
                        grip(handle, at: on(screen: handle.position, scale))
                    }
                }
                if let label = controller.label, let corner = points.first {
                    Text(label)
                        .font(.system(size: 11, weight: .medium, design: .monospaced))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 3)
                        .background(.thinMaterial, in: .rect(cornerRadius: 5))
                        .offset(x: corner.x, y: max(0, corner.y - 24))
                }
            }
            if let note = controller.note {
                Text(note)
                    .font(.system(size: 12))
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .background(.thinMaterial, in: .capsule)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
                    .padding(.bottom, 18)
                    .transition(.opacity)
            }
        }
        .frame(width: display.width, height: display.height, alignment: .topLeading)
        .animation(.easeOut(duration: 0.15), value: controller.note)
        .allowsHitTesting(false)
    }

    /// A corner grip is a small square; the one that turns the shape is a
    /// circle standing clear above it, so the two never read as the same thing.
    @ViewBuilder
    private func grip(_ handle: SourceHandle, at point: CGPoint) -> some View {
        let under = controller.handleUnderPointer == handle
        let side = under ? 11.0 : 8.0
        Group {
            if handle.kind == .resize {
                Rectangle()
                    .fill(.background)
                    .frame(width: side, height: side)
                    .overlay(Rectangle().stroke(OllinInspector.accent, lineWidth: 1.5))
            } else {
                Circle()
                    .fill(.background)
                    .frame(width: side + 2, height: side + 2)
                    .overlay(Circle().stroke(OllinInspector.accent, lineWidth: 1.5))
            }
        }
        .position(point)
    }

    private func on(screen point: Vector2, _ scale: CGSize) -> CGPoint {
        CGPoint(x: point.x * scale.width, y: point.y * scale.height)
    }

    private func outline(_ points: [CGPoint]) -> SwiftUI.Path {
        SwiftUI.Path { path in
            guard let first = points.first else { return }
            path.move(to: first)
            for point in points.dropFirst() { path.addLine(to: point) }
            path.closeSubpath()
        }
    }
}
