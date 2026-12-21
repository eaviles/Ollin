import Foundation
import CoreGraphics
import Metal
import simd
import COllinShaders   // OllinParticle (the GPU particle struct, shared with the shaders)

/// How a sketch's preview window behaves and is sized, relative to its
/// `canvasSize`. `.auto` and `.fixed` are fixed-size (export-first): the window
/// is locked and the canvas matches it. `.resizable` is screen-first: the window
/// is freely resizable and the canvas follows it.
public enum WindowMode: Sendable {
    /// Shrink `canvasSize` by the largest clean fraction (1, ¾, ½, …) that fits the
    /// screen: 1:1 on a roomy display, smaller on a laptop. Not resizable. The default.
    case auto
    /// A fixed fraction of `canvasSize` (1 = actual size, 0.5 = half), regardless of
    /// the screen. Not resizable. Use for a specific preview zoom.
    case fixed(Double)
    /// A freely resizable window; the canvas follows the window size live (drive it
    /// with `scale` / `width` / `height`). Opens at the auto-fit size. For sketches
    /// designed for the screen rather than a fixed export.
    case resizable
}

/// Base class for an Ollin sketch.
///
/// Subclass it, override `setup()` (once) and `draw()` (every frame), and call
/// the bare drawing functions (`background`, `stroke`, `drawCircle`, …):
///
/// ```swift
/// final class HelloCircle: Sketch {
///     override func draw() {
///         background(.white)
///         noFill()
///         stroke(.black)
///         strokeWeight(3)
///         drawCircle(width / 2, height / 2, 120)
///     }
/// }
/// ```
///
/// **Motion is the default.** `draw()` is called continuously at the display's
/// refresh rate — you don't opt in to animation. Useful temporal state is ready
/// to use without any setup: `frameCount`, `time`, `deltaTime`, `frameRate`.
/// Swap `radius: 120` for `radius: 120 + sin(time) * 40` and it just animates.
/// Use `noLoop()` for the rare still-image case.
///
/// Main-actor isolated: `setup()`/`draw()`/`mousePressed()` run on the main
/// thread (the display-driven draw callback), so subclasses' overrides are
/// main-actor too — which is what a sketch wants anyway.
@MainActor
open class Sketch {

    // MARK: Canvas size (logical points)

    /// Current canvas width in points. Updates live on window resize.
    public internal(set) var width: Double = 0
    /// Current canvas height in points. Updates live on window resize.
    public internal(set) var height: Double = 0

    /// A resolution-relative scale factor, `min(width, height) / 1000`. Multiply
    /// sizes by it so a sketch authored against a ~1000pt reference keeps its
    /// proportions at any canvas size (and scales up cleanly for hi-res export).
    public var scale: Double { Swift.min(width, height) / 1000 }

    /// The shorter canvas edge, `min(width, height)`: the length that decides
    /// how big something can be and still fit whichever way the canvas turns.
    /// `shortSide * 0.4` sizes a centerpiece the same on a square, a wide, and
    /// a tall canvas.
    public var shortSide: Double { Swift.min(width, height) }

    /// The longer canvas edge, `max(width, height)`. See `shortSide`.
    public var longSide: Double { Swift.max(width, height) }

    /// The center of the canvas, `(width / 2, height / 2)`.
    public var center: Vector2 { Vector2(width / 2, height / 2) }

    /// The canvas as a `Rectangle`, `(0, 0, width, height)` — terse for a physics
    /// `World`'s bounds, clamping, or hit-testing.
    public var bounds: Rectangle { Rectangle(x: 0, y: 0, width: width, height: height) }

    /// The canvas point at normalized coordinates: `uv(0, 0)` is the top-left
    /// corner, `uv(1, 1)` the bottom-right, `uv(0.5, 0.5)` the center. State a
    /// layout as proportions and it never reads `width`/`height` (the same
    /// 0…1, top-left space per-pixel shader code sees). Values outside 0…1
    /// land off-canvas proportionally. Sugar over `bounds.point(u:v:)`, whose
    /// `uv(of:)` inverse normalizes a point back (e.g. the mouse).
    public func uv(_ u: Double, _ v: Double) -> Vector2 {
        Vector2(u * width, v * height)
    }

    // MARK: Temporal state (motion is first-class)

    /// Number of frames drawn so far (1 during the first `draw()`).
    public internal(set) var frameCount: Int = 0
    /// Seconds elapsed since the sketch started.
    public internal(set) var time: Double = 0
    /// Seconds elapsed since the previous frame.
    public internal(set) var deltaTime: Double = 0
    /// The clock reading of the frame before this one, held exactly rather than
    /// worked out as `time - deltaTime`: those two differ by a rounding error,
    /// and that error is enough to let `every(_:phase:)` count one crossing
    /// twice when a frame lands on it. The first frame has no frame before it,
    /// so it borrows `time - deltaTime` there, which is what puts the start of
    /// the clock on the far side of the crossing at zero.
    var previousTime: Double = 0
    /// Smoothed frames-per-second estimate.
    public internal(set) var frameRate: Double = 0

    // MARK: Windows of its own layers

    /// The windows this sketch asked for (`makeWindow(showing:title:)`), which the
    /// run that draws it opens beside its own and closes when the sketch goes.
    var layerWindows: [SketchWindow] = []

    // MARK: Pointer (input)

    /// Cursor x in sketch coordinates (points, top-left origin). Seeded from the
    /// cursor's actual position when the sketch opens, then updated as the
    /// pointer moves over the canvas.
    public internal(set) var mouseX: Double = 0
    /// Cursor y in sketch coordinates (points, top-left origin, y-down).
    public internal(set) var mouseY: Double = 0
    /// The cursor as one point, `(mouseX, mouseY)`: the form the geometry calls
    /// take directly.
    ///
    /// ```swift
    /// drawLine(center, mouse)
    /// if circle.contains(mouse) { … }
    /// ```
    public var mouse: Vector2 { Vector2(mouseX, mouseY) }
    /// Where the cursor was when the previous frame drew, for measuring motion:
    /// `mouse - previousMouse` is this frame's drag, and its `length` the speed
    /// of the hand.
    ///
    /// ```swift
    /// drawLine(previousMouse, mouse)      // ink follows the pointer
    /// ```
    ///
    /// On the first frame it equals `mouse`, so the first delta is zero rather
    /// than a jump from the corner. It holds the canvas-space position the
    /// window reported; a remap inside `draw()` (a view box, `viewControl`)
    /// applies to `mouse` for that frame only and never lands here.
    public internal(set) var previousMouse: Vector2 = .zero
    /// The raw pointer at the last `advance`, the value `previousMouse` takes
    /// next frame (see the snapshot in `advance`).
    private var pointerAtLastAdvance: Vector2 = .zero
    /// Whether a mouse button is currently held down over the canvas. Poll it
    /// in `draw()` for continuous response while the button is held — dragging,
    /// painting, steering — alongside `mouseX`/`mouseY`, which keep updating
    /// through the drag; the `mousePressed()`/`mouseReleased()` hooks fire once
    /// per press, not continuously.
    public internal(set) var mouseIsPressed = false

    /// Whether the secondary (right) mouse button is held over the canvas. The
    /// `cameraControl()` rig pans on a right-drag (as well as a modifier-drag);
    /// a sketch can also poll it for its own secondary action.
    public internal(set) var rightMouseIsPressed = false

    /// How hard the pointer is being pressed, `0` (nothing held) to `1` (as hard
    /// as the device reports). On a pressure-sensing device (a Force Touch
    /// trackpad, a pen tablet) it varies continuously through a press, which is
    /// what `StrokeDynamics.pressure(...)` reads to make a mark swell under a
    /// heavier hand. On a device that can't measure pressure it is simply `1`
    /// while a button is down, so a pressure-driven sketch still draws, just at
    /// one weight. Check `pressureIsAvailable` to pick a different driver
    /// (`.speed(...)` works anywhere) when there's nothing to feel.
    public internal(set) var pressure: Double = 0

    /// Whether the device sending pointer events can actually measure pressure.
    /// `false` until the first press says otherwise: the answer comes from the
    /// event rather than the machine, so plugging in a tablet mid-sketch updates
    /// it.
    public internal(set) var pressureIsAvailable = false

    /// The stylus: how far it is leaning, how far its barrel is turned, whether
    /// the end on the tablet is the eraser, and whether it is over the tablet
    /// at all. See ``Stylus``.
    ///
    /// How hard it is pressed is ``pressure`` rather than a member here, since
    /// a trackpad measures that too and no trackpad has a lean.
    public internal(set) var stylus = Stylus()

    /// How far the scroll wheel (or a trackpad two-finger scroll) moved this frame,
    /// summed since the last frame; `0` when nothing scrolled. Positive is a scroll
    /// up. Read it in `draw()` (it is a per-frame value, like `mouseX`); the
    /// `cameraControl()` rig reads it to dolly. The `mouseScrolled()` hook fires per
    /// event for one-shot response.
    public internal(set) var scrollDeltaY: Double = 0

    /// How much two fingers pinching on the trackpad changed the size this
    /// frame, as a factor: `1` while nothing pinches, `1.1` when the fingers
    /// spread a tenth farther apart, `0.9` as they close. Every pinch since the
    /// last frame is multiplied in, so `zoom *= pinchScale` in `draw()` follows
    /// the fingers exactly. The `fingersPinched()` hook fires per event.
    ///
    /// The phone showing this sketch (`PhoneDevice.show(_:)`) sends its
    /// two-finger pinch here too. `viewControl()` and `cameraControl()` zoom
    /// with it the way they zoom with the scroll wheel.
    public internal(set) var pinchScale: Double = 1

    /// How far two fingers turned on the trackpad this frame, in radians:
    /// `0` while nothing turns, positive clockwise on the screen, the
    /// direction `rotate(_:)` turns. Every turn since the last frame is added
    /// in, so `angle += turnAngle` followed by `rotate(angle)` keeps a shape
    /// under the fingers. The `fingersTurned()` hook fires per event.
    ///
    /// The phone showing this sketch sends its two-finger turn here too.
    public internal(set) var turnAngle: Double = 0

    /// The paths of files dropped on the window since the last call, oldest
    /// first, as `String` paths, and reading them empties the list.
    ///
    /// Anything the Finder can hand over arrives: a picture to `loadImage`, a
    /// clip, a font, a table. The window takes the drop wherever the sketch is
    /// running, and `mouseX`/`mouseY` hold where the last drop landed. Poll it
    /// in `draw()`, or override `filesDropped()` to be told at the drop.
    ///
    /// ```swift
    /// override func draw() {
    ///     for path in droppedFiles() {
    ///         if let picture = try? loadImage(path) { pictures.append(picture) }
    ///     }
    /// }
    /// ```
    public func droppedFiles() -> [String] {
        defer { droppedFileInbox.removeAll() }
        return droppedFileInbox
    }
    var droppedFileInbox: [String] = []

    /// The paths picked through ``chooseFiles(withExtensions:allowsMultiple:)``
    /// since the last call, oldest first, and reading them empties the list.
    ///
    /// Poll it in `draw()`, or override ``filesChosen()`` to be told when the
    /// panel closes on a pick. A panel closed without one adds nothing.
    public func chosenFiles() -> [String] {
        defer { chosenFileInbox.removeAll() }
        return chosenFileInbox
    }
    var chosenFileInbox: [String] = []

    /// The text typed on the keyboard since the last call, oldest first, and
    /// reading it empties it.
    ///
    /// This is text the way a text field receives it rather than keys: the
    /// system's input methods compose it first, so an accent typed with a dead
    /// key (Option-E, then E) arrives as "é", a character picked in the emoji
    /// viewer arrives as itself, and Chinese or Japanese typed through an input
    /// method arrives once it is confirmed (`composingText` holds it until
    /// then). A held key repeats, as it does in a text field. Return arrives as
    /// `"\n"`, Tab as `"\t"`, and Delete as a backspace character (`"\u{8}"`),
    /// which `append(typing:)` reads as taking the last character away:
    ///
    /// ```swift
    /// var caption = ""
    /// override func draw() {
    ///     caption.append(typing: typedText())
    ///     drawText(caption + composingText, 60, 120)
    /// }
    /// ```
    ///
    /// `key`, `keyCode`, and `keyPressed()` still report the keys themselves.
    /// Override `textTyped()` to be told as text arrives. The text reaches the
    /// sketch while its canvas holds the keyboard; a headless export types
    /// nothing.
    public func typedText() -> String {
        defer { typedTextInbox = "" }
        return typedTextInbox
    }
    var typedTextInbox = ""

    /// The text an input method is composing and has not confirmed yet: the
    /// underlined reading of Japanese or Chinese before a candidate is picked,
    /// or the accent a dead key holds until the next key. Empty while nothing
    /// is being composed. Draw it after the confirmed text, the way a text field
    /// shows it; once confirmed it arrives through `typedText()` and this
    /// empties.
    public internal(set) var composingText = ""

    /// Where the sketch draws its text caret, in canvas coordinates: the bottom
    /// of the line being typed. An input method opens its list of candidates
    /// just below this point. `nil`, the default, opens the list below the
    /// pointer.
    public var caretPosition: Vector2?

    /// The modifier keys (shift, option, command, control) currently held. Combine
    /// with a drag for a modified gesture, e.g. `if modifiers.contains(.shift) { … }`.
    public internal(set) var modifiers: ModifierKeys = []

    // MARK: Keyboard (input)

    /// The character of the most recent key event — `"a"`, `" "`, `"5"` — or
    /// `nil` for a key with no printing character (an arrow, a function key),
    /// whose identity is in `keyCode` instead. Set on both press and release, so
    /// `keyPressed()`/`keyReleased()` can read which key fired.
    public internal(set) var key: Character?
    /// The named key of the most recent key event for keys that don't produce a
    /// character (`.leftArrow`, `.return`, `.escape`, …), or `nil` when the event
    /// was an ordinary character key (read `key` then).
    public internal(set) var keyCode: KeyCode?
    /// Whether any key is currently held down. Poll it in `draw()` for
    /// continuous response while a key is held (alongside `isKeyDown(_:)` for a
    /// specific key); the `keyPressed()`/`keyReleased()` hooks fire once per
    /// press, not continuously.
    public internal(set) var keyIsPressed = false

    // MARK: Configuration (override in subclasses)

    /// Window title used when booting via `OllinApp.run`. Defaults to
    /// `"Ollin - <SketchType>"` (e.g. "Ollin - HelloCircle") so the window names
    /// the running sketch; override for a custom title.
    open var title: String {
        let typeName = String(describing: type(of: self))
        return typeName == "Sketch" ? "Ollin" : "Ollin - \(typeName)"
    }
    /// The default export resolution: 1080×1080 — a 1:1 square at the 1080-pixel
    /// target common to square social/video export. The on-screen preview window
    /// scales down from this to fit the screen (the *host* computes that, not the
    /// sketch — see `OllinApp.windowSize(fitting:)`).
    public static let defaultSize = CanvasSize.square1080

    /// The render / single-frame PNG export size in pixels — the canonical
    /// resolution the sketch is authored at. Defaults to `Sketch.defaultSize`
    /// (1080² / square). **Override it** with `.square(n)`, an explicit
    /// `.size(width, height)`, or a named preset (`.uhd4K`, `.portrait1080`, …):
    ///
    /// ```swift
    /// override var canvasSize: CanvasSize { .size(1000, 600) }
    /// ```
    open var canvasSize: CanvasSize { Sketch.defaultSize }

    /// How the preview window is sized, relative to `canvasSize`. Defaults to
    /// `.auto`: it opens at 1:1 when the screen has room for the full `canvasSize`
    /// and steps down to fit otherwise, so it always fits. Override with `.fixed(_)`
    /// to pin a preview zoom, or `.resizable` for a window the user can resize,
    /// where `width` and `height` follow the view. The screen-fit itself lives
    /// in the host, so this stays pure data with no screen dependency.
    open var windowMode: WindowMode { .auto }

    /// How far above white the display can currently go, as a multiple of it:
    /// 1 means no headroom (an ordinary screen, or a sketch whose `colorOutput`
    /// is not `.extended`, which never asks for any, even while another window
    /// on the same screen holds some), 2 means values up to 2.0 are shown as
    /// highlights brighter than white. Read it to tell whether an `.extended`
    /// sketch is actually getting the range it asked for, since the system
    /// grants headroom and takes it back as the display's brightness and the
    /// surrounding content change.
    ///
    /// Live only: a headless render has no display, so it reads 1.
    public private(set) var displayHeadroom: Double = 1

    /// Where this canvas sits on the desk, in screen points, or `nil` when it
    /// sits nowhere (an export, a headless render).
    ///
    /// It is measured the way the canvas itself is: the origin is the top-left
    /// corner of the main screen, and y grows downward. So two sketches running
    /// side by side describe the same desk in the same numbers, which is what
    /// lets one world show through several windows at once.
    ///
    /// ```swift
    /// guard let mine = canvasOnScreen else { return }
    /// let onCanvas = (worldPoint - mine.corner) * (width / mine.width)
    /// ```
    ///
    /// It follows the window: drag one and the next frame reads the new place.
    /// The rectangle is the canvas's own, not the window's, so a sidebar or a
    /// title bar is already out of it. A piece being warped onto a wall is the
    /// one case where the two part company, since the warp moves the picture
    /// inside the canvas rather than the canvas across the desk.
    ///
    /// See `Examples/Installation/ManyWindows`.
    public private(set) var canvasOnScreen: Rectangle?

    /// The screen that canvas is on, in the same coordinates, or `nil` when
    /// there is no window. The room a piece has to be dragged around in, and
    /// the natural size for a world that several windows look into.
    public private(set) var screenFrame: Rectangle?

    /// Whether the system is set to reduce motion.
    ///
    /// Ollin animates by default, which is the point of `draw()` running every
    /// frame, and for some people that is a problem rather than a feature.
    /// Reading this is how a sketch offers the quieter version of itself: hold a
    /// value still, slow a drift, or drop a flash.
    ///
    /// ```swift
    /// let speed = prefersReducedMotion ? 0.1 : 1.0
    /// ```
    ///
    /// Nothing is applied for you. A sketch decides what less movement means,
    /// because only the sketch knows which of its movements carries the piece
    /// and which is decoration. The setting is read fresh, so turning it on
    /// reaches a running sketch on the next frame.
    ///
    /// A headless render always reads `false`, so an export is the same file on
    /// any machine.
    public var prefersReducedMotion: Bool { OllinAccessibility.prefersReducedMotion }

    /// What the sketch has said about itself, for somebody who cannot see it.
    ///
    /// Filled in by `describe(_:)` and `describe(_:as:in:)`, and read by the
    /// window, which hands it to the platform's accessibility layer. It stays
    /// empty until a sketch says something.
    public internal(set) var accessibleDescription = SketchDescription()

    /// How much color the finished frame carries out of the sketch. Defaults to
    /// `.standard` (8-bit sRGB, what every screen and file handles). Declare
    /// `.wide` to present through Display P3 in a floating-point drawable, so
    /// colors named outside sRGB reach the screen and gradients stop banding, or
    /// `.extended` to also keep values above 1.0 as highlights brighter than
    /// white, with an exported video written as HDR10:
    ///
    /// ```swift
    /// override var colorOutput: ColorOutput { .extended }
    /// ```
    ///
    /// Declared rather than called, because the window's drawable is built from
    /// it once. See `ColorOutput` for what each step changes.
    open var colorOutput: ColorOutput { .standard }

    /// The length of the sketch's loop in seconds, when it has one. A sketch
    /// whose motion repeats exactly (driven by `loopProgress`/`pingPong`,
    /// looping noise, or any phase built from `time`) declares its period here,
    /// and `--export-loop` renders exactly one lap, so the exported GIF or
    /// video cycles seamlessly without hand-matching `--seconds`:
    ///
    /// ```swift
    /// override var loopDuration: Double? { 6 }   // repeats every 6 seconds
    /// ```
    ///
    /// `nil` (the default) declares no loop. See `Docs/Output/Export.md`.
    open var loopDuration: Double? { nil }

    /// The spot inks a print separation splits this sketch into, when it is
    /// made for physical printing (risograph, screen printing). Declaring
    /// them lets `--export-separations` write one grayscale master per ink
    /// plus a registration-marked preview with no further flags:
    ///
    /// ```swift
    /// override var printInks: [Ink]? { [.fluorescentPink, .blue, .yellow] }
    /// ```
    ///
    /// `nil` (the default) declares none; the export then needs `--inks`.
    /// See `Docs/Output/PrintSeparations.md`.
    open var printInks: [Ink]? { nil }

    /// The printing condition this sketch is made for: the profile of the
    /// press and paper it will be printed on. Declaring it lets
    /// `--export-plates` write one grayscale plate per channel plus a proof
    /// with no further flags, and it is the profile to proof against while
    /// working:
    ///
    /// ```swift
    /// override var printProfile: ICCProfile? { .genericCMYK }
    /// ```
    ///
    /// `nil` (the default) declares none; the export then needs `--profile`.
    /// See `Docs/Output/PrintColor.md`.
    open var printProfile: ICCProfile? { nil }

    /// How far apart the two eyes stand when this sketch is exported as spatial
    /// video, and how far away they agree. Both numbers are worked out from the
    /// camera by default, which is usually enough; declare them when the piece
    /// wants a particular depth:
    ///
    /// ```swift
    /// override var stereoGeometry: StereoGeometry {
    ///     StereoGeometry(interocular: 0.1, convergence: 6)
    /// }
    /// ```
    ///
    /// See `Docs/Output/Spatial.md`.
    open var stereoGeometry: StereoGeometry { .automatic }

    /// What this piece needs to run by itself, unattended, for days. Defaults
    /// to `.off`, a sketch run at a desk for a session:
    ///
    /// ```swift
    /// override var installation: Installation { .on }
    /// ```
    ///
    /// `.on` fills the screen, hides the pointer, and keeps the display awake
    /// and the screen saver off. See `Installation` for the parts, and
    /// `Docs/Output/Installation.md` for the whole surface.
    open var installation: Installation { .off }

    /// Whether a phone or a tablet shows the control that keeps what the
    /// sketch shows: one button saves the frame as a picture, the other
    /// records a video with the sketch's sound, and both go to Photos. On by
    /// default; a piece whose screen should carry nothing of the framework's
    /// says so:
    ///
    /// ```swift
    /// override var showsCaptureControls: Bool { false }
    /// ```
    ///
    /// The control keeps the canvas, so it is never in its own picture.
    /// `saveFrame()` and `startRecording()` keep the same things from the
    /// sketch's own code, with the control shown or not. A Mac window shows no
    /// such control. See `Docs/Output/Recording.md`.
    open var showsCaptureControls: Bool { true }

    /// How far apart the pictures sit when this piece is shown as a widget.
    ///
    /// ```swift
    /// override var widgetTimeline: WidgetTimeline { .every(minutes: 15, count: 4) }
    /// ```
    ///
    /// A widget is drawn a handful of pictures at a time and shows them
    /// minutes apart, so the piece is one that changes rather than one that
    /// moves. See ``WidgetTimeline`` for what that costs and what it buys, and
    /// `Docs/Output/Widget.md` for the whole surface.
    open var widgetTimeline: WidgetTimeline { WidgetTimeline() }

    /// The moment this frame stands for.
    ///
    /// At a desk that is now, read fresh every time. On a surface that draws a
    /// picture before its moment comes, a widget being the one the framework
    /// has, it is the moment the picture will be shown, which is in the future
    /// while it is being drawn. A piece that is about the time reads this
    /// rather than `Date()`, and then reads the same on both.
    public var date: Date { heldDate ?? Date() }

    /// The moment a driver has pinned this frame to, or nil when the frame is
    /// simply now. Only a driver that draws ahead of the clock sets it.
    var heldDate: Date?

    /// The clock a shader reads, which is the sketch clock until an
    /// installation asks for it to start over.
    ///
    /// A 32-bit `float` cannot hold a second-accurate clock for long: a day in,
    /// a frame's worth of time is at the limit of what it resolves, and a week
    /// in the number does not change from one frame to the next at all. So a
    /// piece that runs for days hands its shaders a clock that starts over,
    /// while `time` itself keeps counting. See `Installation.Clock`.
    var shaderClock: Double {
        guard let period = installation.clockPeriod(loopDuration: loopDuration),
              period > 0 else { return time }
        return time.truncatingRemainder(dividingBy: period)
    }

    // MARK: Lifecycle (override in subclasses)

    /// Called once, after the canvas size is known, before the first `draw()`.
    ///
    /// It may throw. A loader that cannot read its file (`loadImage`, `loadMesh`,
    /// a font, a table) throws a `FileError`, and `setup()` lets it out with a
    /// bare `try`. A window reports the sentence
    /// the way the live hosts report a compile error (on stderr, and in a host's
    /// error strip) and holds the sketch rather than drawing it half built; a
    /// headless export fails with it. An override may leave `throws` off, so a
    /// `setup()` that throws nothing is written as it always was.
    open func setup() throws {}
    /// Called every frame. Do your drawing here.
    open func draw() {}
    /// Called once each time a mouse button is pressed over the canvas. Override
    /// to respond to clicks; `mouseX`/`mouseY` hold the press location. For
    /// continuous response while the button is held, poll `mouseIsPressed` in
    /// `draw()` instead.
    open func mousePressed() {}
    /// Called once each time a mouse button is released over the canvas;
    /// `mouseX`/`mouseY` hold the release location — the natural moment to act
    /// on a finished drag or stroke.
    open func mouseReleased() {}
    /// Called once each time the scroll wheel moves; `scrollDeltaY` holds this
    /// event's movement. Override for one-shot response (a discrete zoom step, a
    /// page); for continuous response poll `scrollDeltaY` in `draw()` instead.
    open func mouseScrolled() {}
    /// Called once each time two fingers pinch on the trackpad; `pinchScale`
    /// holds this event's own factor. Override for one-shot response (a zoom
    /// that snaps to steps); for continuous response multiply by `pinchScale`
    /// in `draw()` instead.
    open func fingersPinched() {}
    /// Called once each time two fingers turn on the trackpad; `turnAngle`
    /// holds this event's own turn, in radians. Override for one-shot response
    /// (a dial that clicks through notches); for continuous response add
    /// `turnAngle` in `draw()` instead.
    open func fingersTurned() {}
    /// Called once each time a key is pressed (auto-repeat doesn't re-fire it).
    /// Override to respond to keys; `key`/`keyCode` hold the key. For movement
    /// while a key is held, poll `isKeyDown(_:)` in `draw()` instead.
    open func keyPressed() {}
    /// Called once each time a key is released; `key`/`keyCode` hold the released
    /// key.
    open func keyReleased() {}
    /// Called each time typed text arrives: a character, a held key's repeat,
    /// an accent a dead key finished, or a confirmed input-method word.
    /// `typedText()` holds what arrived. Override to respond as it is typed; to
    /// pick it up later, read `typedText()` in `draw()` instead.
    open func textTyped() {}
    /// Called once each time files are dropped on the window. `droppedFiles()`
    /// holds their paths and `mouseX`/`mouseY` where they landed. Override to
    /// respond at the drop; to pick them up later, poll `droppedFiles()` in
    /// `draw()` instead.
    open func filesDropped() {}
    /// Called once each time the open panel that `chooseFiles(...)` showed
    /// closes on a pick. `chosenFiles()` holds the paths. A still sketch calls
    /// `redraw()` here to show what it picked.
    open func filesChosen() {}
    /// Called once after this sketch is hot-swapped in by the live-reload host,
    /// right after its `setup()`, or on its first frame when the swap carried
    /// the run and `setup()` did not run at all. Override to do reload-specific
    /// work (the default does nothing). Not called on the first launch, only on
    /// reloads.
    open func reloaded() {}

    // MARK: Extensions (the extend(...) seam)

    /// Register a lifecycle extension. Its hooks fire around each frame (see
    /// `SketchExtension`): before/after your `draw()`, and after the render with
    /// timing. The usual place is `setup()`; registering later runs the
    /// extension's `setup` immediately so it doesn't miss it.
    public func extend(_ ext: SketchExtension) {
        extensions.append(ext)
        if extensionsDidSetup { ext.setup(self) }
    }

    /// Take over the extensions `other` is running, for a swap that carries the
    /// run (see ``carryRun(from:)``). They were registered in a `setup()` that
    /// is not going to run again, so without this an overlay or a recorder a
    /// sketch installed for itself would quietly disappear on an edit. One the
    /// fresh instance already holds is left alone, so the runner re-attaching
    /// its own never doubles them, and `extensionsDidSetup` stays false, so
    /// every one of them hears `setup` again against the instance now drawing:
    /// the same thing a carried recorder already relied on.
    func adoptExtensions(from other: Sketch) {
        for ext in other.extensions where !extensions.contains(where: { $0 === ext }) {
            extensions.append(ext)
        }
    }

    // MARK: Loop control

    /// Whether the draw loop is currently running.
    public internal(set) var isLooping = true

    /// Stop the continuous draw loop (still-image escape hatch).
    public func noLoop() { setLooping(false) }
    /// Resume the continuous draw loop.
    public func loop() { setLooping(true) }

    /// Draw one more frame of a sketch that has stopped looping, and hold
    /// again after it.
    ///
    /// An input hook is the usual caller: a still sketch that changes what it
    /// shows on a click or a key asks for the one frame that shows it, and
    /// costs nothing between them. Several calls before that frame is drawn
    /// ask for it once. While the loop runs it does nothing, since the next
    /// frame is coming anyway, and inside `setup()` or `draw()` it does
    /// nothing either, since that frame is the one being drawn. An export
    /// holds the frame a stopped sketch last drew, as a window does, and a
    /// replayed take draws every frame the window drew when it was recorded,
    /// so neither has a frame to ask for.
    ///
    /// ```swift
    /// override func setup() { noLoop() }
    /// override func mousePressed() {
    ///     marks.append(mouse)
    ///     redraw()
    /// }
    /// ```
    public func redraw() {
        guard !isLooping else { return }
        host?.sketchWantsFrame(self)
    }

    /// True for the whole of an export: `setup()`, the frames run up to the
    /// first one written, and every frame written, whichever export it is (a
    /// picture, a sequence, a video, a GIF, a vector file, a web page). False
    /// in a window, and false in a `--bench` run, whose frames stand in for a
    /// window's.
    ///
    /// A sketch that spreads slow work over live frames reads it to do all of
    /// that work at once when every frame is written, since a written frame
    /// cannot be improved by the frames after it.
    ///
    /// ```swift
    /// let budget = isExporting ? stale.count : 4   // outlines re-traced this frame
    /// ```
    ///
    /// ``isVectorExporting`` is the narrower question, true only while the
    /// frame is recorded as vector line work.
    public var isExporting: Bool { OllinApp.isExporting }

    /// Whether an export holds the frame this sketch last drew instead of
    /// drawing another: the loop has stopped (`noLoop()`), which is when a
    /// window stops drawing and shows that frame from then on. A replayed
    /// take is the exception, since a take is written down only on frames a
    /// window drew, so its replay draws every frame it holds.
    var exportHoldsFrame: Bool { !isLooping && takePlayer == nil }

    // MARK: Accumulation

    /// Stop clearing the canvas each frame: from now on drawing piles up on a
    /// persistent surface across frames instead of starting blank. Use it for
    /// progressive refinement, long-exposure stills, and paint-on-canvas sketches;
    /// paired with `blendMode(.add)` it's the basis of light-accumulation
    /// ("sandpainting") rendering, where a frame contributes a haze of faint
    /// samples that sum over time. Call `background(_:)` to wipe the accumulated
    /// canvas (the long-exposure reset), or `clearEachFrame()` to return to the
    /// default of a fresh frame each time. Typically called once in `setup()`.
    ///
    /// `precision` picks how many bits the surface keeps per channel, single
    /// precision by default. A kept canvas writes over its own picture every
    /// frame, and that is where half float gives out twice. A half float is
    /// stored cut off, never rounded, so a see-through wash painted over the
    /// canvas each frame fades it a little faster than its number says (a 2%
    /// wash is 3.4% dark after a hundred frames). And a faint sample stops
    /// adding once it falls under about a thousandth of what the pixel already
    /// holds, so a long exposure levels off short of its true brightness.
    /// Single precision holds the fade to its number and keeps adding.
    /// `.float16` is the canvas at half the memory, which a very large export
    /// may want: the surface is kept at every sample of the multisampling.
    /// Changing the precision starts a fresh pile.
    ///
    /// ```swift
    /// override func setup() {
    ///     noClear()                          // ten thousand faint passes still add up
    ///     blendMode(.add)
    /// }
    /// ```
    public func noClear(precision: LayerPrecision = .float32) { drawer.noClear(precision: precision) }

    /// Return to clearing the canvas every frame (the default), undoing `noClear()`.
    public func clearEachFrame() { drawer.clearEachFrame() }

    // MARK: Tone-mapping

    /// Choose how the frame's high-dynamic-range color is mapped to the screen.
    ///
    /// The canvas composites in linear floating-point, so color can exceed full
    /// brightness — additive light building up on a `noClear` surface, a glow, a
    /// bright gradient. By default (`.clamp`) those values clip to white. Calling
    /// `toneMap()` opts into a curve that rolls highlights off smoothly instead,
    /// the photographic falloff light-accumulation ("sandpainting") and bloom
    /// looks want; `exposure` scales the image first, like a brightness dial — turn
    /// it up to lift faint accumulation into view. It's a frame-wide setting (one
    /// mapping over the finished frame), so it isn't saved by `withState`; set it
    /// once in `setup()`. See `ToneMap`.
    public func toneMap(_ map: ToneMap = .reinhard, exposure: Double = 1) {
        drawer.toneMap(map, exposure: exposure)
    }

    // MARK: Compute & GPU particles

    /// Run a compute `kernel` over `buffer` in place — one thread per element,
    /// reading and writing the same buffer (bound at index 0). The dispatch is
    /// encoded ahead of this frame's drawing. `count` defaults to the buffer's
    /// element count. Standard constants are at index 10 (`u.time`/`u.dt`/…) and
    /// any `params` bytes at index 11. For a buffer the render path also reads each
    /// frame, prefer the ping-pong `compute(_:reading:writing:)` form.
    public func compute<T>(_ kernel: ComputeKernel, over buffer: ComputeBuffer<T>,
                           count: Int? = nil, params: ComputeParams = ComputeParams()) {
        drawer.recordDispatch(RecordedDispatch(
            kernel: kernel, threadCount: count ?? buffer.count,
            buffers: [buffer], params: params.bytes))
    }

    /// Run a compute `kernel` reading `reading` (index 0) and writing `writing`
    /// (index 1) — the ping-pong form for a sim whose output the render path also
    /// reads, so the GPU can overlap this frame's render with the next step. Swap
    /// the two buffers yourself between frames. The two buffers may hold different
    /// element types (a segment list read, a particle buffer written). `count`
    /// defaults to `reading`'s element count.
    public func compute<A, B>(_ kernel: ComputeKernel, reading: ComputeBuffer<A>,
                              writing: ComputeBuffer<B>, count: Int? = nil,
                              params: ComputeParams = ComputeParams()) {
        drawer.recordDispatch(RecordedDispatch(
            kernel: kernel, threadCount: count ?? reading.count,
            buffers: [reading, writing], params: params.bytes))
    }

    /// Run a compute `kernel` over up to ten `buffers` of any element types, bound
    /// at indices 0, 1, 2, … in the order given: the form for a kernel that reads a
    /// static geometry buffer, a lookup table, and writes a particle buffer at once.
    /// `count` is the thread count and defaults to the *first* buffer's element
    /// count. Indices 10 and 11 stay the standard constants and `params`.
    public func compute(_ kernel: ComputeKernel, buffers: [any ComputeBindable],
                        count: Int? = nil, params: ComputeParams = ComputeParams()) {
        precondition(!buffers.isEmpty, "compute(_:buffers:) needs at least one buffer")
        precondition(buffers.count <= 10, "compute(_:buffers:) binds at most ten buffers (indices 0…9)")
        drawer.recordDispatch(RecordedDispatch(
            kernel: kernel, threadCount: count ?? buffers[0].count,
            buffers: buffers.map { $0 }, params: params.bytes))
    }

    /// Run a compute `kernel` over `buffers` that also reads up to eight
    /// pictures, bound at texture indices 0, 1, 2, … in the order given, with a
    /// linear sampler that clamps at the edge bound at sampler index 0. This is
    /// the form for particles that steer by what is drawn: a layer's `image`, a
    /// filtered layer's (`scene.filtered(.gaussianBlur(radius: 48)).image`), a
    /// `ComputeTexture`'s, or a loaded file's.
    ///
    /// Every picture reads as linear light, the units the canvas works in, with
    /// its color multiplied by its alpha: a layer and a kernel's float output as
    /// they hold it, a file decoded from sRGB on the read. Declare each as a
    /// `texture2d<float>` at its index and the sampler as `sampler s
    /// [[sampler(0)]]`, and sample with an explicit level, since a kernel has no
    /// screen to choose one from: `field.sample(s, uv, level(0))`, with `uv` the
    /// point over `u.resolution`. The first texel row is the top.
    ///
    /// A kernel that reads a layer reads the picture drawn *this* frame: it runs
    /// after the frame's layers are drawn, and so does every dispatch recorded
    /// after it, which keeps the order they were recorded in. A layer that
    /// draws the points such a kernel wrote (`drawParticles` recorded after the
    /// step) is filled after the layers the kernel reads, with the kernel run
    /// just ahead of it, so it draws this frame's points; where the kernel
    /// reads the very layer its points are drawn into, it stays after the
    /// layers and the layer draws the points a step behind. A plain layer no
    /// block opened this frame is read empty.
    /// `count` is the thread count and defaults to the first buffer's element
    /// count. Indices 10 and 11 stay the standard constants and `params`.
    public func compute(_ kernel: ComputeKernel, buffers: [any ComputeBindable],
                        textures: [Image], count: Int? = nil,
                        params: ComputeParams = ComputeParams()) {
        precondition(!buffers.isEmpty, "compute(_:buffers:textures:) needs at least one buffer")
        precondition(buffers.count <= 10, "compute(_:buffers:textures:) binds at most ten buffers (indices 0…9)")
        precondition(textures.count <= 8, "compute(_:buffers:textures:) binds at most eight textures (indices 0…7)")
        drawer.recordDispatch(RecordedDispatch(
            kernel: kernel, threadCount: count ?? buffers[0].count,
            buffers: buffers.map { $0 },
            textures: textures.map { ImageComputeTexture($0, readsLight: true) },
            params: params.bytes))
    }

    /// The size of what is being drawn on: the canvas, or inside a layer's block
    /// (`withTarget`) the layer. What a camera's picture is fitted to.
    package var surfaceSize: Vector2 { drawer.surfaceSize(canvas: Vector2(width, height)) }

    /// The active camera's view and projection matrices packed as `ComputeParams`
    /// (an `OllinCameraMatrices`, 128 bytes) for the canvas's aspect (a layer's own,
    /// inside its block), so a kernel
    /// can project world points through the sketch's own camera with the library's
    /// `ollin_project(camera, world, u.resolution)`. Append your own values after
    /// it and start the kernel's `constant` struct with an `OllinCameraMatrices`.
    /// Empty when no camera is set.
    public func cameraParams() -> ComputeParams {
        var params = ComputeParams()
        if let camera = drawer.sketchCamera {
            let surface = surfaceSize
            params.append(camera: camera, aspect: surface.y > 0 ? surface.x / surface.y : 1)
        }
        return params
    }

    /// Draw a GPU particle `buffer` as sub-pixel discs. In the default `.marks`
    /// style each is an anti-aliased mark of ink (the area-conserving disc coverage
    /// `drawCircle` uses, remapped to perceptual alpha, so a million jittered marks
    /// fade by area rather than flicker); in the `.light` style each deposits
    /// `color × alpha × area` as linear light, the radiometric deposit an additive
    /// accumulation wants, with a one-texel path for particles at or under a pixel.
    /// Composites under the active blend mode (`.add` sums them as light) and in
    /// draw order with everything else. `count` defaults to the buffer's element
    /// count. See `ParticleStyle`.
    ///
    /// `maxSize` is the largest `size`, in canvas points, any particle in the
    /// buffer carries, when the kernel's sizes are known to the sketch (a spray
    /// of one-pixel points names 1). With it named, each particle is drawn as
    /// one vertex rather than a quad of four, which is most of what a buffer of
    /// millions of sub-pixel points costs; the pixels are the same. A particle
    /// larger than named is clipped to the named extent, so name the largest.
    /// Past 511 texels a particle keeps the quad, so a named size never limits
    /// what a buffer can draw. Unnamed, every particle takes the quad.
    ///
    /// `count` draws the buffer's first particles, the whole buffer when it is
    /// left out, and never more than the buffer holds.
    public func drawParticles(_ buffer: ComputeBuffer<OllinParticle>, count: Int? = nil,
                              style: ParticleStyle = .marks, maxSize: Double? = nil) {
        let drawn = min(max(0, count ?? buffer.count), buffer.count)
        drawer.recordParticles(buffer, count: drawn, style: style, maxSize: maxSize)
    }

    /// Step a `Particles` system one frame (records its compute dispatch and swaps
    /// its ping-pong buffers). `custom` passes up to four live floats the kernel
    /// reads as `custom.x…w`. `textures` hands the step up to four pictures, read
    /// in the step as `picture(0, position)` through `picture(3, position)` (see
    /// `Particles`), and a layer among them is read as drawn this frame, as
    /// `compute(_:buffers:textures:count:params:)` describes.
    public func stepParticles(_ particles: Particles, custom: SIMD4<Float> = .zero,
                              textures: [Image] = []) {
        precondition(textures.count <= 4, "stepParticles(_:custom:textures:) reads at most four textures")
        particles.recordStep(into: drawer, custom: custom, textures: textures)
    }

    /// Draw a `Particles` system's current state as discs (see
    /// `drawParticles(_ buffer:count:style:maxSize:)`, whose `maxSize` is the
    /// same here: the largest `size` the step kernel writes, when the sketch
    /// knows it, so each particle is one vertex).
    public func drawParticles(_ particles: Particles, style: ParticleStyle = .marks, maxSize: Double? = nil) {
        drawer.recordParticles(particles.current, count: particles.count, style: style, maxSize: maxSize)
    }

    // MARK: Light accumulation

    /// Make a full-canvas `Accumulator`: a layer that keeps the running **mean** of
    /// every pass drawn into it, so a picture built from faint samples converges
    /// instead of brightening without end. Like `makeFeedback()`, it's
    /// **persistent**: create it once in `setup()` and store it. `scale` is its
    /// internal resolution as a fraction of the canvas (1 = full).
    ///
    /// `precision` is the bits per channel a frame's pass is drawn in; the
    /// running sum is single precision either way. Leave it at half float
    /// unless one pass piles thousands of faint shapes onto a pixel, which half
    /// float stops adding once the pixel holds about two thousand times what a
    /// shape brings: `.float32` keeps every one, at twice the memory (see
    /// `Accumulator.precision`).
    ///
    /// ```swift
    /// override func setup() {
    ///     ink = makeAccumulator(precision: .float32)   // five thousand faint strokes a frame
    /// }
    /// ```
    public func makeAccumulator(scale: Double = 1, precision: LayerPrecision = .float16) -> Accumulator {
        Accumulator(width: Int(width.rounded()), height: Int(height.rounded()),
                    scale: scale, drawer: drawer, precision: precision)
    }

    /// Make an `Accumulator` of an explicit pixel size, rather than the canvas size.
    public func makeAccumulator(width: Int, height: Int, scale: Double = 1,
                                precision: LayerPrecision = .float16) -> Accumulator {
        Accumulator(width: width, height: height, scale: scale, drawer: drawer, precision: precision)
    }

    /// Draw one pass of samples into `accumulator`: everything drawn in `body` is
    /// added into its running sum, and its mean (`accumulator.image`) divides by
    /// one more pass. A block that scatters several passes' worth of samples says
    /// so with `passes:`, so the mean stays honest (a count below one is one,
    /// since the block's light joins the sum either way, and one past
    /// 16,777,216 is that many). Scoped like
    /// `withTarget { }`; set `blendMode(.add)` inside so the samples sum as light.
    public func withAccumulator(_ accumulator: Accumulator, passes: Int = 1, _ body: () -> Void) {
        drawer.withAccumulator(accumulator, passes: passes, body)
    }

    /// Make a `LineSpray`: lines of light rendered as depth of field by
    /// scattering points along them through a `Bokeh` lens into an `Accumulator`
    /// (see `LineSpray`). `sampling` shares a pass's points out by length or gives
    /// every line the same count; `passesPerFrame` trades convergence speed for
    /// cost. Persistent: create it once in `setup()` and store it, then call
    /// `drawLineSpray(_:)` every frame with a camera set.
    public func makeLineSpray(_ lines: [SprayLine],
                              sampling: LineSpray.Sampling = .byLength(pointsPerPass: 50_000),
                              passesPerFrame: Int = 5,
                              bokeh: Bokeh = Bokeh(focalDistance: 10)) -> LineSpray {
        LineSpray(lines: lines, sampling: sampling, passesPerFrame: passesPerFrame,
                  bokeh: bokeh, accumulator: makeAccumulator())
    }

    /// Scatter one frame of passes through `spray`'s lens and add them into its
    /// running mean. Projects through the active camera (set one with `camera(_:)`
    /// first; without one it draws nothing and says so once), restarting the
    /// average when the camera, the lens, or the lines changed. Once a frame for
    /// each spray: a second call with the same one draws nothing. Composite the
    /// result with `drawImage(spray.developed(exposure: 1).image, 0, 0)`.
    public func drawLineSpray(_ spray: LineSpray) {
        guard let camera = drawer.sketchCamera else {
            drawer.noteOnce("drawLineSpray scatters its points through the 3D camera, and this frame has none yet; set one with camera(_:) before drawing the spray.")
            return
        }
        spray.record(into: drawer, camera: camera, width: width, height: height,
                     seed: { self.random(100).bitPattern })
    }

    // MARK: Compute (spatial hash & artificial life)

    /// Make a GPU neighbor-search grid over `bounds` (the full canvas by default) with
    /// cells of `radius` (the query radius your kernel uses), for `count` particles.
    /// The primitive under the particle-interaction sims; drive your own with
    /// `neighborStep(_:over:reading:writing:)`. See `SpatialHash`.
    public func makeSpatialHash(in bounds: Rectangle? = nil, radius: Double, count: Int) -> SpatialHash {
        SpatialHash(bounds: bounds ?? self.bounds, cellSize: radius, count: count)
    }

    /// Build `hash` over `reading`, then run your own `kernel` with the particle
    /// buffers and the hash's neighbor buffers bound at the documented indices
    /// (`reading` 0, `writing` 1, `sortedIndices` 2, `cellStart` 3, `cellCount` 4,
    /// `grid` 5). Walk the neighbors in the kernel with `OLLIN_FOR_NEIGHBORS`. Swap
    /// your ping-pong yourself. See `SpatialHash` for the kernel contract.
    public func neighborStep(_ kernel: ComputeKernel, over hash: SpatialHash,
                             reading: ComputeBuffer<OllinParticle>,
                             writing: ComputeBuffer<OllinParticle>,
                             params: ComputeParams = ComputeParams()) {
        hash.recordBuild(into: drawer, positions: reading)
        drawer.recordDispatch(RecordedDispatch(
            kernel: kernel, threadCount: hash.count,
            buffers: [reading, writing, hash.sortedIndices, hash.cellStart,
                      hash.cellCount, hash.gridBuffer], params: params.bytes))
    }

    /// Make a `ParticleLife` system: `count` particles of `kinds` kinds over `bounds`
    /// (the full canvas by default), interacting within `radius`, seeded from `seed`
    /// (this sketch's `variation` by default). Build it in `setup()`, then
    /// `stepParticleLife` + `drawParticles` in `draw()`. See `ParticleLife`.
    public func makeParticleLife(count: Int, kinds: Int, radius: Double,
                             bounds: Rectangle? = nil, seed: Int? = nil) -> ParticleLife {
        ParticleLife(count: count, kinds: kinds, bounds: bounds ?? self.bounds,
                     radius: radius, seed: seed ?? variation)
    }

    /// Step a `ParticleLife` system one frame (builds its neighbor hash and runs its
    /// force/integration kernel).
    public func stepParticleLife(_ life: ParticleLife) { life.recordStep(into: drawer) }

    /// Draw a `ParticleLife` system's particles as additive discs.
    public func drawParticles(_ life: ParticleLife) {
        drawer.recordParticles(life.current, count: life.count)
    }

    /// Make a `PPS` (Primordial Particle System): `count` particles over `bounds` (the
    /// full canvas by default) interacting within `radius`, seeded from `seed` (this
    /// sketch's `variation` by default). `PPS.suggestedCount(for:in:)` estimates a
    /// good density. See `PPS`.
    public func makePrimordialParticles(count: Int, radius: Double,
                                    bounds: Rectangle? = nil, seed: Int? = nil) -> PPS {
        PPS(count: count, bounds: bounds ?? self.bounds, radius: radius,
            seed: seed ?? variation)
    }

    /// Step a `PPS` one frame (builds its neighbor hash and runs its turn/move kernel).
    public func stepPrimordialParticles(_ pps: PPS) { pps.recordStep(into: drawer) }

    /// Draw a `PPS`'s particles as additive discs (colored by local crowd size).
    public func drawParticles(_ pps: PPS) {
        drawer.recordParticles(pps.current, count: pps.count)
    }

    /// Make a `Physarum` slime-mold sim: `agents` agents on a `resolution`×`resolution`
    /// trail map, seeded from `seed` (this sketch's `variation` by default). Build it
    /// in `setup()`, then `stepPhysarum` + `drawImage(sim.image, in:)` in `draw()`.
    /// See `Physarum`.
    public func makePhysarum(agents: Int, resolution: Int, seed: Int? = nil) -> Physarum {
        Physarum(agents: agents, resolution: resolution, seed: seed ?? variation)
    }

    /// Make a `Physarum` sim on a non-square `width`×`height` trail map.
    public func makePhysarum(agents: Int, width: Int, height: Int, seed: Int? = nil) -> Physarum {
        Physarum(agents: agents, width: width, height: height, seed: seed ?? variation)
    }

    /// Step a `Physarum` sim one frame (agents sense/steer/move/deposit, then the trail
    /// diffuses, decays, and colorizes).
    public func stepPhysarum(_ physarum: Physarum) { physarum.recordStep(into: drawer) }

    /// Make a `Swarm`: `count` steering agents scattered over `bounds` (the full
    /// canvas by default), each seeing others within `perceptionRadius`, seeded from
    /// `seed` (this sketch's `variation` by default). Every behavior starts at weight
    /// zero, so set the ones you want. Build it in `setup()`, then `stepSwarm` +
    /// `drawParticles` in `draw()`. See `Swarm`.
    public func makeSwarm(count: Int, perceptionRadius: Double, colors: [Color] = [],
                      size: Double = 2.0, bounds: Rectangle? = nil,
                      seed: Int? = nil) -> Swarm {
        Swarm(count: count, bounds: bounds ?? self.bounds,
              perceptionRadius: perceptionRadius, colors: colors, size: size,
              seed: seed ?? variation)
    }

    /// Step a `Swarm` one frame (builds its neighbor hash, then sums the weighted
    /// steering behaviors and moves every agent).
    public func stepSwarm(_ swarm: Swarm) {
        swarm.recordStep(into: drawer, frameDt: deltaTime)
    }

    /// Draw a `Swarm`'s agents as additive discs.
    public func drawParticles(_ swarm: Swarm) {
        drawer.recordParticles(swarm.current, count: swarm.count)
    }

    /// Make a `ParticleLenia`: `count` particles over `bounds` (the full canvas by
    /// default) with one model unit drawn `spacing` points wide, seeded from `seed`
    /// (this sketch's `variation` by default). They start packed in a disc at the
    /// middle, which is where the structures grow from. Build it in `setup()`, then
    /// `stepParticleLenia` + `drawParticles` in `draw()`. See `ParticleLenia`.
    public func makeParticleLenia(count: Int, spacing: Double, bounds: Rectangle? = nil,
                              seed: Int? = nil) -> ParticleLenia {
        ParticleLenia(count: count, bounds: bounds ?? self.bounds, spacing: spacing,
                      seed: seed ?? variation)
    }

    /// Step a `ParticleLenia` one frame (a fresh neighbor sort and a walk downhill on
    /// the energy field, as many times as the pace asks for).
    public func stepParticleLenia(_ lenia: ParticleLenia) {
        lenia.recordStep(into: drawer, frameDt: deltaTime)
    }

    /// Draw a `ParticleLenia`'s particles as discs colored by how crowded each one is.
    public func drawParticles(_ lenia: ParticleLenia) {
        drawer.recordParticles(lenia.current, count: lenia.count)
    }

    /// Make a `SwarmChemistry`: `count` particles over `bounds` (the full canvas by
    /// default) sharing `kinds` distinct random recipes between them, seeded from
    /// `seed` (this sketch's `variation` by default). How far a particle can see, how
    /// close counts as a contact, and the conversion out of the recipes' published
    /// units all come from how densely `count` particles fill `bounds`, so there is
    /// nothing else to name. Build it in `setup()`, then `stepSwarmChemistry` +
    /// `drawParticles` in `draw()`. See `SwarmChemistry`.
    public func makeSwarmChemistry(count: Int, kinds: Int = 6, size: Double = 2.6,
                               bounds: Rectangle? = nil,
                               seed: Int? = nil) -> SwarmChemistry {
        SwarmChemistry(count: count, bounds: bounds ?? self.bounds, kinds: kinds,
                       size: size, seed: seed ?? variation)
    }

    /// Step a `SwarmChemistry` one frame (the kinetic rule each particle's own recipe
    /// describes, and the recipes that change hands on contact).
    public func stepSwarmChemistry(_ chemistry: SwarmChemistry) {
        chemistry.recordStep(into: drawer, frameDt: deltaTime)
    }

    /// Draw a `SwarmChemistry`'s particles, colored by the recipe each one is holding.
    public func drawParticles(_ chemistry: SwarmChemistry) {
        drawer.recordParticles(chemistry.current, count: chemistry.count)
    }

    /// Make an `AttractorFlow`: `count` particles following `system`, scattered through
    /// the attractor's own neighborhood from `seed` (this sketch's `variation` by
    /// default). Build it in `setup()`, then `stepAttractorFlow` + `drawParticles`
    /// in `draw()`. The flow is 3D, so it needs a camera. See `AttractorFlow`.
    public func makeAttractorFlow(count: Int, _ system: AttractorSystem,
                              seed: Int? = nil) -> AttractorFlow {
        AttractorFlow(count: count, system: system, seed: seed ?? variation)
    }

    /// Step an `AttractorFlow` one frame (advances every particle along the velocity
    /// field with fourth-order Runge-Kutta and recolors it by the speed it reached).
    public func stepAttractorFlow(_ flow: AttractorFlow) {
        flow.recordStep(into: drawer, frameDt: deltaTime)
    }

    /// Draw an `AttractorFlow`'s particles as camera-facing splats, like a
    /// `PointCloud`. A no-op in a 2D frame: set a `camera` first.
    public func drawParticles(_ flow: AttractorFlow) {
        drawer.recordPointCloud(flow.current, count: flow.count)
    }

    /// Make an `Evolution`: `count` individuals, each carrying `genes` steering
    /// impulses, flying from `from` toward `to` and bred each generation from whoever
    /// came closest. Seeded from `seed` (this sketch's `variation` by default). Build
    /// it in `setup()` (set `obstacles` there too), then `stepEvolution` +
    /// `drawParticles` in `draw()`. See `Evolution`.
    public func makeEvolution(count: Int, genes: Int, from start: Vector2, to target: Vector2,
                          seed: Int? = nil) -> Evolution {
        Evolution(count: count, genes: genes, start: start, target: target,
                  seed: seed ?? variation)
    }

    /// Step an `Evolution` one frame: another step of the current trial, or, when the
    /// trial is up, the breeding pass that makes the next generation.
    public func stepEvolution(_ evolution: Evolution) {
        evolution.recordStep(into: drawer, frameDt: deltaTime)
    }

    /// Draw an `Evolution`'s population as additive discs, colored by how far along the
    /// way to the target each one has got.
    public func drawParticles(_ evolution: Evolution) {
        drawer.recordParticles(evolution.current, count: evolution.count)
    }

    /// Make a `ParticleFluid`: `count` fluid particles interacting within `radius`
    /// (the fluid's resolution), seeded as a block inside `bounds` (the full canvas
    /// by default) from `seed` (this sketch's `variation` by default). Build it in
    /// `setup()`, then `stepParticleFluid` + `drawParticles` in `draw()`. See
    /// `ParticleFluid`.
    public func makeParticleFluid(count: Int, radius: Double, spacing: Double? = nil,
                              bounds: Rectangle? = nil, seed: Int? = nil) -> ParticleFluid {
        ParticleFluid(count: count, bounds: bounds ?? self.bounds, radius: radius,
                      spacing: spacing, seed: seed ?? variation)
    }

    /// Step a `ParticleFluid` one frame (its fixed substeps: predict, rebuild the
    /// neighbor hash, measure densities, apply pressure + viscosity, integrate).
    public func stepParticleFluid(_ fluid: ParticleFluid) {
        fluid.recordStep(into: drawer, frameDt: deltaTime)
    }

    /// Draw a `ParticleFluid`'s particles as discs, tinted by speed.
    public func drawParticles(_ fluid: ParticleFluid) {
        drawer.recordParticles(fluid.current, count: fluid.count)
    }

    /// Make a `SoftBodies` system: `count` squishy blobs of roughly `radius`,
    /// scattered inside `bounds` (the full canvas by default) from `seed` (this
    /// sketch's `variation` by default) so they fall into a pile. Build it in
    /// `setup()`, then `stepSoftBodies` + `drawParticles` in `draw()`. See
    /// `SoftBodies`.
    public func makeSoftBodies(bodies: Int, radius: Double, spacing: Double? = nil,
                           bounds: Rectangle? = nil, seed: Int? = nil) -> SoftBodies {
        SoftBodies(bodies: bodies, bounds: bounds ?? self.bounds, radius: radius,
                   spacing: spacing, seed: seed ?? variation)
    }

    /// Step a `SoftBodies` system one frame (its fixed substeps: build the neighbor
    /// hash, fit each body's centroid + rotation, steer, collide, integrate).
    public func stepSoftBodies(_ bodies: SoftBodies) {
        bodies.recordStep(into: drawer, frameDt: deltaTime)
    }

    /// Draw a `SoftBodies` system's particles as discs, colored per body.
    public func drawParticles(_ bodies: SoftBodies) {
        drawer.recordParticles(bodies.current, count: bodies.count)
    }

    /// Set the active 3D camera (see `Camera3D`). Setting one puts this frame into
    /// 3D: the renderer adds a depth buffer and draws 3D geometry (point clouds)
    /// through the camera. Per-frame state — set it in `draw()`, where a 3D sketch
    /// usually animates an orbit; a 2D sketch never calls it and is unaffected.
    ///
    /// A camera set inside a layer's block (`withTarget`) is that layer's own: the
    /// layer is drawn through it, and the canvas and every other layer keep
    /// theirs, so one frame can show one world from several places. A layer whose
    /// block sets none is drawn through the canvas's camera.
    ///
    /// ```swift
    /// camera(.orbiting(target: .zero, radius: 8, azimuth: time * 0.3, elevation: 0.4))
    /// drawWorld()                       // the canvas: the orbiting view
    /// withTarget(plan) {
    ///     camera(.orthographic(eye: Vector3(0, 10, 0), target: .zero, up: Vector3(0, 0, -1), height: 12))
    ///     drawWorld()                   // the layer: the same world from above
    /// }
    /// ```
    public func camera(_ camera: Camera3D) { drawer.camera(camera) }

    /// The 3D camera in effect for this frame, if one has been set this `draw()` (by
    /// `camera`/`perspective`/`ortho`/`cameraMove`/`cameraControl`/`cameraShowcase`),
    /// else `nil`. Read it to find where the camera ended up (e.g. its `eye`) when
    /// an interactive rig (`cameraShowcase`) owns the pose. `nil` in a 2D frame.
    /// Inside a layer's block (`withTarget`) it is the camera the layer is drawn
    /// with: the layer's own when the block has set one, else the canvas's.
    public var activeCamera: Camera3D? { drawer.sketchCamera }

    /// A perspective 3D camera looking from `eye` at `target` (sugar over `camera`);
    /// `fieldOfView` is the vertical angle in radians.
    public func perspective(eye: Vector3, target: Vector3 = .zero, up: Vector3 = .unitY,
                            fieldOfView: Double = .pi / 3, near: Double = 0.1, far: Double = 1000) {
        drawer.perspective(eye: eye, target: target, up: up,
                           fieldOfView: fieldOfView, near: near, far: far)
    }

    /// An orthographic 3D camera looking from `eye` at `target`, framing `height`
    /// world units top-to-bottom (sugar over `camera`).
    public func ortho(eye: Vector3, target: Vector3 = .zero, up: Vector3 = .unitY,
                      height: Double, near: Double = 0.1, far: Double = 1000) {
        drawer.ortho(eye: eye, target: target, up: up, height: height, near: near, far: far)
    }

    /// The shared rig behind `cameraControl()`, `cameraMove(_:)`, and `cameraShowcase(_:)`. Created once
    /// and carried across frames so the pose (and a move's clock) persists; a
    /// sketch that never calls those methods never touches it.
    let cameraRig = CameraRig()

    /// Run a ready-made cinematic `move` over the camera and set it for this frame,
    /// instead of keyframing the camera by hand. Each move is a way to look at an
    /// object on a turntable (`.turntable`, `.pushIn`, `.tilt`, `.orbitAndRise`, …),
    /// modulating the orbit pose around `target`. The `target`/`radius`/`elevation`/
    /// `fieldOfView` arguments frame the shot: the first call opens on them, and a
    /// later call that changes one glides the shot there, so a `@Param` passed in
    /// tunes the window the way an export frames it. Passing the same values every
    /// frame changes nothing (and a preceding `cameraControl()` frames the shot the
    /// move departs from). Call it each `draw()`, like `camera(...)`.
    public func cameraMove(_ move: CameraMove, target: Vector3 = .zero, radius: Double = 10,
                           elevation: Double = 0.3, fieldOfView: Double = .pi / 3,
                           near: Double = 0.1, far: Double = 1000) {
        cameraRig.frame(target: target, radius: radius, elevation: elevation, fieldOfView: fieldOfView)
        runCameraMove(move, near: near, far: far)
    }

    private func runCameraMove(_ move: CameraMove, near: Double, far: Double) {
        cameraRig.driver = .move
        cameraRig.take(near: near, far: far, viewport: surfaceSize)
        if takesRigStep() {
            cameraRig.updateMove(move, dt: deltaTime)
            cameraRig.applyViewSnap(dt: deltaTime)
        }
        camera(cameraRig.makeCamera(near: near, far: far))
    }

    /// Whether the rig still has this frame's step to take. A frame may ask
    /// the rig for its camera more than once (on the canvas and again inside
    /// a layer, for the same view): the rig moves once, and every ask in the
    /// frame is handed the same pose. Stepped per ask, two asks would run
    /// the motion at twice its speed and take a scroll twice.
    private func takesRigStep() -> Bool {
        if cameraRig.steppedFrame == frameCount { return false }
        cameraRig.steppedFrame = frameCount
        return true
    }

    /// Let the viewer move the camera by hand: drag to orbit the object, scroll to
    /// dolly in and out, and either right-drag or shift/option-drag to pan the
    /// target. The motion is damped, so it settles smoothly and a flick keeps a
    /// little spin. Opt-in, like `lights()`: call it each `draw()` and it sets the
    /// camera for the frame; a sketch that never calls it keeps its own camera.
    ///
    /// The `target`/`radius`/`azimuth`/`elevation`/`fieldOfView` arguments are the
    /// camera's home: the first call opens on them, and `resetCamera()` goes back
    /// to them. A later call that changes one moves the home, and the camera
    /// glides there too until the viewer takes it; after that the viewer owns the
    /// pose and only the next reset goes to the new home. Passing the same framing
    /// every frame changes nothing, so it never fights the interaction.
    public func cameraControl(target: Vector3 = .zero, radius: Double = 10,
                              azimuth: Double = 0, elevation: Double = 0.3,
                              fieldOfView: Double = .pi / 3,
                              near: Double = 0.1, far: Double = 1000) {
        cameraRig.frame(target: target, radius: radius, azimuth: azimuth,
                        elevation: elevation, fieldOfView: fieldOfView)
        runCameraControl(near: near, far: far)
    }

    private func runCameraControl(near: Double, far: Double) {
        cameraRig.driver = .control
        cameraRig.take(near: near, far: far, viewport: surfaceSize)
        let input = CameraInput(mouseX: mouseX, mouseY: mouseY,
                                leftPressed: mouseIsPressed, rightPressed: rightMouseIsPressed,
                                modifiers: modifiers, scrollDeltaY: scrollDeltaY,
                                pinchScale: pinchScale)
        if takesRigStep() {
            cameraRig.updateControl(input: input, dt: deltaTime, viewportHeight: height)
            cameraRig.applyViewSnap(dt: deltaTime)
        }
        camera(cameraRig.makeCamera(near: near, far: far))
    }

    /// The interactive orbit: play `move` as an auto-orbit the viewer can take over.
    /// The camera orbits on its own; the moment the viewer drags to orbit, scrolls to
    /// dolly, or right/modifier-drags to pan, the automatic motion yields and they
    /// drive. After `idleReturn` seconds of no input the camera eases back over
    /// `returnDuration` seconds to the sketch's framing and the orbit resumes, so a
    /// sketch is alive on its own yet always explorable. Opt-in, like `cameraMove`/
    /// `cameraControl`: call it each `draw()`; a sketch that never calls it keeps its
    /// own camera.
    ///
    /// The `target`/`radius`/`elevation`/`fieldOfView` arguments frame the shot and
    /// are where the idle return glides back to. The first call opens on them; a
    /// later call that changes one glides the orbit there (or, while the viewer
    /// holds the camera, moves where the return goes), so a `@Param` passed in
    /// tunes the window the way an export frames it. `move` defaults to
    /// `.autoOrbit()`, a gentle slow turntable; pass a tuned `.turntable`/`.sway`/…
    /// to keep a specific motion.
    public func cameraShowcase(_ move: CameraMove = .autoOrbit(),
                            target: Vector3 = .zero, radius: Double = 10,
                            elevation: Double = 0.3, fieldOfView: Double = .pi / 3,
                            near: Double = 0.1, far: Double = 1000,
                            idleReturn: Double = 10, returnDuration: Double = 4) {
        cameraRig.frame(target: target, radius: radius, elevation: elevation, fieldOfView: fieldOfView)
        runCameraShowcase(move, near: near, far: far,
                          idleReturn: idleReturn, returnDuration: returnDuration)
    }

    private func runCameraShowcase(_ move: CameraMove, near: Double, far: Double,
                                   idleReturn: Double, returnDuration: Double) {
        cameraRig.driver = .showcase
        cameraRig.take(near: near, far: far, viewport: surfaceSize)
        let input = CameraInput(mouseX: mouseX, mouseY: mouseY,
                                leftPressed: mouseIsPressed, rightPressed: rightMouseIsPressed,
                                modifiers: modifiers, scrollDeltaY: scrollDeltaY,
                                pinchScale: pinchScale)
        if takesRigStep() {
            cameraRig.updateInteractiveMove(move, input: input, dt: deltaTime,
                                            viewportHeight: height, idleTimeout: idleReturn,
                                            returnDuration: returnDuration)
            cameraRig.applyViewSnap(dt: deltaTime)
        }
        camera(cameraRig.makeCamera(near: near, far: far))
    }

    /// Run a cinematic `move` opening on an authored camera's framing: the shot
    /// starts at `camera`'s own pose (its target, distance, angle, and field of
    /// view, e.g. a loaded scene's `scene.camera`), then the move owns it. A later
    /// call with a camera posed elsewhere moves the shot there, like the plain
    /// form's framing arguments. `near`/`far` default to the camera's own clip
    /// range. A measured lens (`Camera3D.intrinsic(_:)`) stays the lens. The rig
    /// orbits y-up, so an authored roll is dropped, except straight above or below
    /// the target, where it is the angle the shot opens at.
    public func cameraMove(_ move: CameraMove, from camera: Camera3D,
                           near: Double? = nil, far: Double? = nil) {
        frameCameraRig(from: camera)
        runCameraMove(move, near: near ?? camera.near, far: far ?? camera.far)
    }

    /// Hand the viewer the camera, opening on an authored camera's framing: the
    /// view starts at `camera`'s own pose (e.g. a loaded scene's `scene.camera`)
    /// and the viewer orbits, dollies, and pans from there. The one-call form of
    /// "open on the authored shot, then let them explore". The authored pose is
    /// the home, as the plain form's framing arguments are; `near`/`far` default
    /// to the camera's own clip range. The rig orbits y-up, so an authored roll
    /// is dropped.
    public func cameraControl(from camera: Camera3D,
                              near: Double? = nil, far: Double? = nil) {
        frameCameraRig(from: camera)
        runCameraControl(near: near ?? camera.near, far: far ?? camera.far)
    }

    /// The interactive orbit, opening on an authored camera's framing: `move`
    /// plays from `camera`'s own pose (e.g. a loaded scene's `scene.camera`),
    /// the viewer can take over any time, and the idle return glides back to
    /// the authored shot. The authored pose is the home, as the plain form's
    /// framing arguments are; `near`/`far` default to the camera's own clip
    /// range. The rig orbits y-up, so an authored roll is dropped.
    public func cameraShowcase(_ move: CameraMove = .autoOrbit(), from camera: Camera3D,
                               near: Double? = nil, far: Double? = nil,
                               idleReturn: Double = 10, returnDuration: Double = 4) {
        frameCameraRig(from: camera)
        runCameraShowcase(move, near: near ?? camera.near, far: far ?? camera.far,
                          idleReturn: idleReturn, returnDuration: returnDuration)
    }

    /// Frame the rig on an authored camera's pose, the way the plain forms frame
    /// it on their arguments.
    private func frameCameraRig(from camera: Camera3D) {
        let pose = camera.orbitPose
        cameraRig.frame(target: pose.target, radius: pose.radius, azimuth: pose.azimuth,
                        elevation: pose.elevation, fieldOfView: pose.fieldOfView,
                        orthographic: pose.orthographic, lens: camera.measuredLens,
                        stereo: (camera.stereoLateral, camera.stereoConvergence))
    }

    /// Snap the camera to a canonical inspection angle, the way a modeling tool's
    /// numpad jumps the viewport to a known view. `.reset` returns to the sketch's
    /// framing; the six axis views (`.front`/`.back`/`.left`/`.right`/`.top`/
    /// `.bottom`) look exactly down each axis, which an orthographic camera draws
    /// flat and a perspective one still foreshortens; and `.isometric` is the three-quarter
    /// view that shows all three axes at once. The axis and isometric views keep the
    /// current center and distance and only swing the orbit angle.
    ///
    /// Works with the camera rig (`cameraShowcase`/`cameraControl`/`cameraMove`): a
    /// snap glides the rig's pose, then hands back to the running motion from there.
    /// A sketch driving the camera by hand with `camera(...)` overrides the pose
    /// every frame, so a snap has no effect there. By default the camera glides over
    /// `duration` seconds; pass `animated: false` to cut instantly.
    public func cameraView(_ view: CameraView, animated: Bool = true, duration: Double = 0.6) {
        cameraRig.requestView(view, animated: animated, duration: duration)
    }

    /// Return the camera to the sketch's framing (its center, distance, and
    /// angle), as the latest `cameraShowcase`/`cameraControl`/`cameraMove` call
    /// passed it. Sugar for `cameraView(.reset)`.
    public func resetCamera(animated: Bool = true, duration: Double = 0.6) {
        cameraView(.reset, animated: animated, duration: duration)
    }

    // MARK: 3D scene inspection chrome (live-only, never exported)

    /// Show the orientation axis: a small interactive indicator, drawn over the
    /// canvas, of which way the 3D scene is oriented. Click an axis to snap the
    /// camera to look down it; its controls also reset the view, frame an
    /// isometric angle, and switch between perspective and orthographic. It is a
    /// debugging aid for keeping your bearings in a 3D sketch, so it is host chrome
    /// and never appears in an export. No effect in a 2D sketch (there is no camera
    /// to orient to). Read live each frame: set it once in `setup()` for a fixed
    /// choice, or in `draw()` to toggle it (e.g. on a key).
    public func cameraAxis(_ visible: Bool = true) { showsCameraAxis = visible }

    /// Show the ground grid: a faint reference plane of lines at y = 0 that the
    /// scene sits on, for reading scale and placement while building. Like the
    /// orientation axis it is a debugging aid, so it draws only in the live window
    /// and never in an export. No effect in a 2D sketch. Read live each frame.
    public func groundGrid(_ visible: Bool = true) { showsGroundGrid = visible }

    /// Whether the orientation axis / ground grid are showing, read by the host
    /// each frame. Internal; the public surface is `cameraAxis(_:)`/`groundGrid(_:)`.
    var showsCameraAxis = false
    var showsGroundGrid = false

    /// Draw a 3D `PointCloud` as camera-facing disc splats through the active
    /// camera (set one first with `camera`/`perspective`/`ortho`). Splats are sized
    /// in world units, so perspective shrinks distant points; they composite in
    /// draw order and under the active blend mode (`.add` sums them as light). A
    /// no-op without a camera.
    public func drawPointCloud(_ cloud: PointCloud) { drawer.drawPointCloud(cloud) }

    // MARK: 3D — lights & materials

    /// Add a `Light` to this frame's 3D scene. Lights are per-frame, like the
    /// camera — set them each `draw()`. Solid meshes drawn after shade through a
    /// Blinn-Phong material whose surface color is the current `fill`.
    public func light(_ light: Light) { drawer.addLight(light) }

    /// Add a directional light (parallel rays, like the sun). `direction` is the way
    /// the light travels — `Vector3(0, -1, 0)` shines straight down. `specular` (default
    /// `nil` = `color`) tints its highlight; `softness` (`0…1`) wraps the terminator for
    /// a gentler shaded edge.
    public func directionalLight(_ color: Color, direction: Vector3, intensity: Double = 1,
                                 specular: Color? = nil, softness: Double = 0,
                                 castsShadow: Bool = true) {
        drawer.addLight(.directional(color, direction: direction, intensity: intensity,
                                     specular: specular, softness: softness,
                                     castsShadow: castsShadow))
    }

    /// Add a point light: an omnidirectional source at a world position. `specular`
    /// (default `nil` = `color`) tints its highlight; `softness` (`0…1`) softens the
    /// terminator. An IES `profile` shapes the falloff by angle, aimed along `axis`
    /// (the fixture's hanging direction, straight down by default) and spun about
    /// it by `roll`. `reach` is the distance past which it lights nothing at all
    /// (`nil`, the default, carries forever); many lights with a reach are what a
    /// room full of lamps is made of. See `Light.reach`.
    public func pointLight(_ color: Color, at position: Vector3, intensity: Double = 1,
                           specular: Color? = nil, softness: Double = 0,
                           profile: IESProfile? = nil,
                           direction: Vector3 = Vector3(0, -1, 0), roll: Double = 0,
                           reach: Double? = nil, castsShadow: Bool = true) {
        drawer.addLight(.point(color, at: position, intensity: intensity,
                               specular: specular, softness: softness,
                               profile: profile, direction: direction, roll: roll,
                               reach: reach, castsShadow: castsShadow))
    }

    /// Add a spot light: a point source at `position` aimed along `direction`,
    /// narrowed to a cone of full angle `angle` (radians) with a `penumbra` soft
    /// edge (`0` hard … `1` very soft). `specular` (default `nil` = `color`) tints its
    /// highlight; `softness` (`0…1`) softens the terminator. An IES `profile`
    /// shapes the throw inside the cone, a `cookie` projects an image through it
    /// (a gobo, a gel), and `roll` spins both about the beam. `reach` is the
    /// distance past which it lights nothing (see `Light.reach`).
    public func spotLight(_ color: Color, at position: Vector3, direction: Vector3,
                          coneAngle: Double = .pi / 6, penumbra: Double = 0.2, intensity: Double = 1,
                          specular: Color? = nil, softness: Double = 0,
                          profile: IESProfile? = nil, cookie: LightCookie? = nil,
                          roll: Double = 0, reach: Double? = nil, castsShadow: Bool = true) {
        drawer.addLight(.spot(color, at: position, direction: direction,
                              coneAngle: coneAngle, penumbra: penumbra, intensity: intensity,
                              specular: specular, softness: softness,
                              profile: profile, cookie: cookie, roll: roll,
                              reach: reach, castsShadow: castsShadow))
    }

    /// Add a rect area light: a glowing `width` × `height` panel centered at `position`,
    /// facing along `direction` (its travel direction, like a spot's axis), the height
    /// axis oriented by the `up` hint. A panel shades like studio lighting: highlights
    /// stretch into its reflection, shading softens with its size, and brightness falls
    /// off with distance (`color` × `intensity` is the panel's radiance, so a bigger
    /// panel casts more light). `isTwoSided` makes both faces emit.
    public func rectangleLight(_ color: Color, at position: Vector3, direction: Vector3,
                          width: Double, height: Double, up: Vector3 = .unitY,
                          isTwoSided: Bool = false, intensity: Double = 1,
                          specular: Color? = nil, reach: Double? = nil,
                          castsShadow: Bool = true) {
        drawer.addLight(.rectangle(color, at: position, direction: direction,
                              width: width, height: height, up: up,
                              isTwoSided: isTwoSided, intensity: intensity, specular: specular,
                              reach: reach, castsShadow: castsShadow))
    }

    /// Add a disk area light: a glowing circular panel of `radius` centered at
    /// `position`, facing along `direction` (a ring light's face, a recessed ceiling
    /// can). Shades and falls off like the rectangle panel; `isTwoSided` makes both faces emit.
    public func diskLight(_ color: Color, at position: Vector3, direction: Vector3,
                          radius: Double, isTwoSided: Bool = false, intensity: Double = 1,
                          specular: Color? = nil, reach: Double? = nil,
                          castsShadow: Bool = true) {
        drawer.addLight(.disk(color, at: position, direction: direction,
                              radius: radius, isTwoSided: isTwoSided,
                              intensity: intensity, specular: specular,
                              reach: reach, castsShadow: castsShadow))
    }

    /// Add a tube area light: a glowing cylinder of `radius` running `from` one point
    /// `to` another (a fluorescent or neon tube), emitting radially all around.
    /// `color` × `intensity` is the tube surface's radiance, so a thin tube wants a
    /// high intensity (a real neon is a very bright surface).
    public func tubeLight(_ color: Color, from: Vector3, to: Vector3,
                          radius: Double = 0.1, intensity: Double = 1,
                          specular: Color? = nil, reach: Double? = nil) {
        drawer.addLight(.tube(color, from: from, to: to, radius: radius,
                              intensity: intensity, specular: specular, reach: reach))
    }

    /// Set the ambient light — a flat term added to every lit surface, so the side
    /// facing away from the lights isn't pure black. Setting an ambient alone also
    /// counts as lighting the scene (a flat, unshaded fill of the surface color).
    public func ambientLight(_ color: Color) { drawer.ambientLight(color) }

    /// Add a headlight: a light shining from the eye along the view, so whatever
    /// faces the camera is lit and the side facing away is what falls off, wherever
    /// the camera goes. Camera-relative (`Light.headlight`, a directional light read
    /// `relativeTo(.camera)`), so under an orbit the shading stays put on the shape
    /// instead of turning with the world. A fill beside a world-space key keeps a
    /// turned-away face from ever going black; on its own it is the flat, even look
    /// of a flash. It casts no shadow: from the eye, every shadow it would throw
    /// hides behind what throws it. Per-frame, like every light.
    public func headlight(_ color: Color = .white, intensity: Double = 1,
                          specular: Color? = nil, softness: Double = 0) {
        drawer.addLight(.headlight(color, intensity: intensity,
                                   specular: specular, softness: softness))
    }

    /// Stamp a `Decal` onto the 3D scene: a projection box centered at `position`,
    /// `width x height` across and `depth` deep along `direction`, and every solid,
    /// textured, or mapped mesh surface inside it receives the picture, composited
    /// over its base color before lighting (the stamp is shaded as paint, taking
    /// the surface's own finish). Per-frame state like a light, so place it each
    /// `draw()`; move `position` and it slides across the scene.
    ///
    /// ```swift
    /// drawDecal(sticker, at: Vector3(0, 120, 0), width: 140)      // stamps down onto the floor
    /// drawDecal(poster, at: wall, direction: Vector3(0, 0, -1), width: 300)
    /// ```
    ///
    /// `height` defaults to the picture's own proportions, `depth` to the smaller
    /// of the two sides; `roll` spins the picture about the projection axis, and a
    /// later decal composites over an earlier one. Surfaces turned edge-on to the
    /// projection fade the stamp out rather than smearing it. Up to 8 decals per
    /// frame; wireframe and matcap surfaces, point clouds, and raymarched fields
    /// don't receive them.
    public func drawDecal(_ decal: Decal, at position: Vector3,
                      direction: Vector3 = Vector3(0, -1, 0),
                      width: Double, height: Double? = nil, depth: Double? = nil,
                      roll: Double = 0, opacity: Double = 1) {
        drawer.placeDecal(decal, at: position, direction: direction, width: width,
                          height: height, depth: depth, roll: roll, opacity: opacity)
    }

    /// Light this frame's scene with a ready-made `LightingPreset` — `.threePoint`,
    /// `.goldenHour`, `.noir`, `.studio`, `.moonlight`, or `.standard` — in one call
    /// instead of placing lights by hand. Per-frame state like the individual light
    /// calls (it replaces the auto-lit default), so call it in `draw()`. Pass your own
    /// `LightingPreset(ambient:lights:)`, or a tweaked copy of a built-in, to extend
    /// the set.
    public func lightingPreset(_ preset: LightingPreset) {
        drawer.ambientLight(preset.ambient)
        for light in preset.lights { drawer.addLight(light) }
    }

    /// Install the default lighting rig explicitly — `LightingPreset.standard`, a soft
    /// ambient plus a key and a dimmer fill. This is the same rig solids get
    /// automatically when no light is set, so you only need it to *restore* the default
    /// after using your own lights, or to make the intent visible in a sketch.
    public func lights() { lightingPreset(.standard) }

    /// Turn off lighting: solids draw flat in their `fill` color (unlit),
    /// overriding the auto-lit default. Drawing state, saved by `withState`, so a
    /// block can go flat while the frame around it stays lit; that scoped form is
    /// `withoutLights { }`.
    public func noLights() { drawer.noLights() }

    /// Add one `Light` value to this frame's rig, the single-value form of
    /// `lightingPreset` and the unscoped twin of `withLights`. The named calls above
    /// (`pointLight`, `spotLight`, …) are sugar over it; reach for this when the
    /// lamps are values a sketch built or stored.
    ///
    /// ```swift
    /// for lamp in lamps { addLight(lamp) }
    /// ```
    public func addLight(_ light: Light) { drawer.addLight(light) }

    /// Run `body` with these lamps and nothing else: the meshes it draws shade
    /// against exactly `lights` (and `ambient`, where given), whatever the frame's
    /// own rig is, and the rig comes back afterwards. A frame can hold several of
    /// these, so two rooms each carry their own lamps:
    ///
    /// ```swift
    /// directionalLight(.white, direction: Vector3(-1, -1, -0.5))   // the frame's key
    /// drawMesh(hall)
    /// withLights([.point(Color(red: 1, green: 0.8, blue: 0.6), at: lampA)]) {
    ///     drawMesh(roomA)                                          // warm, its own lamp
    /// }
    /// withLights([.point(Color(red: 0.6, green: 0.8, blue: 1), at: lampB)]) {
    ///     drawMesh(roomB)                                          // cool, its own lamp
    /// }
    /// ```
    ///
    /// It is `withState { noLights(); … }` with the clearing step built in, which is
    /// the step that is easy to forget (without it the lamps *add* to the frame's).
    /// The frame's own set still owns the shadow casters, the atmosphere, the
    /// environment and the lens flare: a scoped set's lamps light the meshes it
    /// draws and throw nothing. Each set is another packed uniform, and a frame
    /// holds its own plus fifteen.
    public func withLights(_ lights: [Light], ambient: Color? = nil, _ body: () -> Void) {
        withState {
            drawer.noLights()
            if let ambient { drawer.ambientLight(ambient) }
            for light in lights { drawer.addLight(light) }
            body()
        }
    }

    /// `withLights` from a ready-made `LightingPreset`: `.noir` over one body while
    /// the frame keeps its own rig.
    public func withLights(_ preset: LightingPreset, _ body: () -> Void) {
        withLights(preset.lights, ambient: preset.ambient, body)
    }

    /// Run `body` unlit: the meshes it draws come out flat in their `fill` color
    /// while the frame around them stays lit: a hologram, a flat overlay, a
    /// diagram standing in a shaded scene.
    ///
    /// ```swift
    /// drawMesh(stage)                       // lit by the frame's lamps
    /// withoutLights { drawMesh(hologram) }  // flat, in its fill color
    /// ```
    public func withoutLights(_ body: () -> Void) {
        withState {
            drawer.noLights()
            body()
        }
    }

    /// Light this frame through an image-based-lighting `Environment` — a bundled CC0
    /// HDRI (`.studio`, `.sunset`, `.day`, …), your own (`Environment.hdri(path:)`), or a
    /// procedural `.sky()`. Physically-based materials (`material(.metal…)`) gather their
    /// ambient and reflections from it, so metals read as metal. It adds to any
    /// `directionalLight`/`pointLight`/`spotLight` you set; with no other lights, the
    /// environment alone lights the scene. Per-frame state like the lights, so call it in
    /// `draw()`; the renderer bakes its lighting maps once and caches them. The twenty
    /// built-ins are a menu in the inspector: `@Param var surroundings = Environment.studio`.
    public func environment(_ environment: Environment) {
        drawer.environment(environment, fedLayer: environment.fedLayer)
    }

    /// Clear the image-based-lighting environment for this frame (the default).
    public func noEnvironment() { drawer.noEnvironment() }

    /// Set the material's specular highlight strength (`0` matte, the default;
    /// `~0.5` glossy). Drawing state, saved by `withState`.
    public func specular(_ strength: Double) { drawer.specular(strength) }

    /// Set the material's Blinn-Phong specular exponent. Higher is a tighter,
    /// sharper highlight (default `32`). Drawing state, saved by `withState`.
    public func specularSharpness(_ exponent: Double) { drawer.specularSharpness(exponent) }

    /// Draw subsequent meshes with an ink line around their silhouette, `width`
    /// canvas pixels wide in `color` (black by default): the cartoon's outline,
    /// at home over `material(.toon)` and welcome over any finish.
    ///
    /// ```swift
    /// material(.toon)
    /// outline(width: 3)
    /// drawSphere(radius: 1)
    /// ```
    ///
    /// The line holds its width at any distance, like a pen, and takes the depth
    /// test, so a nearer shape hides a farther one's line. It is drawn as an
    /// inverted hull (the mesh once more, pushed out along its normals, with the
    /// faces toward the eye culled), so a hard-edged mesh such as a box opens a
    /// small notch at each corner while a smooth one takes a clean line. Solid
    /// and textured meshes take it; wireframe, matcap, instanced, and field draws
    /// do not, and the path-traced export leaves it out. Drawing state, saved by
    /// `withState`; `noOutline()` takes it off, and `Material.outlined(_:color:)`
    /// is the same setting carried on a material value.
    public func outline(width: Double, color: Color = .black) {
        drawer.outline(width: width, color: color)
    }

    /// Draw subsequent meshes with no ink line (the default). Drawing state,
    /// saved by `withState`.
    public func noOutline() { drawer.noOutline() }

    /// Give subsequent meshes a whole `Material` finish at once — its specular,
    /// specularSharpness, and any iridescence, instead of setting those parameters one by one.
    /// The surface *color* stays the current `fill`. Reach for a built-in
    /// (`.clay`, `.plastic`, `.glossy`, `.soapBubble`, …) or build/tweak your own.
    /// Drawing state, saved by `withState`.
    public func material(_ material: Material) { drawer.material(material) }

    /// Draw subsequent meshes as a wireframe (their triangle edges only, the faces
    /// see-through) instead of filled, lit surfaces. The edges take the current
    /// `stroke` color (or `fill` if no stroke) and `strokeWeight`. Pass `false` to go
    /// back to solid. Drawing state, saved by `withState`. Works on any mesh (a
    /// generated primitive or a loaded model).
    public func wireframe(_ on: Bool = true) { drawer.wireframe(on) }

    /// Draw subsequent meshes as hidden-line solids: the faces in the current
    /// `fill`, shaded as usual, and over them only the lines that describe the
    /// form, in the current `stroke` at `strokeWeight`. Those lines are the
    /// mesh's **creases**, where two faces meet at more than `creaseAngle`
    /// (radians); its **boundary**, where the surface ends; and its
    /// **silhouette**, where the surface turns away from the eye. A box gives
    /// its twelve edges and no diagonals, a sphere its outline.
    ///
    /// ```swift
    /// background(.white)
    /// fill(.white)                 // the faces: the paper's color
    /// stroke(.black)
    /// strokeWeight(1)              // one point on screen, near or far
    /// featureEdges()
    /// drawMesh(.box(size: 1), instances: copies)
    /// ```
    ///
    /// The faces write depth, so a near solid hides the edges of a far one and
    /// a face never hides its own. The weight is in canvas points, a hairline
    /// on every copy whatever its size, or in the world under
    /// `strokeWeight(_:in: .world)`. Under `drawMesh(_:instances:)` the edges of
    /// every copy are one more GPU draw beside the solids', placed by the same
    /// matrices, so ten thousand boxes cost what their faces cost; the edges of
    /// a mesh are found once and kept while it is drawn, and a mesh rebuilt each
    /// frame over the same index buffer keeps how its faces meet and redoes
    /// only the crease test. `noStroke()` leaves the
    /// edges out; `wireframe()` wins over this, and a mesh field draws its
    /// faces only.
    /// The edges are lines, not geometry: they cast no shadow and a path-traced
    /// export draws them over its picture. `lineDrawing(of:)` is the same idea
    /// as vector paths for a plotter. Drawing state, saved by `withState`.
    public func featureEdges(creaseAngle: Double = .pi / 6) {
        drawer.featureEdges(creaseAngle: creaseAngle)
    }

    /// Draw subsequent meshes without their feature edges (the default).
    /// Drawing state, saved by `withState`.
    public func noFeatureEdges() { drawer.noFeatureEdges() }

    /// Wrap subsequent meshes in a *matcap* — a sphere texture (`Matcap.chrome`, any
    /// matcap `Image`, or a `Matcap.shaded(…)`) sampled by the view-space normal — so
    /// the whole look comes from the image and the scene lights and `material(_:)` are
    /// bypassed. Tinted by the current `fill` (`.white` shows it as-is). `noMatcap()`
    /// returns to the lit material path. Drawing state, saved by `withState`.
    public func matcap(_ image: Image?) { drawer.matcap(image) }

    /// Wrap subsequent meshes in a built-in or generated `Matcap` — `matcap(.chrome)`,
    /// `matcap(Matcap.shaded(baseColor: .teal))`, … — the same shape as `material(_:)`.
    /// The look comes entirely from the matcap; the scene lights and `material(_:)` are
    /// bypassed. Tinted by the current `fill`. Drawing state, saved by `withState`.
    public func matcap(_ matcap: Matcap) { drawer.matcap(matcap) }

    /// Stop matcap shading — subsequent meshes light through the normal material model.
    public func noMatcap() { drawer.noMatcap() }

    /// Cast shadows this frame from the scene's primary caster, so solids drop shadows
    /// onto a floor and onto one another. The caster is the first directional light or,
    /// if the scene has none, the first spot light. Per-frame state like the lights and
    /// camera, so call it in `draw()`, after setting a camera and at least one directional
    /// or spot light (`directionalLight`/`spotLight`/`lights()`); it's a no-op
    /// otherwise. The shadow frustum auto-fits the scene around the camera target. Pass
    /// `false`, or call `noShadows()`, to turn shadows back off.
    public func castShadows(_ on: Bool = true) { on ? drawer.castShadows() : drawer.noShadows() }

    /// Stop casting shadows (the default).
    public func noShadows() { drawer.noShadows() }

    /// Add contact shadows this frame: a short screen-space ray marched from each mesh
    /// pixel toward the casting light through the scene's own depth, darkening the fine
    /// seam where a shadow map's resolution and bias leave a resting object floating.
    /// A refinement over `castShadows()`, which picks the caster; call both in `draw()`
    /// (a no-op without a caster or a camera). `length` is the ray's reach in world
    /// units; leave it nil to derive a short reach from the scene scale. Works with
    /// every caster kind on any Metal GPU, and only what the camera sees can occlude
    /// (the screen-space envelope). Pass `false`, or call `noContactShadows()`, to
    /// turn it back off.
    public func contactShadows(_ on: Bool = true, length: Double? = nil) {
        on ? drawer.contactShadows(length: length) : drawer.noContactShadows()
    }

    /// Stop adding contact shadows (the default).
    public func noContactShadows() { drawer.noContactShadows() }

    /// Ray-trace reflections of the scene off its physically-based (metallic-roughness)
    /// surfaces this frame, so a metal mirrors the *actual scene around it*: other meshes,
    /// the floor, even geometry off the edge of the screen, instead of only its environment.
    /// This is the clean, artifact-free reflection: it traces the real geometry, so there are
    /// none of screen-space reflection's contact-edge streaks or off-screen cutoffs. Per-frame
    /// state like the lights and camera, so call it in `draw()`. Needs a ray-tracing GPU (Apple
    /// silicon) and an `environment(_:)` (a metal reflects its environment where a ray leaves
    /// the scene); every solid mesh in the frame reflects. A no-op without those: the
    /// environment reflection remains. Pass `false` to turn it back off.
    public func rayTracedReflections(_ on: Bool = true) { drawer.rayTracedReflections(on) }

    /// Show the scene *through* this frame's glass, on any Metal GPU. A transmissive
    /// material (`Material.glass`) normally shows only its `environment(_:)`, so a bottle
    /// standing in front of a drawn scene stays empty: the wall behind it, the floor, the
    /// other objects, none of them appear inside the glass. With this on, they do. The
    /// renderer draws the frame a second time with every transmissive surface taken out,
    /// and each piece of glass reads that picture where its own refracted view ray leaves
    /// the body, so a solid sphere gathers a narrower, shifted view the way a glass ball
    /// does and a frosted one blurs it. Per-frame state like the lights, so call it in
    /// `draw()`.
    ///
    /// It needs a camera, an `environment(_:)` (transmission always does), and something
    /// in the frame that transmits; it is a no-op otherwise. Two limits come with reading
    /// the screen rather than tracing rays: only what the camera drew can show through, so
    /// a lookup that leaves the frame fades back into the environment, and one piece of
    /// glass does not appear inside another. A solid body also shifts and gathers the
    /// scene rather than inverting it, since it reads one point per pixel where a lens is
    /// a whole path with a second bend on the way out. `rayTracedReflections()` has none
    /// of those limits and takes over where it runs, so turning both on costs nothing. The second
    /// pass is the price: a frame with glass draws its scene twice. Pass `false`, or call
    /// `noSceneThroughGlass()`, to turn it back off.
    public func sceneThroughGlass(_ on: Bool = true) { drawer.sceneThroughGlass(on) }

    /// Stop showing the scene through glass (the default): transmissive surfaces go back
    /// to refracting the environment alone.
    public func noSceneThroughGlass() { drawer.sceneThroughGlass(false) }

    /// Gather real-time global illumination this frame, so light *bounces*: a red wall
    /// tints the white floor beside it, a bright floor fills in an overhang's shadow, and
    /// a room lit through a doorway glows with light the sun never touches directly. The
    /// renderer keeps a grid of light probes over the scene, re-traces them every frame
    /// against the actual geometry (so moving shapes and moving lights keep bouncing
    /// correctly), and every lit surface adds the bounce light the probes saw. With an
    /// `environment(_:)` the probes also carry sky light into the scene, occlusion
    /// included. `intensity` scales the bounce (1 = physical; higher is an artistic
    /// crank). Per-frame state like the lights and camera, so call it in `draw()`, after
    /// the camera and lights. Needs a ray-tracing GPU (Apple silicon); a no-op otherwise.
    /// Pass `false`, or call `noGlobalIllumination()`, to turn it back off.
    public func globalIllumination(_ on: Bool = true, intensity: Double = 1) {
        on ? drawer.globalIllumination(true, intensity: intensity) : drawer.noGlobalIllumination()
    }

    /// Stop gathering global illumination (the default).
    public func noGlobalIllumination() { drawer.noGlobalIllumination() }

    /// Render caustics this frame: the focused light a glass or a polished metal
    /// throws onto the surfaces around it (the bright loop under a wine glass, the
    /// dancing net beside a chrome ring, the colored spill through a stained pane).
    /// The renderer traces photons from the light through every transmissive
    /// (`Material.glass`) and mirror-polished metallic surface, follows each one
    /// through up to eight reflections and refractions, and draws where it lands as
    /// a small elliptical spot whose shape comes from how the path focused, so the
    /// patterns stay sharp without noise. Emission adapts frame to frame: photons
    /// concentrate where the pattern is detailed or still flickering, and spread out
    /// where it is smooth. `intensity` scales the brightness (1 = physical);
    /// `dispersion` splits refracted light by wavelength for prism rainbows (0 =
    /// none, 1 = full split). The caster light follows the shadow system's priority
    /// (directional first, then spot, then point). Per-frame state like the lights
    /// and camera, so call it in `draw()` after both. Needs a ray-tracing GPU
    /// (Apple silicon), a camera, and a light; a no-op otherwise, and inert while
    /// no material transmits or mirrors. Call `noCaustics()` to turn it back off.
    public func caustics(intensity: Double = 1, dispersion: Double = 0) {
        drawer.caustics(intensity: intensity, dispersion: dispersion)
    }

    /// Stop rendering caustics (the default).
    public func noCaustics() { drawer.noCaustics() }

    /// Temporally anti-alias the 3D scene this frame, refining edges past what MSAA
    /// alone reaches: the renderer nudges the camera's projection by a sub-pixel
    /// offset that changes every frame and folds the resolved frames into a running
    /// average, so a high-contrast silhouette or a thin bright edge settles into a
    /// clean gradient instead of a fixed stair-step, and the residual shimmer of the
    /// screen-space and traced effects calms with it. Exports and snapshots stay
    /// deterministic: a headless frame renders the scene several times at the same
    /// fixed offsets and averages them within the frame, so a video cannot flicker
    /// and two exports of one frame are byte-identical. Per-frame state like the
    /// lights and camera, so call it in `draw()` after the camera; it applies to the
    /// main canvas (not layers or the accumulation surface) and needs an active 3D
    /// camera (a 2D frame is already analytically anti-aliased). Works on any Metal
    /// GPU. Pass `false`, or call `noTemporalAntialiasing()`, to turn it back off.
    public func temporalAntialiasing(_ on: Bool = true) { drawer.temporalAntialiasing(on) }

    /// Stop temporally anti-aliasing (the default).
    public func noTemporalAntialiasing() { drawer.noTemporalAntialiasing() }

    /// Keep the specular highlights of a lit 3D surface from flickering as it moves.
    /// One pixel covers a whole range of shading normals wherever a surface curves
    /// tightly or a normal map turns, and a highlight narrower than that range is a
    /// speck the single sample in that pixel either lands on or misses, so a polished
    /// curve, a bumpy map, or a shape far from the camera crawls with sparkle while it
    /// turns. This widens the roughness of each pixel by how much its own normal
    /// changes across it, which turns the missed speck into a slightly broader
    /// highlight that stays where it is. `strength` scales that widening: 1 is the
    /// published pixel filter, lower keeps more of the original sharpness, higher
    /// calms a difficult surface at the cost of a duller highlight. It costs two
    /// screen-space derivatives per pixel and no extra pass, works on any Metal GPU,
    /// and applies to the physically-based finishes (`Material.metal`, `.dielectric`,
    /// `.glass`, the map-driven surfaces), leaving the stylized shading models alone.
    /// Per-frame state like the lights and camera, so call it in `draw()`. Pass
    /// `false`, or call `noSpecularAntialiasing()`, to turn it back off.
    public func specularAntialiasing(_ on: Bool = true, strength: Double = 1) {
        drawer.specularAntialiasing(on, strength: strength)
    }

    /// Stop widening the roughness for the highlights (the default).
    public func noSpecularAntialiasing() { drawer.noSpecularAntialiasing() }

    /// Temporally upscale the 3D scene this frame: the live window renders the
    /// whole canvas at a reduced resolution and reconstructs the full-size frame
    /// from the sub-pixel-jittered history, so a heavy scene keeps its frame rate
    /// (or spends the headroom on richer content) while edges stay temporally
    /// anti-aliased. `quality` picks the render fraction: `.performance` renders
    /// at half size, `.default` at two-thirds, `.detail` at three-quarters, each
    /// clamped to what the GPU supports. Movers declared with `withMotion { }`
    /// reconstruct exactly, like temporal AA. Exports, snapshots, and frame grabs
    /// never upscale: the headless path renders at full resolution with the
    /// deterministic temporal-AA supersample, so what you keep is always full
    /// quality and byte-stable, and what you see live is the fast preview of it.
    /// Per-frame state like the lights and camera, so call it in `draw()` after
    /// the camera; it applies to the main canvas (not layers or the accumulation
    /// surface), needs an active 3D camera, and needs a GPU with temporal-scaling
    /// support (Apple silicon; elsewhere the frame renders normally with a
    /// one-time note). Call `noTemporalUpscaling()` to turn it back off.
    public func temporalUpscaling(_ quality: RenderQuality = .default) {
        drawer.temporalUpscaling(quality)
    }

    /// Stop temporally upscaling (the default).
    public func noTemporalUpscaling() { drawer.noTemporalUpscaling() }

    /// Show a made frame between the drawn ones, so a scene too heavy to draw at
    /// the display's rate still moves at it: the live window runs `draw()` on
    /// every other refresh, and on the refresh between it shows a frame the
    /// platform interpolator builds from the two drawn either side of it, using
    /// the depth buffer and the same per-pixel motion the upscaler reads (so a
    /// mover declared with `withMotion { }` is carried exactly). The sketch's
    /// own clock still runs on real time, so the motion keeps its speed and only
    /// its sampling halves.
    ///
    /// Two costs to know before reaching for it. A drawn frame waits one refresh
    /// before it is shown, since the made frame belongs *between* it and the one
    /// before, so a sketch driven by the mouse feels about 16 ms later. And a
    /// made frame is a guess: motion faster than the interpolator can follow
    /// falls back to repeating the drawn frame rather than smearing it.
    ///
    /// Per-frame state like the lights and camera, so call it in `draw()` after
    /// the camera. It applies to the main canvas (not layers or the accumulation
    /// surface) and needs an active 3D camera that has a field of view (a
    /// perspective or intrinsic one; an orthographic camera renders normally
    /// with a one-time note), plus a GPU with frame-interpolation support. It
    /// stays off while a take is playing or recording, on a still sketch
    /// (`noLoop()`), and across a wall of several displays, all of which want
    /// every frame drawn. Exports, snapshots, and frame grabs never interpolate:
    /// what you keep is the frames the sketch drew. Call `noFrameInterpolation()`
    /// to turn it back off.
    public func frameInterpolation() { drawer.frameInterpolation() }

    /// Stop showing made frames between the drawn ones (the default).
    public func noFrameInterpolation() { drawer.noFrameInterpolation() }

    /// Motion-blur the 3D scene this frame, the cinematic streak a real camera's
    /// open shutter leaves: each pixel smears along its own screen motion, with
    /// camera movement read from the depth buffer (so panning past a still scene
    /// streaks the whole frame) and per-object movement from the same
    /// `withMotion { }` blocks temporal AA uses (so a mesh flying through a still
    /// frame streaks alone, exactly along its path). `shutter` is the fraction of
    /// a frame interval the virtual shutter stays open: the 0.5 default is the
    /// film-standard 180-degree shutter, smaller values are crisper, 1 smears a
    /// full frame of travel, and values past 1 overdrive the streak for effect.
    /// Exports carry it deterministically (frame k reads the motion from frame
    /// k-1's camera and movers, so a video export streaks exactly like the live
    /// window and two exports of one frame are byte-identical). Per-frame state
    /// like the lights and camera, so call it in `draw()` after the camera; it
    /// applies to the main canvas (not layers or the accumulation surface), needs
    /// an active 3D camera, and does nothing on the very first frame (nothing has
    /// moved yet). The environment backdrop and 2D drawing hold still by design.
    /// Works on any Metal GPU. Call `noMotionBlur()` to turn it back off.
    public func motionBlur(shutter: Double = 0.5) { drawer.motionBlur(shutter: shutter) }

    /// Blur the 3D frame by its own depth, the way the camera's lens would: the
    /// lens is the camera's `aperture` (a radius in world units), `focusDistance`
    /// (from the eye along the view axis, the target's distance when nil), and
    /// `apertureBlades`, the settings the path-traced export reads. A point at
    /// distance d spreads over a disc whose radius grows with |1/focus - 1/d|, so
    /// the blur grows quickly toward the camera and levels off far away, and a
    /// highlight brighter than its surroundings opens into a disc of the iris's
    /// shape, keeping its light. A blurred foreground turns into a veil with the
    /// subject showing through it. `focusRange` holds that many world units either
    /// side of the focus sharp, which no real lens does, for a whole subject in
    /// focus; the blur then grows from the band's edge. `maxBlur` caps the blur's
    /// radius in canvas points (no blur is wider than the frame, so a cap past its
    /// longer side, `.infinity` included, is that side), and `quality` sets how
    /// many samples smooth it.
    ///
    /// ```swift
    /// var lens = Camera3D.orbiting(target: .zero, radius: 2.3, azimuth: 0.4, elevation: 0.3)
    /// lens.aperture = 0.05
    /// lens.focusDistance = 1.8
    /// camera(lens)
    /// depthOfField(focusRange: 0.5)
    /// ```
    ///
    /// It runs on the finished frame after temporal anti-aliasing and before
    /// motion blur, so all three work together, and an export carries it
    /// deterministically. Per-frame state like the lights and camera, so call it
    /// in `draw()`; it applies to the main canvas and needs a perspective camera
    /// with an aperture above 0 and a focus that is a number (with no camera, or
    /// with one a lens cannot be made from, the frame stays sharp and a note says
    /// which it was). The backdrop (the
    /// clear color, the environment, and 2D drawing with no 3D behind it) stands
    /// at the far plane and blurs as the farthest thing in the scene, and 2D drawn
    /// over the scene takes the blur of the surface under it. Call
    /// `noDepthOfField()` to turn it back off.
    public func depthOfField(focusRange: Double = 0, maxBlur: Double = 48,
                             quality: RenderQuality = .default) {
        drawer.depthOfField(focusRange: focusRange, maxBlur: maxBlur, quality: quality)
    }

    /// Stop blurring the 3D frame by its depth (the default).
    public func noDepthOfField() { drawer.noDepthOfField() }

    /// Stop motion-blurring (the default).
    public func noMotionBlur() { drawer.noMotionBlur() }

    /// Let the camera flare on the frame's bright lights.
    ///
    /// Everything else the renderer draws is the light and the surface. A flare is
    /// neither: it is the *camera* misbehaving. Some of a bright source reflects off
    /// the lens's own interfaces instead of passing through them and lands on the
    /// sensor in the wrong place, which is what strings ghosts along the line from
    /// the source through the middle of the frame. Which ghosts appear, where they
    /// sit, how big they are and what color they are all follow from the lens, so
    /// this asks for a lens rather than for a look.
    ///
    /// It composites in linear light before the tone map, beside a bloom, because a
    /// flare is light in the camera and not paint on the picture. Its strength
    /// follows how much of each source the camera can actually *see*, so something
    /// passing in front of a light fades its flare rather than switching it off.
    ///
    /// Per-frame state like the lights and camera, so call it in `draw()`. It needs
    /// a perspective 3D camera and at least one light, and it does nothing without
    /// them. `LensFlare.strength` is the honesty dial: a flare is a lens defect, and
    /// a piece may want it in small measure or not at all. Works on any Metal GPU.
    /// Call `noLensFlare()` to turn it back off.
    public func lensFlare(_ flare: LensFlare = LensFlare()) { drawer.lensFlare(flare) }

    /// Flare on the frame's bright lights, naming just the two things most worth
    /// changing: how strong it is, and which lens makes it.
    public func lensFlare(amount: Double, lens: Lens = .standard) {
        drawer.lensFlare(LensFlare(lens: lens, amount: amount))
    }

    /// Stop flaring (the default).
    public func noLensFlare() { drawer.noLensFlare() }

    /// Set the global-illumination quality (how many rays each light probe traces per
    /// update) as a **hardware-relative** tier, the `shadowQuality` dial's GI sibling:
    /// `.performance` favors frame rate with a grainier, slower-converging bounce,
    /// `.detail` traces more rays for a smoother one, and `.default` is the balanced
    /// choice for the GPU (lifted to `.detail` automatically on `--export`/headless,
    /// where it also deepens the in-frame convergence). The probe grid itself stays the
    /// same size on every tier, so the light field's structure never shifts between
    /// tiers, only how finely it is sampled. A persistent setting; set it once in
    /// `setup()` or `draw()`. Read only while `globalIllumination()` is on.
    public func globalIlluminationQuality(_ quality: RenderQuality = .default) {
        drawer.globalIlluminationQuality(quality)
    }

    /// Set the soft-shadow quality (how many rays the ray-traced point caster traces per
    /// pixel) as a **hardware-relative** tier: the dial to trade frame rate for nicer
    /// shadows. The tier scales with the GPU, like a game's quality presets: `.default` is
    /// the frame-rate-safe choice on a software-ray-tracing GPU (M1/M2) and a richer one on
    /// a hardware-RT GPU (M3 and up), so better hardware lifts your shadows with no code
    /// change; `.detail` shifts up from there, `.performance` down. A persistent setting;
    /// set it once in `setup()` or `draw()`. Only the ray-traced point path reads it;
    /// directional/spot shadows and the non-RT cube fallback are unaffected.
    public func shadowQuality(_ quality: RenderQuality = .default) { drawer.shadowQuality(quality) }

    /// How finely [ray-traced reflections](../../Docs/3D/3D.md#rt-reflections) are traced.
    /// The reflection layer traces one ray per pixel of the drawable, which is most of what
    /// a reflective frame costs. `.performance` halves the layer in each direction, so the
    /// trace does a quarter of the work and the surfaces read it scaled back up. The picture
    /// pays for it twice. A curved mirror quantizes, since one traced ray now serves four
    /// screen pixels facing different ways. And a mirror reads a little weaker, since the
    /// layer's hit coverage smears at every silhouette. `.default` and `.detail` keep the
    /// layer full size. A persistent setting; set it once in `setup()` or `draw()`. An
    /// export resolves `.default` up to `.detail`, so exported art keeps the full-size
    /// layer unless you ask for `.performance` outright.
    public func reflectionQuality(_ quality: RenderQuality = .default) {
        drawer.reflectionQuality(quality)
    }

    /// How many surfaces a [ray-traced reflection](../../Docs/3D/3D.md#rt-reflections)
    /// may shade along one chain. The default of 2 is a mirror and what that mirror sees:
    /// the reflected surface, and *its* own reflection, which ends at the environment.
    /// That is enough for a single mirror, and it is what keeps a polished corner honest.
    /// Two mirrors facing each other need more: at 2 the tunnel of images stops at the
    /// third door and shows the environment instead, and every step you add opens one more
    /// door. Raise it for a hall of mirrors, a mirrored box, or a metal room. Each step
    /// costs another traced ray per reflected pixel, and the images dim quickly, so 3 or 4
    /// is usually all you can see. Clamped to 2…8. A persistent setting; set it once in
    /// `setup()` or `draw()`. Read only where `rayTracedReflections()` is on.
    public func reflectionBounces(_ count: Int = 2) { drawer.reflectionBounces(count) }

    /// Trace a rough surface's [reflection](../../Docs/3D/3D.md#rt-reflections) as a
    /// spread lobe rather than as a single mirror ray.
    ///
    /// A mirror sends every ray one way, so one ray describes it. A satin floor, brushed
    /// steel, or a waxed table sends each ray a slightly different way, and what you see
    /// in it is the average of all of them. Without this, Ollin traces the mirror ray and
    /// then fades it into the blurred environment as the surface gets rougher, so a satin
    /// floor in a room reflects the sky instead of the room. With it on, the rays spread
    /// by the surface's own roughness and each pixel also borrows the rays its neighbors
    /// sent, which is what turns a handful of rays into a smooth reflection instead of
    /// sparkle. A near-mirror surface looks the same either way.
    ///
    /// It costs one more full-screen pass, and it reaches surfaces up to about
    /// three-quarters rough; past that the environment is the honest answer and Ollin
    /// goes back to it. Needs `rayTracedReflections()` and a ray-tracing GPU. A
    /// persistent setting; set it once in `setup()` or `draw()`.
    public func glossyReflections(_ on: Bool = true) { drawer.glossyReflections(on) }

    /// Set the soft-shadow ray count to an **exact** value (1…64), the hardware-independent
    /// alternative to `shadowQuality`: for fine control, pushing past the presets on a fast
    /// GPU, or a render that should look identical across machines. Under an export's
    /// temporal anti-aliasing a traced caster's count is shared out among the passes (each
    /// traces its share, at least one ray), so it is how many points on the light the frame
    /// traces in all. Persistent.
    public func shadowSamples(_ count: Int) { drawer.shadowSamples(count) }

    /// Set the caustics quality (how many photons each frame traces, and how finely
    /// the emission map steers them) as a **hardware-relative** tier, the
    /// `shadowQuality` dial's caustics sibling: `.performance` favors frame rate
    /// with a coarser pattern, `.detail` traces more photons for a finer one, and
    /// `.default` is the balanced choice for the GPU (lifted to `.detail`
    /// automatically on `--export`/headless). A persistent setting; set it once in
    /// `setup()` or `draw()`. Read only while `caustics()` is on.
    public func causticsQuality(_ quality: RenderQuality = .default) {
        drawer.causticsQuality(quality)
    }

    /// Set how **soft** a cast shadow's penumbra is, 0…1 (the contact-hardening dial). `0` is a
    /// hard edge (the classic shadow look); the `0.5` default sharpens the shadow where an object
    /// meets a surface and blurs it as it falls away (physically plausible soft shadows); `1` is
    /// very soft. It softens the directional and spot casters (a variable-kernel filter on their
    /// shadow maps) **and** the ray-traced point caster's area light, so one parameter controls every
    /// shadow kind. A persistent setting; set it once in `setup()` or `draw()`.
    public func shadowSoftness(_ amount: Double = 0.5) { drawer.shadowSoftness(amount) }

    /// Set the raymarched-SDF (`drawSDF3D`) quality: the dial to trade fidelity for frame rate
    /// on the fullscreen sphere-tracer, whose cost is bound to the pixels the field covers. It
    /// sets the internal resolution the field is traced at (a depth-preserving upsample
    /// composites it back to the window): `.detail` traces at full resolution, `.default` at a
    /// half-resolution **budget** (¼ the pixels, the out-of-the-box choice that keeps a busy
    /// field smooth), `.performance` at a quarter-resolution budget (1/16 the pixels, for the
    /// heaviest fields). The budget is **coverage-adaptive**: it applies in full when the field
    /// fills the screen, and a field covering less of it (a dollied-out camera) is traced
    /// denser, up to full resolution, for the same marched-pixel cost, so zooming out never
    /// dissolves the surface into upsampled blur. With the automatic `.default`, `--export` and
    /// headless renders trace at full resolution, so exported art is never downscaled. A
    /// persistent setting, set once in `setup()` or `draw()`. Only `drawSDF3D` reads it;
    /// rasterized meshes and the 2D path are unaffected.
    public func raymarchQuality(_ quality: RenderQuality = .default) { drawer.raymarchQuality(quality) }

    /// Set the raymarched-SDF camera-march step count to an **exact** value (16…512), the
    /// hardware-independent alternative to `raymarchQuality`: more steps resolve a deeper or
    /// more intricate field, fewer run faster. Always full resolution (the resolution scaling is
    /// the `raymarchQuality` *tiers*). Persistent.
    public func raymarchSteps(_ count: Int) { drawer.raymarchSteps(count) }

    /// Set the raymarched-SDF resolution budget to an **exact fraction** (0.1…1.0): the
    /// custom-percentage alternative to the `raymarchQuality` tiers (which are 1.0 / 0.5 / 0.25),
    /// e.g. `raymarchResolution(0.75)` traces the field at 75% resolution when it fills the
    /// screen. Like the tiers it is **coverage-adaptive**: a field covering less of the screen
    /// is traced denser, up to full resolution, at the same marched-pixel cost, so a
    /// dollied-out field stays crisp. A depth-preserving upsample composites the trace back
    /// (meshes still occlude it). Unlike the automatic tier default, an explicit fraction is
    /// honored on `--export` too. Persistent.
    public func raymarchResolution(_ fraction: Double) { drawer.raymarchResolution(fraction) }

    // MARK: 3D atmosphere (fog & volumetric light)

    /// Wrap this frame's 3D scene in fog: every surface fades toward the fog color with
    /// distance, and the air itself washes over the backdrop, so depth reads at a glance
    /// and far geometry recedes into atmosphere. `density` is how thick the air is (in
    /// inverse world units: at the 0.08 default a surface ~9 units away reads about half
    /// fog; double it for soup, halve it for haze). A `heightFalloff` above 0 thins the
    /// fog with altitude (`density · e^(−falloff·height)`), the low-lying morning-mist
    /// look: ground stays wrapped while peaks rise clear. Per-frame state like the
    /// lights and camera, so call it in `draw()`; `noFog()` turns it back off. 2D
    /// drawing never fogs. Pairs with `volumetricLight()` to make the beams in the air
    /// visible too.
    public func fog(_ color: Color, density: Double = 0.08, heightFalloff: Double = 0) {
        drawer.fog(color, density: density, heightFalloff: heightFalloff)
    }

    /// Wrap this frame's 3D scene in a `Fog` value: a color, a `veil` (how much of a
    /// surface at the camera's target distance is fog) and a `pooling` (how fast it
    /// thins with height, in target distances), so `.mist` reads alike at any scene
    /// scale. The presets (`.haze`, `.mist`, `.thick`, `.groundMist`, `.night`) sit on
    /// the inspector's menu as a `@Param`. Per-frame state like the bare call;
    /// `noFog()` turns it back off.
    public func fog(_ fog: Fog) { drawer.fog(fog) }

    /// Clear the fog (the default).
    public func noFog() { drawer.noFog() }

    /// Wrap this frame's 3D scene in **aerial perspective**: fog's physical cousin, the
    /// depth cue that sells scale outdoors. The air's extinction is split by wavelength
    /// (short wavelengths scatter out first, so a far silhouette warms and desaturates)
    /// while the sun's light scatters *into* the view path (blue looking across the
    /// scene, brighter and whiter looking toward the sun), so distant geometry recedes
    /// into the sky instead of into a flat color. `density` is the optical depth per
    /// world unit, like fog's; leave it nil and it derives from the camera framing so a
    /// bare call reads alike at any scene scale. `haziness` (0…1) is how much of the
    /// air is aerosol: 0 the crisp molecular blue-shift, 1 a gray haze with a strong
    /// halo around the sun. `heightFalloff` thins the air with altitude, as in `fog`.
    /// `sun` points **toward** the sun; leave it nil to follow the `.sky` environment
    /// (rotation included), else the first directional light, else a default elevation.
    /// Replaces `fog` (the last call wins); `volumetricLight()` beams read it the same
    /// way. Per-frame state, so call it in `draw()`; `noAerialPerspective()` turns it
    /// back off. 2D drawing is never touched.
    public func aerialPerspective(density: Double? = nil, haziness: Double = 0.3,
                                  heightFalloff: Double = 0, sun: Vector3? = nil) {
        drawer.aerialPerspective(density: density, haziness: haziness,
                                 heightFalloff: heightFalloff, sun: sun)
    }

    /// Turn aerial perspective back off (the default).
    public func noAerialPerspective() { drawer.noAerialPerspective() }

    /// Make this frame's directional and spot lights visible **in the air**: a per-pixel
    /// march accumulates the light scattered toward the eye, so a spot's cone becomes a
    /// stage beam, a cookie projects lace through the haze, an IES profile's throw shows
    /// its real shape, and (with `castShadows()`) occluders carve crepuscular light
    /// shafts. `amount` scales the glow; `anisotropy` (−1…1) is how strongly the medium
    /// scatters forward: near 1 the beams flare when you look toward the light, 0 glows
    /// evenly from every angle. Works with or without `fog(_:density:heightFalloff:)`:
    /// alone, the air stays clear and only the beams appear (the dark-stage look); with
    /// fog, the beams take its density and color. Directional and spot lights
    /// participate; point and area lights light surfaces only. Per-frame state, so call
    /// it in `draw()`; `noVolumetricLight()` turns it back off.
    public func volumetricLight(_ amount: Double = 1, anisotropy: Double = 0.5) {
        drawer.volumetricLight(amount, anisotropy: anisotropy)
    }

    /// Turn the volumetric march back off (the default).
    public func noVolumetricLight() { drawer.noVolumetricLight() }

    /// Set the volumetric march's quality tier: the step count along each view ray
    /// (`.performance` 16, `.default` 32, `.detail` 64). With the automatic `.default`,
    /// `--export` and headless renders resolve to `.detail`, so exported beams are never
    /// steppier than the live window. A persistent setting, set once in `setup()` or
    /// `draw()`.
    public func volumetricQuality(_ quality: RenderQuality = .default) { drawer.volumetricQuality(quality) }

    /// Set the volumetric march's step count to an **exact** value (8…128), the
    /// hardware-independent alternative to `volumetricQuality`. Persistent.
    public func volumetricSteps(_ count: Int) { drawer.volumetricSteps(count) }

    // MARK: 3D — solid primitives & meshes

    /// Draw a solid 3D `Mesh` through the active camera with depth testing (set a
    /// camera first with `camera`/`perspective`/`ortho`). The mesh follows the 3D
    /// transform stack — `translate`/`rotate`/`scale` place and orient it — and takes
    /// the current `fill` color, shaded by the default rig until you set lights of
    /// your own (`lights()`, `directionalLight`, …) or call `noLights()`, which
    /// draws it flat and unlit in its `fill`. A no-op without a camera. The
    /// primitive calls below are sugar over this.
    public func drawMesh(_ mesh: Mesh) { drawer.drawMesh(mesh) }

    /// Draw a mesh that **changes shape** from frame to frame (a ribbon rebuilt
    /// every frame, a marching-cubes surface, a cloth), handing the renderer
    /// last frame's vertex positions so `temporalAntialiasing()` follows every
    /// vertex exactly and `motionBlur()` streaks it along its own motion.
    /// `withMotion { }` covers a mesh that *moves whole*, since it remembers the
    /// block's transform; a mesh whose vertices move on their own leaves no such
    /// record, so under temporal AA it falls back to the conservative blend and
    /// under motion blur it takes only the camera's streak. `previous` is the
    /// mesh's `positions` as they were last frame, in the same count and order
    /// (keep the array from one frame to the next and hand it over before you
    /// rebuild); a count that does not match notes once and draws the mesh with
    /// transform-only motion. Inside a `withMotion` block the previous positions
    /// use last frame's placement of that block too, so a mesh that both moves
    /// and changes shape writes the sum; outside one the call is its own mover,
    /// keyed by its call site like `withMotion`. Purely additive: with both
    /// features off the mesh draws as `drawMesh(_:)` does.
    ///
    /// ```swift
    /// drawMesh(ribbon, previous: lastPositions)
    /// lastPositions = ribbon.positions
    /// ```
    public func drawMesh(_ mesh: Mesh, previous: [Vector3],
                         file: String = #fileID, line: Int = #line) {
        if drawer.hasOpenMotionBlock {
            drawer.drawMesh(mesh, previous: previous)
        } else {
            drawer.withMotion(source: "\(file):\(line)") {
                drawer.drawMesh(mesh, previous: previous)
            }
        }
    }

    /// Draw `mesh` once per placement in `instances`, as one instanced GPU draw:
    /// the mesh uploads once and the GPU places every copy, so a field of
    /// thousands costs one draw call. Each `MeshInstance` gives a copy its
    /// position, rotation, scale, and an optional tint; copies shade exactly
    /// like solid meshes (the current `fill` and `material(_:)` finish, lights,
    /// shadows received, image-based lighting, fog) and cast into the shadow
    /// maps. They stand in the ray-traced scene as well, so a mirror shows them
    /// and a traced shadow falls from them. The transform stack moves the whole
    /// field together. Copies draw on the solid lit path: textures, wireframe,
    /// and matcap don't apply to them yet. A no-op without a camera.
    public func drawMesh(_ mesh: Mesh, instances: [MeshInstance]) {
        drawer.drawMeshInstanced(mesh, instances: instances)
    }

    /// The GPU-resident sibling: draw `count` copies (defaulting to the buffer's
    /// element count) whose `OllinMeshInstance` placements live in a compute
    /// buffer a kernel writes, so a simulation can move a hundred thousand
    /// copies without the positions ever visiting the CPU. The matrices are
    /// absolute world space (the kernel owns the placement, so the transform
    /// stack is not composed on top); `color` multiplies the surface color.
    /// These copies stand in the ray-traced scene too, at roughly two
    /// microseconds of GPU time each per frame while a traced pass is on.
    public func drawMesh(_ mesh: Mesh, instances: ComputeBuffer<OllinMeshInstance>,
                         count: Int? = nil) {
        drawer.drawMeshInstanced(mesh, instanceBuffer: instances, count: count ?? instances.count)
    }

    /// Draw a retained `MeshField`: a whole world of placed meshes in ONE call,
    /// every frame, with the GPU deciding per copy what the camera can see.
    /// Build the field in `setup()` (`field.place(mesh, at: copies)`), hold it,
    /// and draw it here; the transform stack moves the whole field, and copies
    /// out of view cost (almost) nothing. A field also stands in the ray-traced
    /// scene, up to its `tracedCopyBudget`. Drawn again in the same frame, on
    /// the canvas and in a layer through another camera, it is the same copies
    /// seen twice, each view culled for itself; drawn again under another
    /// transform, it is the copies placed a second time. A no-op without a
    /// camera.
    public func drawMeshField(_ field: MeshField) { drawer.drawMeshField(field) }

    /// Draw a `StrandField`: a patch of grass-like blades the GPU grows inside
    /// the draw call itself. No geometry exists anywhere (no vertex, index, or
    /// instance buffer); the camera decides per tile what to skip and how much
    /// detail distant blades deserve, and every blade sways on the sketch
    /// clock. Blades shade like solid meshes (lights, shadows received,
    /// image-based lighting, fog) with the current `material(_:)` finish, and
    /// the transform stack places the patch. A no-op without a camera.
    public func drawStrands(_ field: StrandField) { drawer.drawStrands(field) }

    /// Build one frame of a moving sea on the GPU: a wave spectrum, an inverse
    /// Fourier transform of it, and the surface that comes out, as a layer.
    /// Call it in `draw()` (it is per-frame work, like a generator) and hand
    /// the result to `drawOcean(_:)`.
    ///
    /// ```swift
    /// let sea = makeOceanField(.swell)
    /// drawOcean(sea, segments: 220, tiles: 3)
    /// ```
    ///
    /// `resolution` is how many texels the field carries along each side: 256
    /// is the default, 128 is cheaper and coarser, 512 holds finer chop. It is
    /// rounded to a power of two, which is what the transform works on.
    public func makeOceanField(_ ocean: Ocean = .breeze, resolution: Int = 256) -> OceanField {
        drawer.makeOceanField(ocean, time: time, resolution: resolution)
    }

    /// One frame of a sea at an instant you name, rather than at the sketch
    /// clock: for scrubbing, for a still, or for a sea that runs at its own
    /// speed (`makeOceanField(.storm, at: time * 0.4)`).
    public func makeOceanField(_ ocean: Ocean, at time: Double, resolution: Int = 256) -> OceanField {
        drawer.makeOceanField(ocean, time: time, resolution: resolution)
    }

    /// Draw a wave field as water: a grid the GPU builds inside the draw call,
    /// each corner moved by the field and lit as a water surface (the body color
    /// under it, the sky or the environment reflected off it, the sun's
    /// sparkle, and foam where a crest folds over). The transform stack places
    /// the patch and the camera decides the view; a no-op without a camera.
    ///
    /// `segments` is how finely the grid is cut (more is smoother and dearer),
    /// and `tiles` how many periods of the field the water covers, which is how
    /// it reaches the horizon without the waves growing.
    public func drawOcean(_ field: OceanField, segments: Int = 192, tiles: Int = 1,
                          water: WaterSurface = .open) {
        drawer.drawOcean(field, segments: segments, tiles: tiles, water: water)
    }

    /// Draw a loaded `Scene`: every node's mesh at its authored place, the node
    /// transforms composed down the tree and onto the 3D transform stack (so
    /// `translate`/`rotate`/`scale` before this call move the whole scene). The
    /// scene's authored cameras and lights are data you apply yourself:
    /// `camera(scene.camera ?? .orbiting(radius: 6))`, then `light(_:)` each of
    /// `scene.lights`. Load one with `loadScene`; a no-op without a camera.
    public func drawScene(_ scene: Scene) { drawer.drawScene(scene) }

    /// Draw a box centered at the model origin, `width` (x) × `height` (y) ×
    /// `depth` (z) world units. Position it with the transform stack.
    public func drawBox(width: Double, height: Double, depth: Double) {
        drawer.drawMeshPrimitive(.box(width: width, height: height, depth: depth),
                                 mesh: .box(width: width, height: height, depth: depth))
    }

    /// Draw a cube centered at the model origin, `size` world units on each edge.
    public func drawBox(size: Double = 1) {
        drawer.drawMeshPrimitive(.box(size: size), mesh: .box(size: size))
    }

    /// Draw a sphere centered at the model origin. `segments` divide it around the
    /// equator, `rings` from pole to pole.
    public func drawSphere(radius: Double = 0.5, segments: Int = 32, rings: Int = 16) {
        drawer.drawMeshPrimitive(.sphere(radius: radius),
                                 mesh: .sphere(radius: radius, segments: segments, rings: rings))
    }

    /// Draw a cylinder centered at the model origin, its axis along y. `caps`
    /// closes the two ends (on by default).
    public func drawCylinder(radius: Double = 0.5, height: Double = 1,
                             segments: Int = 32, caps: Bool = true) {
        drawer.drawMeshPrimitive(.cylinder(radius: radius, height: height),
                                 mesh: .cylinder(radius: radius, height: height, segments: segments, caps: caps))
    }

    /// Draw a flat plane centered at the model origin in the x–z ground plane,
    /// `width` (x) × `depth` (z) world units, facing up (+y). Drawn double-sided.
    public func drawPlane(width: Double = 1, depth: Double = 1, segments: Int = 1) {
        drawer.drawMesh(.plane(width: width, depth: depth, segments: segments))
    }

    /// Draw the floor: a thin square slab whose top surface sits at height
    /// `y`, so bodies resting on `y = 0` stand on it by default. The one call
    /// that replaces the place-a-thin-box block at the bottom of most scenes:
    ///
    /// ```swift
    /// drawGround()                                      // 24 x 24, top at y = 0
    /// drawGround(size: 40, color: Color(hex: 0x2E3440),
    ///            material: .dielectric(roughness: 0.85))
    /// ```
    ///
    /// `color` and `material` apply to the slab alone and leave the standing
    /// state untouched; left out, the slab takes the current fill and
    /// material like any other draw call. A slab rather than a bare plane, so
    /// shadows, reflections, and physics debug views read a real thickness.
    public func drawGround(size: Double = 24, at y: Double = 0, thickness: Double = 0.12,
                           color: Color? = nil, material: Material? = nil) {
        withState {
            if let color { fill(color) }
            if let material { self.material(material) }
            translate(0, y - thickness / 2, 0)
            drawBox(width: size, height: thickness, depth: size)
        }
    }

    /// Draw a torus (ring) centered at the model origin in the x–z plane: `radius`
    /// from the center to the tube's center, `tube` the tube's own radius.
    public func drawTorus(radius: Double = 0.5, tube: Double = 0.2,
                          segments: Int = 48, sides: Int = 24) {
        drawer.drawMeshPrimitive(.torus(radius: radius, tube: tube),
                                 mesh: .torus(radius: radius, tube: tube, segments: segments, sides: sides))
    }

    /// Draw a cone centered at the model origin, its axis along y (base down, apex up).
    public func drawCone(radius: Double = 0.5, height: Double = 1, segments: Int = 32) {
        drawer.drawMeshPrimitive(.cone(radius: radius, height: height),
                                 mesh: .cone(radius: radius, height: height, segments: segments))
    }

    /// Draw a square-base pyramid centered at the model origin, `width` (x) ×
    /// `depth` (z) base rising to an apex. Faceted (flat sides).
    public func drawPyramid(width: Double = 1, depth: Double = 1, height: Double = 1) {
        drawer.drawMesh(.pyramid(width: width, depth: depth, height: height))
    }

    /// Draw a helix (coiled tube) centered at the model origin, its axis along y.
    /// `turns` coils over `height`; `radius` is the coil radius, `tube` the tube's.
    /// `capped: false` leaves its two ends open.
    public func drawHelix(radius: Double = 0.5, tube: Double = 0.12, turns: Double = 3,
                          height: Double = 1, segments: Int = 240, sides: Int = 12,
                          capped: Bool = true) {
        drawer.drawMesh(.helix(radius: radius, tube: tube, turns: turns,
                               height: height, segments: segments, sides: sides, capped: capped))
    }

    /// Draw a regular icosahedron (20 faces) centered at the model origin, its
    /// vertices on a sphere of `radius`.
    public func drawIcosahedron(radius: Double = 0.5) {
        drawer.drawMesh(.icosahedron(radius: radius))
    }

    /// Draw a regular dodecahedron (12 faces) centered at the model origin, its
    /// vertices on a sphere of `radius`.
    public func drawDodecahedron(radius: Double = 0.5) {
        drawer.drawMesh(.dodecahedron(radius: radius))
    }

    /// Draw a (p, q) torus knot centered at the model origin: a tube winding `p`
    /// times around the axis and `q` times around the hole (coprime for a true knot).
    public func drawTorusKnot(p: Int = 2, q: Int = 3, radius: Double = 0.5, tube: Double = 0.16,
                              segments: Int = 240, sides: Int = 14) {
        drawer.drawMesh(.torusKnot(p: p, q: q, radius: radius, tube: tube,
                                   segments: segments, sides: sides))
    }

    /// Draw a regular tetrahedron (4 faces) centered at the model origin.
    public func drawTetrahedron(radius: Double = 0.5) { drawer.drawMesh(.tetrahedron(radius: radius)) }

    /// Draw a regular octahedron (8 faces) centered at the model origin.
    public func drawOctahedron(radius: Double = 0.5) {
        drawer.drawMeshPrimitive(.octahedron(radius: radius), mesh: .octahedron(radius: radius))
    }

    /// Draw a capsule (cylinder with hemispherical caps) centered at the model
    /// origin, axis along y. `height` is the straight section (total = height + 2·radius).
    public func drawCapsule(radius: Double = 0.4, height: Double = 0.8,
                            segments: Int = 32, rings: Int = 8) {
        drawer.drawMeshPrimitive(.capsule(radius: radius, height: height),
                                 mesh: .capsule(radius: radius, height: height, segments: segments, rings: rings))
    }

    /// Draw a capsule spanning `from` to `to` end to end, its round tips on the
    /// two points (the straight section shortens by the radius at each end), the
    /// solid way to draw a bone or strut between two 3D points.
    public func drawCapsule(from: Vector3, to: Vector3, radius: Double,
                            segments: Int = 32, rings: Int = 8) {
        drawer.drawCapsule(from: from, to: to, radius: radius, segments: segments, rings: rings)
    }

    /// Draw a box with rounded edges centered at the model origin, the edges
    /// filleted by `radius`. `segments` is the per-face grid resolution.
    public func drawRoundedBox(width: Double = 1, height: Double = 1, depth: Double = 1,
                               radius: Double = 0.15, segments: Int = 20) {
        drawer.drawMeshPrimitive(.roundBox(width: width, height: height, depth: depth, radius: radius),
                                 mesh: .roundedBox(width: width, height: height, depth: depth,
                                                   radius: radius, segments: segments))
    }

    /// Draw a rounded cube `size` on each edge, filleted by `radius`.
    public func drawRoundedBox(size: Double, radius: Double = 0.15, segments: Int = 20) {
        drawer.drawMeshPrimitive(.roundBox(size: size, radius: radius),
                                 mesh: .roundedBox(width: size, height: size, depth: size,
                                                   radius: radius, segments: segments))
    }

    /// Draw a geodesic sphere (subdivided icosahedron) centered at the model origin
    /// — evenly sized triangles, no pole pinching. `subdivisions` sets the detail.
    public func drawIcosphere(radius: Double = 0.5, subdivisions: Int = 2) {
        drawer.drawMesh(.icosphere(radius: radius, subdivisions: subdivisions))
    }

    /// Draw a tube of `radius` swept along a 3D `path` (the helix/knot machinery,
    /// open to any curve). `closed` joins the ends into a loop; an open path's
    /// ends are closed with flat disks, and `capped: false` leaves them open.
    public func drawTube(_ path: [Vector3], radius: Double = 0.1, sides: Int = 12,
                         closed: Bool = false, capped: Bool = true) {
        drawer.drawMesh(.tube(along: path, radius: radius, sides: sides, closed: closed, capped: capped))
    }

    /// Draw a 2D `shape` carried along a 3D `path`, sized by `scale` and turned
    /// by `twist` (each read at the fraction along the path), the ends capped
    /// on an open path. See `Mesh.sweep(_:along:scale:twist:capped:)`.
    public func drawSweep(_ shape: Shape, along path: Curve3D,
                          scale: (Double) -> Double = { _ in 1 },
                          twist: (Double) -> Double = { _ in 0 },
                          capped: Bool = true) {
        drawer.drawMesh(.sweep(shape, along: path, scale: scale, twist: twist, capped: capped))
    }

    /// Draw a closed outline carried along a 3D `path`. See
    /// `Mesh.sweep(_:along:scale:twist:capped:)`.
    public func drawSweep(_ outline: [Vector2], along path: Curve3D,
                          scale: (Double) -> Double = { _ in 1 },
                          twist: (Double) -> Double = { _ in 0 },
                          capped: Bool = true) {
        drawer.drawMesh(.sweep(outline, along: path, scale: scale, twist: twist, capped: capped))
    }

    /// Draw a surface through several 2D `sections` laid along a 3D `path`,
    /// each at its fraction of the way in `at` (spaced evenly when left out)
    /// and blended one into the next, a smooth curve through three or more
    /// when `smoothed`. See `Mesh.loft(_:along:at:smoothed:scale:twist:capped:)`.
    public func drawLoft(_ sections: [Shape], along path: Curve3D, at stations: [Double]? = nil,
                         smoothed: Bool = true,
                         scale: (Double) -> Double = { _ in 1 },
                         twist: (Double) -> Double = { _ in 0 },
                         capped: Bool = true) {
        drawer.drawMesh(.loft(sections, along: path, at: stations, smoothed: smoothed,
                              scale: scale, twist: twist, capped: capped))
    }

    /// Draw a surface through several closed outlines laid along a 3D `path`.
    /// See `Mesh.loft(_:along:at:smoothed:scale:twist:capped:)`.
    public func drawLoft(_ outlines: [[Vector2]], along path: Curve3D, at stations: [Double]? = nil,
                         smoothed: Bool = true,
                         scale: (Double) -> Double = { _ in 1 },
                         twist: (Double) -> Double = { _ in 0 },
                         capped: Bool = true) {
        drawer.drawMesh(.loft(outlines, along: path, at: stations, smoothed: smoothed,
                              scale: scale, twist: twist, capped: capped))
    }

    /// Draw a ribbon between two lines in space, rung `i` joining `first[i]`
    /// to `second[i]`, one color a rung. See `Mesh.strip(between:and:colors:closed:)`.
    public func drawStrip(between first: [Vector3], and second: [Vector3],
                          colors: [Color] = [], closed: Bool = false) {
        drawer.drawMesh(.strip(between: first, and: second, colors: colors, closed: closed))
    }

    // MARK: Lines in 3D

    /// Draw a line between two points in the 3D scene, through the active camera.
    ///
    /// The line takes the current `stroke`, `strokeWeight`, `strokeCap`, and
    /// `strokeJoin`, exactly like a 2D line, and the weight is measured on the
    /// canvas by default, so it stays the same width near the camera and far from
    /// it (`strokeWeight(_:in:)` takes a weight in world units). Every point of it
    /// keeps its depth: a solid in front of the line hides it, and the line hides
    /// what lies behind it. The 3D `translate`/`rotate`/`scale` move it like any
    /// other 3D drawing.
    ///
    /// ```swift
    /// camera(Camera3D(eye: Vector3(3, 2, 4), target: .zero))
    /// stroke(.white)
    /// strokeWeight(2)
    /// drawLine(Vector3(-1, 0, 0), Vector3(1, 1, -1))
    /// ```
    ///
    /// `strokeDash`, `strokeProfile`, and `strokeBrush` shape it as they shape a
    /// 2D stroke, each worked out where the line is in space: a
    /// dash's ends and a brush's stamps stand at the depth of their own points
    /// of the line, and a profile reads how far along the line in space a point
    /// is. `strokeDash(_:in:)` takes the pattern in canvas points or in world
    /// units, and a brush follows the weight's unit. `strokeMedium` and a
    /// picture for a brush's tip are not carried, and say so once.
    ///
    /// Needs a camera set earlier in the frame, like `drawMesh`.
    public func drawLine(_ a: Vector3, _ b: Vector3) {
        drawer.drawPolyline3D([a, b], closed: false, canvas: canvasPoints)
    }
    /// `drawLine(_:_:)` with the two 3D points as scalar coordinates.
    public func drawLine(_ x1: Double, _ y1: Double, _ z1: Double,
                         _ x2: Double, _ y2: Double, _ z2: Double) {
        drawer.drawPolyline3D([Vector3(x1, y1, z1), Vector3(x2, y2, z2)], closed: false,
                              canvas: canvasPoints)
    }
    /// Draw a line through a run of points in the 3D scene, joined at every
    /// corner by the current `strokeJoin`; `closed` joins the last point back to
    /// the first. Otherwise exactly `drawLine(_:_:)`: the 2D stroke's look, a
    /// weight on the canvas, and a depth at every point.
    public func drawPolyline(_ points: [Vector3], closed: Bool = false) {
        drawer.drawPolyline3D(points, closed: closed, canvas: canvasPoints)
    }
    /// `drawPolyline(_:closed:)` with a color for each point in place of the
    /// stroke color, blended along each segment between its two ends. The count
    /// has to match the points; a list that does not is set aside, with a note,
    /// and the line takes the stroke color.
    public func drawPolyline(_ points: [Vector3], colors: [Color], closed: Bool = false) {
        drawer.drawPolyline3D(points, colors: colors, closed: closed, canvas: canvasPoints)
    }
    /// Draw the three axes from the model origin, `length` along each: x in red,
    /// y in green, z in blue, at the current `strokeWeight`. A bearing for a
    /// scene being built, and, under a 3D `translate` or `rotate`, a picture of
    /// where that transform has put things.
    public func drawAxes(length: Double = 1) {
        drawer.drawAxes(length: length, canvas: canvasPoints)
    }
    /// Draw a square grid on the ground, the plane y = 0, centered on the model
    /// origin: `size` across, cut into `divisions` cells along each side, in the
    /// current `stroke` and `strokeWeight`. Unlike `groundGrid(_:)`, which shows a
    /// reference plane in the live window only, this grid is part of the picture
    /// and exports with it. Rotate or translate it in 3D to stand it up as a wall.
    public func drawGrid(size: Double = 10, divisions: Int = 10) {
        drawer.drawGrid(size: size, divisions: divisions, canvas: canvasPoints)
    }

    /// The canvas size in points, the viewport a line in 3D is projected into.
    private var canvasPoints: SIMD2<Float> { SIMD2<Float>(Float(width), Float(height)) }

    /// Draw a Möbius strip centered at the model origin — a band with a half-twist.
    public func drawMobius(radius: Double = 0.5, width: Double = 0.3,
                           segments: Int = 140, sides: Int = 12) {
        drawer.drawMesh(.mobius(radius: radius, width: width, segments: segments, sides: sides))
    }

    /// Draw a Klein bottle (figure-8 immersion) centered at the model origin.
    public func drawKlein(scale: Double = 0.22, segments: Int = 100, sides: Int = 40) {
        drawer.drawMesh(.klein(scale: scale, segments: segments, sides: sides))
    }

    /// Draw a superellipsoid centered at the model origin: a sphere that morphs
    /// toward a box (`e → 0`) or octahedron (`e → 2`). `e1` shapes pole-to-pole, `e2`
    /// around the equator.
    public func drawSuperellipsoid(radius: Double = 0.5, e1: Double = 0.5, e2: Double = 0.5,
                                   segments: Int = 64, rings: Int = 32) {
        drawer.drawMesh(.superellipsoid(radius: radius, e1: e1, e2: e2, segments: segments, rings: rings))
    }

    /// Draw a 3D supershape (Gielis superformula) centered at the model origin —
    /// `m` sets the lobe count; `n1`/`n2`/`n3` shape the lobes. A parametric toy.
    public func drawSupershape(radius: Double = 0.5, m: Double = 7, n1: Double = 0.2,
                               n2: Double = 1.7, n3: Double = 1.7,
                               segments: Int = 120, rings: Int = 60) {
        drawer.drawMesh(.supershape(radius: radius, m: m, n1: n1, n2: n2, n3: n3,
                                    segments: segments, rings: rings))
    }

    /// Draw a closed 2D `outline` (x–y plane) extruded `depth` deep along z — a flat
    /// shape pushed into 3D. Pair with the `Profile` helpers (rectangle/ellipse/…).
    public func drawExtrude(_ outline: [Vector2], depth: Double = 0.5) {
        drawer.drawMesh(.extrude(outline, depth: depth))
    }

    /// Draw a 2D `Shape` (x–y plane) extruded `depth` deep along z, honoring holes.
    public func drawExtrude(_ shape: Shape, depth: Double = 0.5) {
        drawer.drawMesh(.extrude(shape, depth: depth))
    }

    /// Draw `string` as solid 3D type: the active outline font (`textFont`) set at
    /// `size` **world units** and extruded `depth` deep, standing upright and
    /// centered on the model origin. `textSize` does not apply, since it is
    /// measured in canvas points and this is measured in world units.
    ///
    /// The convenience form, built fresh each call. `Mesh.text(...)` builds the
    /// same solid once for a string that does not change, and `Mesh.textGlyphs`
    /// returns it a letter at a time.
    public func drawText3D(_ string: String, size: Double = 1, depth: Double = 0.25) {
        drawer.drawText3D(string, size: size, depth: depth)
    }

    /// Draw a surface of revolution by revolving a 2D `silhouette` (x = radius from
    /// the y-axis, y = height) around the y-axis — a vase/bowl from its side profile.
    public func drawLathe(_ silhouette: [Vector2], segments: Int = 48) {
        drawer.drawMesh(.lathe(silhouette, segments: segments))
    }

    // MARK: 3D — depth-aware compositing

    /// Place subsequent 2D drawing at the depth of `worldPoint` in the active 3D
    /// scene, so it occludes — and is occluded by — 3D geometry: a 2D mark behind a
    /// point in the cloud is hidden, in front of it is drawn over. Pair it with
    /// `project(_:)` to put the mark at the point's screen position too (or use
    /// `withBillboard(at:)`, which does both). A no-op without a camera (drawing
    /// returns to "over"); saved by `withState`, and reset each frame like the camera.
    public func depth(at worldPoint: Vector3) { drawer.depth(at: worldPoint) }

    /// Return subsequent 2D drawing to compositing *over* the 3D scene in draw order
    /// (the default), ignoring the depth buffer.
    public func noDepth() { drawer.noDepth() }

    /// Place subsequent 2D drawing at a normalized scene depth `t` (0 = nearest, 1 =
    /// farthest) — the companion to `depth(at:)` for a [`drawDepthScene`] depth-map
    /// scene that has no 3D camera. A mark at `t` is hidden where the scene is nearer
    /// and drawn over where it's farther. Saved by `withState`.
    public func depth(_ t: Double) { drawer.depth(t) }

    /// Draw a depth scene: `color` as the backdrop and `depth` (a gray map, white =
    /// nearest by default) written into the depth buffer, so 2D drawn afterward at a
    /// normalized `depth(_:)` is occluded by the scene — a sprite hidden behind the
    /// nearer subject in a depth feed. Fills the whole canvas by default. The depth
    /// map and color usually come from the same source (a depth model over a camera
    /// frame, an `RGBDFrame`'s depth and color). Set `whiteIsNear: false` if the map
    /// encodes far as white.
    public func drawDepthScene(color: Image, depth: Image, in rect: Rectangle? = nil,
                               whiteIsNear: Bool = true) {
        let surface = surfaceSize
        drawer.drawDepthScene(color: color, depth: depth,
                              in: rect ?? Rectangle(x: 0, y: 0, width: surface.x, height: surface.y),
                              whiteIsNear: whiteIsNear)
    }

    /// Draw a **metric** depth scene from an `RGBDFrame` (a LiDAR or depth-camera
    /// feed): `frame.color` is the backdrop and `frame.depth` (meters) is written
    /// into the depth buffer as true clip-space depth. Unlike the gray-map overload,
    /// this shares one *metric* space with the 3D camera — so a `drawPointCloud` or a
    /// 2D mark placed with `depth(at: Vector3)` at real world coordinates occludes,
    /// and is occluded by, the feed in meters.
    ///
    /// Set a matching camera first: `camera(.intrinsic(frame.intrinsics))` is
    /// the one that aligns with the feed — or this is a no-op (it needs the camera's
    /// near/far). The feed is **letterboxed** into the canvas by its own aspect (no
    /// stretch, whatever the `canvasSize`), and the metric camera letterboxes to
    /// match, so placed 3D geometry lands on the picture. Pass `in rect` only to
    /// move the backdrop; for aligned 3D placement keep the default (the full canvas).
    public func drawDepthScene(_ frame: RGBDFrame, in rect: Rectangle? = nil) {
        let surface = surfaceSize
        drawer.drawDepthScene(metricFrame: frame,
                              in: rect ?? Rectangle(x: 0, y: 0, width: surface.x, height: surface.y))
    }

    /// The meshes drawn as line work, with everything the surface hides taken
    /// out: the silhouette where a surface turns away, the creases where faces
    /// meet at more than `creaseAngle`, and the boundary where one ends.
    ///
    /// What comes back is ordinary 2D line work in canvas points, so it draws
    /// with `drawPolyline` and reaches a pen plotter, a laser, or a vector file
    /// the way any other path does. The active camera and the current 3D
    /// transform place it, the way they place `drawMesh`, and every mesh in one
    /// call occludes every other, which is why they go in together.
    ///
    /// ```swift
    /// camera(Camera3D(eye: Vector3(3, 2, 4), target: .zero))
    /// stroke(.black)
    /// noFill()
    /// for line in lineDrawing(of: .box(size: 2)).paths {
    ///     drawPolyline(line.points, closed: line.isClosed)
    /// }
    /// ```
    ///
    /// What comes back also holds `hidden`, the stretches something covers,
    /// for the draughtsman's dashed line. A `creaseAngle` of 0 keeps every edge,
    /// which is the wireframe rather than a drawing. `spacing` is how far apart, in canvas points, an edge is
    /// tested for whether it is hidden. It costs what it sounds like, and the
    /// ends of a visible stretch are pinned down to a fraction of a point
    /// whatever it is set to. See [`LineDrawing`](../3D/LineDrawing.md).
    public func lineDrawing(of meshes: [Mesh], creaseAngle: Double = .pi / 6,
                            spacing: Double = 2) -> LineDrawing {
        let surface = drawer.surfaceSize(canvas: Vector2(width, height))
        // The camera and the meshes as the renderer places them: the drawing is on
        // the canvas, so the point both are measured from drops out.
        guard let camera = drawer.camera3D, surface.x > 0, surface.y > 0 else {
            return LineDrawing(of: [], camera: Camera3D(eye: .zero, target: Vector3(0, 0, -1)),
                               size: Vector2(1, 1))
        }
        let measured = drawer.worldModel.measured(from: drawer.worldOrigin)
        let placed = measured == matrix_identity_double4x4 ? meshes : meshes.map { $0.baked(through: measured) }
        return LineDrawing(of: placed, camera: camera, size: surface,
                           creaseAngle: creaseAngle, spacing: spacing)
    }

    /// One mesh drawn as line work, with everything it hides of itself taken
    /// out. See ``lineDrawing(of:creaseAngle:spacing:)-([Mesh],_,_)``.
    public func lineDrawing(of mesh: Mesh, creaseAngle: Double = .pi / 6,
                            spacing: Double = 2) -> LineDrawing {
        lineDrawing(of: [mesh], creaseAngle: creaseAngle, spacing: spacing)
    }

    /// Where a point of the 3D scene falls on the canvas through the active camera
    /// (top-left origin, points), or `nil` if there's no camera or the point is
    /// behind it. The screen place to draw a 2D billboard for a 3D point. Inside a
    /// layer's block (`withTarget`) the answer is a place on the layer, through
    /// the camera the layer is drawn with.
    ///
    /// The point is in the coordinates 3D geometry is drawn in here, so inside a
    /// `withState` that moves or turns the scene it is the same point a mesh drawn
    /// there would put at those numbers. With nothing moved, those are the world's
    /// own. `cameraRay(through:)`, its inverse, always answers in the world's.
    ///
    /// A place is where the point falls, not a promise it is seen: it can be off
    /// the canvas, past `far`, or hidden by something. For a camera that is not the
    /// one in effect, ask the camera: `Camera3D.canvasPoint(of:in:)`.
    public func project(_ point: Vector3) -> Vector2? {
        drawer.project(point, viewport: drawer.surfaceSize(canvas: Vector2(width, height)))
    }

    /// The inverse of `project`: the world-space ray from the active camera
    /// through a canvas point, with its origin and a unit direction. The way
    /// from a click to the 3D thing under it: march it, intersect it with the
    /// scene's own geometry, meet it with a surface, or hand it to a physics
    /// query.
    ///
    /// ```swift
    /// if let ray = cameraRay(through: mouse) {
    ///     let hit = world.raycast(from: ray.origin, to: ray.origin + ray.direction * 100)
    ///     let onWall = wall.intersection(with: ray)       // a `Plane3`
    /// }
    /// ```
    ///
    /// A perspective camera's rays share its eye, and so do those of a camera
    /// built from a real lens (`Camera3D.intrinsic(_:)`, a phone's camera); an
    /// orthographic camera's are parallel, each starting on the eye's plane, or on
    /// the near plane when that stands behind the eye, so a ray reaches everything
    /// the camera draws. `nil` when there is no active camera or the canvas has no
    /// size yet. For a camera that is not the one in effect, ask the camera:
    /// `Camera3D.ray(through:in:)`.
    public func cameraRay(through canvasPoint: Vector2) -> Ray3? {
        // Inside a layer's block the point is a place on the layer (where a
        // window showing it reports its pointer), and the camera the layer's.
        drawer.cameraProjector(for: drawer.surfaceSize(canvas: Vector2(width, height)))?
            .ray(through: canvasPoint)
    }

    /// The point of `plane` under a canvas point, through the active camera:
    /// `cameraRay(through:)` met with the surface. The way a click becomes a
    /// place on a wall or a floor that a sketch can keep.
    ///
    /// ```swift
    /// override func mousePressed() {
    ///     if let spot = unproject(mouse, onto: wall) { pins.append(spot) }
    /// }
    /// ```
    ///
    /// `nil` when there is no camera, or the surface is not in front of the
    /// camera along that line.
    public func unproject(_ canvasPoint: Vector2, onto plane: Plane3) -> Vector3? {
        cameraRay(through: canvasPoint).flatMap(plane.intersection(with:))
    }

    /// Draw in a flat surface's own coordinates: inside `body`, x runs along
    /// the surface's `right`, y along its `up`, and z out of its front, in the
    /// units the surface stands in (meters, for a wall a phone found), with
    /// (0, 0, 0) at its `origin`. So a wall is somewhere to stand things: a
    /// box drawn at `(0.5, 0.2, 0)` sits half a meter along it and twenty
    /// centimeters up.
    ///
    /// ```swift
    /// withPlane(wall) {
    ///     translate(0.5, 0.2, 0.05)       // on the wall, 5 cm out of it
    ///     drawBox(size: 0.1)
    /// }
    /// ```
    ///
    /// It is the 3D transform `plane.matrix`, scoped the way `withState` scopes
    /// one, so everything 3D follows it (meshes, lines between `Vector3`
    /// points, solid type) and a 2D call still draws on the canvas. To put a
    /// flat composition on the surface, draw it into a layer and lay the
    /// layer's image on four of the surface's points with
    /// `drawImage(_:topLeft:topRight:bottomRight:bottomLeft:)`.
    public func withPlane(_ plane: Plane3, _ body: () -> Void) {
        withState {
            transform(plane.matrix)
            body()
        }
    }

    /// Paint the meshes drawn in `body` with a picture as a camera saw it:
    /// every point of a mesh shows the pixel `camera` had of that point, the
    /// picture filling the camera's whole view. Drawn over the same picture
    /// through the same camera, a painted mesh left where it is changes
    /// nothing on the canvas. Moved, it carries its pixels along.
    ///
    /// **A mesh takes its pixels where it stands when the block opens.** A
    /// transform made before the block places the mesh. A transform made
    /// inside it moves the mesh afterwards and leaves what it is painted with
    /// alone, which is how a piece of a wall lifts off still showing the wall:
    ///
    /// ```swift
    /// withPlane(wall) {
    ///     translate(tile.x, tile.y, 0)            // where the tile is on the wall
    ///     painted(with: picture, from: lens) {
    ///         translate(0, 0, 0.1)                // ten centimeters out, pixels and all
    ///         drawBox(width: 0.2, height: 0.2, depth: 0.01)
    ///     }
    /// }
    /// ```
    ///
    /// The place in the picture is worked out for each pixel, so a mesh of a
    /// few large triangles seen at a slant is exact. A part of a mesh the
    /// camera did not see (outside its view, or behind it) has no pixel and is
    /// not drawn. The current `fill` tints the paint, and white leaves it as
    /// the picture has it. A painted mesh is unlit, since the picture already
    /// holds the light of the place it was taken in, and it stands outside the
    /// sketch's lighting altogether: it casts no shadow and shows in no
    /// reflection. It still writes depth, so it hides what is behind it.
    ///
    /// `camera` is the one that took `image`, as a `Camera3D` whose view the
    /// whole image fills (for a phone's camera, `OllinPhone` has the form that
    /// takes a `PhoneCamera`). Instanced meshes, mesh fields, and marched
    /// fields inside the block draw as they always do.
    public func painted(with image: Image, from camera: Camera3D, _ body: () -> Void) {
        drawer.painted(with: image, from: camera, body)
    }

    /// Paint the meshes drawn in `body` with an image laid by each mesh's own
    /// texture coordinates, as flat color: a mask on a face, a label on a
    /// bottle, a drawing that follows a surface as the surface bends.
    ///
    /// ```swift
    /// withTarget(paint) { drawTheStripes() }          // a layer, clear where nothing is drawn
    /// painted(with: paint.image) {
    ///     drawMesh(face.mesh())                       // the stripes follow the skin
    /// }
    /// ```
    ///
    /// Where the image is clear nothing is drawn, not even depth, so a layer
    /// with a few marks on it puts only the marks on the mesh and whatever was
    /// on the canvas shows between them. The current `fill` tints the paint
    /// (white leaves it as the image has it, and the fill's alpha thins it),
    /// and the blend mode applies, so paint laid with `.multiply` darkens what
    /// is under it the way a stain does. Like a mesh painted from a camera, it
    /// is unlit and stands outside the sketch's lighting: no shadow, no place
    /// in a reflection. It writes depth where it draws.
    ///
    /// A coordinate is a place in the image from its top left, `(0, 0)` to
    /// `(1, 1)`, the same reading `textured(_:)` gives it, and a part of a
    /// mesh whose coordinates leave that square is not drawn. A mesh with no
    /// texture coordinates is not drawn, with a note. Over a real thing in a
    /// camera's picture, draw the same mesh inside `occluding { }` first: the
    /// paint on a far side then stays hidden behind the near side even where
    /// the near side's paint is clear.
    public func painted(with image: Image, _ body: () -> Void) {
        drawer.painted(with: image, body)
    }

    /// Draw the meshes in `body` as depth alone: each hides whatever is drawn
    /// behind it afterwards and puts no color of its own on the canvas. This
    /// is for the real things in a camera's picture. Stand a mesh where a
    /// table or a wall is, draw it inside this block before the rest, and a
    /// drawn thing that goes behind the real one disappears behind it, the
    /// picture of the real one showing through untouched.
    ///
    /// ```swift
    /// drawPhonePicture(view)
    /// camera(view)
    /// occluding { drawMesh(device.planes.mesh) }      // the room's own surfaces
    /// drawSphere(radius: 0.2)                         // hidden where a wall is nearer
    /// ```
    ///
    /// Order matters, as it does for anything that hides: what was drawn
    /// before the block is already on the canvas and stays. Like a painted
    /// mesh, one drawn here stands outside the sketch's lighting: no shadow
    /// cast, no place in a reflection.
    public func occluding(_ body: () -> Void) {
        drawer.occluding(body)
    }

    /// Lay an image on four points of space: its corners go to the four, and
    /// the rest of it lands where a flat sheet through them would carry it,
    /// exactly, however the sheet is turned to the camera. The points go
    /// through the 3D transform, so inside `withPlane(_:)` they are places on
    /// the surface. A layer's image goes on a wall this way, and a new picture
    /// onto a poster whose corners were pinned:
    ///
    /// ```swift
    /// withTarget(layer) { drawTheNewPoster() }
    /// drawImage(layer.image, topLeft: pins[0], topRight: pins[1],
    ///           bottomRight: pins[2], bottomLeft: pins[3])
    /// ```
    ///
    /// The four are taken in order around the sheet and should lie on one flat
    /// surface, since two triangles carry it. The image is unlit and outside
    /// the sketch's lighting, tinted by `tint(_:)` like any image, hidden by
    /// what is nearer, and it hides what is behind it where it is not clear.
    /// It needs a camera, and draws nothing in a vector export.
    public func drawImage(_ image: Image, topLeft: Vector3, topRight: Vector3,
                          bottomRight: Vector3, bottomLeft: Vector3) {
        drawer.drawImage(image, topLeft: topLeft, topRight: topRight,
                         bottomRight: bottomRight, bottomLeft: bottomLeft)
    }

    /// Draw `string` anchored to a world point: the point is projected through
    /// the active camera and the text drawn at its canvas position, styled for
    /// this one call (see `drawText(_:_:_:size:color:align:_:)`). The one-line
    /// label for a thing in the scene; drawn over the 3D picture, and skipped
    /// when the point is behind the camera.
    ///
    /// ```swift
    /// drawText("sun", at: Vector3(0, 2.2, 0), size: 26, color: .white, align: .center)
    /// ```
    public func drawText(_ string: String, at position: Vector3,
                         size: Double? = nil, color: Color? = nil,
                         align horizontal: HorizontalTextAlign? = nil, _ vertical: VerticalTextAlign? = nil) {
        guard let screen = project(position) else { return }
        drawText(string, screen.x, screen.y,
                 size: size, color: color, align: horizontal, vertical)
    }

    /// Draw a 2D billboard anchored to a world point: the origin is moved to the
    /// point's projected canvas position and the depth set to its depth, so 2D drawn
    /// inside `body` (in local coordinates around the origin) lands at the point and
    /// composites with correct occlusion against the 3D scene. Skipped if the point
    /// is behind the camera. Sugar over `project` + `translate` + `depth(at:)`,
    /// scoped by `withState`.
    public func withBillboard(at worldPoint: Vector3, _ body: () -> Void) {
        guard let screen = project(worldPoint) else { return }
        withState {
            depth(at: worldPoint)
            translate(screen)
            body()
        }
    }

    /// Declare that the meshes drawn inside the block move together as one thing,
    /// so `temporalAntialiasing()` follows them exactly while they move and
    /// `motionBlur()` streaks them along their own path. Both read per-pixel
    /// motion; camera motion is already followed per pixel, but a mesh that
    /// moves in *world* space (a spun `rotate`, a physics body, an animated
    /// scene) leaves no trail of where it was, so under temporal AA its moving
    /// edges fall back to a conservative blend, and under motion blur it takes
    /// only the camera's streak. Inside the block, Ollin remembers each draw's
    /// placement from frame to frame under the call site's identity and hands
    /// the renderer its exact screen motion. Two same-line blocks (a loop) keep
    /// separate identities by occurrence order; use the named form to pin
    /// identity explicitly when call order varies. The block saves and
    /// restores the drawing state the way `withState` does, so a `translate`
    /// inside it places that mover alone. Purely additive otherwise: with both
    /// features off (or for a still mesh) nothing changes, and wireframes,
    /// point clouds, and raymarched fields keep the default handling.
    public func withMotion(file: String = #fileID, line: Int = #line,
                           _ body: () -> Void) {
        drawer.withMotion(source: "\(file):\(line)") { withState(body) }
    }

    /// The named form of `withMotion(_:)`: the block's cross-frame identity is
    /// `name` (plus occurrence order among same-name blocks in one frame), so a
    /// mover keeps its history even when the code path that draws it moves.
    /// Its drawing state is saved and restored like the unnamed form's.
    public func withMotion(_ name: String, _ body: () -> Void) {
        drawer.withMotion(source: "named:\(name)") { withState(body) }
    }

    /// Run a compute `kernel` that writes `texture` — one thread per texel, over a
    /// 2-D grid. The write texture binds at **texture index 0**; the kernel takes
    /// `texture2d<float, access::write> [[texture(0)]]` and a `uint2 gid
    /// [[thread_position_in_grid]]`. Standard constants are at buffer index 10
    /// (`u.time`/…) and any `params` at buffer index 11. Use this to **seed** a
    /// simulation's initial state on the first frame, or for a generative image
    /// kernel that writes from `gid` alone.
    public func compute(_ kernel: ComputeKernel, writing texture: ComputeTexture,
                        params: ComputeParams = ComputeParams()) {
        drawer.recordDispatch(RecordedDispatch(
            kernel: kernel, gridWidth: texture.width, gridHeight: texture.height,
            textures: [texture], params: params.bytes))
    }

    /// Run a compute `kernel` reading `reading` (texture index 0) and writing
    /// `writing` (texture index 1) — the texture ping-pong form. The kernel takes
    /// `texture2d<float, access::read> [[texture(0)]]`, `texture2d<float,
    /// access::write> [[texture(1)]]`, and a `uint2 gid`. The grid covers `writing`.
    /// For a self-evolving field the render path also reads each frame, drive it
    /// through a `PingPongTexture` (or the `Simulation` convenience) so a step never
    /// reads a texture it's mid-write into.
    public func compute(_ kernel: ComputeKernel, reading: ComputeTexture,
                        writing: ComputeTexture, params: ComputeParams = ComputeParams()) {
        drawer.recordDispatch(RecordedDispatch(
            kernel: kernel, gridWidth: writing.width, gridHeight: writing.height,
            textures: [reading, writing], params: params.bytes))
    }

    /// Step a `Simulation` one frame: records its `substeps` kernel dispatches and
    /// swaps its ping-pong textures so `current`/`image` end on the freshly written
    /// field. `custom` passes up to four live floats the step reads as `custom.x…w`.
    public func stepSimulation(_ simulation: Simulation, custom: SIMD4<Float> = .zero) {
        simulation.recordUpdate(into: drawer, custom: custom)
    }

    /// Run a compute `kernel` that writes a 3D `texture`, one thread per sample
    /// over its whole grid. The write texture binds at **texture index 0**; the
    /// kernel takes `texture3d<float, access::write> [[texture(0)]]` and a
    /// `uint3 gid [[thread_position_in_grid]]`. Standard constants are at buffer
    /// index 10 (`u.time`/…) and any `params` at buffer index 11. The grid a
    /// `drawVolume` draws as a cloud is filled this way, every frame if it moves.
    ///
    /// ```swift
    /// kernel void cloud(texture3d<float, access::write> out [[texture(0)]],
    ///                   constant OllinComputeUniforms &u [[buffer(10)]],
    ///                   uint3 gid [[thread_position_in_grid]]) {
    ///     float3 p = float3(gid) / float3(out.get_width() - 1, out.get_height() - 1, out.get_depth() - 1);
    ///     out.write(float4(fbm(p * 4.0 + u.time * 0.1)), gid);
    /// }
    /// ```
    public func compute(_ kernel: ComputeKernel, writing texture: ComputeTexture3D,
                        params: ComputeParams = ComputeParams()) {
        texture.noteWrite()
        drawer.recordDispatch(RecordedDispatch(
            kernel: kernel, gridWidth: texture.width, gridHeight: texture.height,
            gridDepth: texture.depth, textures: [texture], params: params.bytes))
    }

    /// Run a compute `kernel` reading the 3D `reading` (texture index 0) and
    /// writing `writing` (texture index 1), the 3D ping-pong form: the kernel takes
    /// `texture3d<float, access::read> [[texture(0)]]`, `texture3d<float,
    /// access::write> [[texture(1)]]`, and a `uint3 gid`. The grid covers
    /// `writing`. For a field that evolves from its own last state, drive it
    /// through a `PingPongTexture3D` so a step never reads a grid it is mid-write
    /// into.
    public func compute(_ kernel: ComputeKernel, reading: ComputeTexture3D,
                        writing: ComputeTexture3D, params: ComputeParams = ComputeParams()) {
        writing.noteWrite()
        drawer.recordDispatch(RecordedDispatch(
            kernel: kernel, gridWidth: writing.width, gridHeight: writing.height,
            gridDepth: writing.depth, textures: [reading, writing], params: params.bytes))
    }

    // MARK: Keyboard queries

    /// Whether `character` is currently held down — for continuous response while
    /// a key is held (`if isKeyDown("w") { … }` in `draw()`), where the one-shot
    /// `keyPressed()` hook won't do. Case-sensitive: `isKeyDown("w")` and
    /// `isKeyDown("W")` differ by the Shift state at the time of the press.
    public func isKeyDown(_ character: Character) -> Bool {
        pressedKeys.contains(.character(character))
    }

    /// Whether the named `code` (an arrow, `.return`, …) is currently held down.
    /// The space bar is a character, so poll it with `isKeyDown(" ")`.
    public func isKeyDown(_ code: KeyCode) -> Bool {
        pressedKeys.contains(.code(code))
    }

    /// The held movement keys as one direction: WASD and the arrows, each axis
    /// in `-1...1`, in canvas orientation (up is `(0, -1)`, right `(1, 0)`).
    /// The eight-line key check every driving sketch writes, as a read:
    ///
    /// ```swift
    /// position += moveAxis * speed * deltaTime
    /// ```
    ///
    /// Opposite keys held together cancel to `0`. A 3D sketch reads the same
    /// value and maps y onto its own forward (canvas up meaning "ahead" is the
    /// usual choice, so `-moveAxis.y` is the throttle).
    public var moveAxis: Vector2 {
        var x = 0.0
        var y = 0.0
        if isKeyDown("a") || isKeyDown(.leftArrow) { x -= 1 }
        if isKeyDown("d") || isKeyDown(.rightArrow) { x += 1 }
        if isKeyDown("w") || isKeyDown(.upArrow) { y -= 1 }
        if isKeyDown("s") || isKeyDown(.downArrow) { y += 1 }
        return Vector2(x, y)
    }

    // MARK: - Internals

    /// The state machine + per-frame geometry recorder the bare API forwards to.
    var drawer = Drawer()

    /// Remember which line of the sketch is drawing, so a host can find the
    /// shape under a pointer and the numbers that placed it (see `SourcePick`).
    /// Every shape-drawing method calls this with its own `#line`/`#column`.
    /// Costs one branch while nobody is editing.
    @inline(__always)
    func markSite(_ file: StaticString, _ line: Int, _ column: Int, _ move: SourceMove) {
        guard drawer.recordsSourceSites else { return }
        drawer.currentSourceSite = SourceSite(file: file, line: line, column: column, move: move)
    }

    /// The draw call has returned; later shapes belong to later lines.
    @inline(__always)
    func clearSite() {
        if drawer.currentSourceSite != nil { drawer.currentSourceSite = nil }
    }

    /// Registered lifecycle extensions (the `extend(...)` seam), and whether
    /// their one-time `setup` has run yet (lazily, on the first `performDraw`).
    private var extensions: [SketchExtension] = []
    private var extensionsDidSetup = false

    /// The live recorder, once `startRecording()` (or an attached
    /// `SessionRecorder`) has claimed the slot. Held by name, not just in
    /// `extensions`, so the runner can carry a running recording across a
    /// live-reload swap, and readable so a host can reach the typed recorder
    /// (`stopAndWait()` on the way out) behind the bare calls.
    public internal(set) var sessionRecorder: SessionRecorder?

    /// The `@Eased` / `@Smoothed` properties on this sketch, discovered once via
    /// reflection (the stored set is fixed at compile time) and advanced each frame.
    private var advancingValues: [FrameAdvancing]?

    /// The 2D pan-and-zoom view `viewControl()` drives (see View2D.swift).
    var view2D = View2D()

    /// Backing generator for `random()` / `randomSeed(_:)` (see Random.swift).
    /// Seeded from `variation` at init, so unseeded sketches vary per run but
    /// every run is recoverable by its number.
    var rng: SplitMix64

    /// The noise fields behind `noise()`, `simplexNoise()`, `worley()` and the
    /// rest of the family, as one value: what `noiseSeed(_:)` seeds, and what a
    /// sketch hands to another thread to read the same field there (see
    /// `NoiseFields`). Seeded from `variation` at init like `random()`.
    public internal(set) var noiseFields: NoiseFields

    /// The seeds last applied through `randomSeed(_:)` / `noiseSeed(_:)` (both
    /// via `seed(_:)`), recorded so exports can embed the reproduction recipe
    /// (see ExportMetadata.swift). Start at `variation`, which seeds both
    /// generators at init.
    var recordedRandomSeed: Int?
    var recordedNoiseSeed: Int?

    /// Set by the runner, which decides again whether the frame loop runs when
    /// `loop()` or `noLoop()` is called. The sketch's stillness is one reason
    /// among several the loop can be held for (`LoopHold`).
    var loopStateDidChange: ((Bool) -> Void)?

    /// Whatever is showing this sketch, for the few things a sketch asks of
    /// it: one frame while it holds still, the pointer over its canvas, a file
    /// chosen through the open panel. Set by the live runner; nil in an export
    /// or a test without a window, where each of those asks does nothing.
    weak var host: SketchHost?

    /// The pointer this sketch asked for over its canvas (`pointerShape(_:)`,
    /// `hidePointer()`), kept here so the runner can put it back on a view
    /// that mounts later or after a reload.
    var requestedPointer: PointerShape = .arrow
    var hidesPointerOverCanvas = false

    /// The frame grab `copyFrame()` arms, made on its first call.
    var frameCopier: FrameCopier?

    /// Record-and-replay plumbing (see `Take`): at most one of the two is
    /// attached. The recorder writes this run down as it plays; the player
    /// drives this run from a recorded one, overriding the clock and gating
    /// live input off. Both are wired by the runner or `Take.install(on:)`;
    /// a sketch never touches them.
    var takeRecorder: TakeRecorder?
    var takePlayer: TakePlayer?

    /// The automation driving this sketch's parameters, when one is attached (see
    /// `Automation`). It sets the automated parameters at the top of each frame; a
    /// sketch reaches it through the `automation` property.
    var automationPlayer: AutomationPlayer?

    /// The cues this sketch carries: named sets of parameter values, saved
    /// with `saveCue(_:)` and called back with `cue(_:over:)` (see `Cue`). A
    /// host installs the sheet it read from `Sketch.cues.json` here before
    /// `setup()` runs, and is told through `cuesChanged` when the sketch
    /// saves or deletes one, so the file follows.
    public var cueSheet = CueSheet() {
        didSet { if cueSheet != oldValue { cuesChanged?() } }
    }
    /// The name of the cue called last, or nil before any was.
    public internal(set) var currentCue: String?
    /// The cue on its way in, while one fades.
    var cueTransition: CueTransition?
    /// Called after the sheet changes, for a host that keeps it in a file.
    package var cuesChanged: (() -> Void)?
    /// Called after `resetParameters(named:)` puts parameters back, with the
    /// names it reset, for a host that keeps the tuned values across reloads.
    package var parametersReset: (([String]) -> Void)?

    /// Keys currently held down, so `isKeyDown(_:)` can answer and `keyIsPressed`
    /// tracks whether any key is down. The view inserts on press and removes on
    /// release (see `handleKey`).
    private var pressedKeys: Set<KeyToken> = []

    /// The seed this run's randomness grew from: the sketch's place in its
    /// variation space. Rolled fresh each run (a friendly five-digit number)
    /// and applied to both `random()` and `noise()` at init, so an unseeded
    /// sketch still varies run to run, yet any run can be brought back by its
    /// number: the exports embed it in their recipe, the host inspectors show
    /// it with previous/next/random controls, and `--seed N` re-renders it.
    /// `seed(n)` sets it; a sketch that calls `seed(42)` in `setup()` pins
    /// itself to that one variation.
    public internal(set) var variation: Int

    /// `required` so `Self()` works in the static `main()` entry point (see
    /// `Sketch.main()`), letting a sketch file be `@main` with no boilerplate.
    public required init() {
        // One entropy roll seeds everything, so the run reproduces from a
        // single number. Kept to five digits for easy reading and retyping;
        // SplitMix64's finalizer decorrelates even adjacent seeds.
        let roll = Int.random(in: 1 ... 99_999)
        variation = roll
        rng = SplitMix64(seed: UInt64(bitPattern: Int64(roll)))
        noiseFields = NoiseFields(seed: roll)
        recordedRandomSeed = roll
        recordedNoiseSeed = roll
    }

    private func setLooping(_ value: Bool) {
        guard isLooping != value else { return }
        isLooping = value
        loopStateDidChange?(value)
    }

    // MARK: Bare drawing API (forwards to the Drawer)

    public func background(_ color: Color) { drawer.background(color) }
    public func fill(_ color: Color) { drawer.fill(color) }
    /// Fill with a gradient instead of a flat color: linear, radial, or
    /// along-path (see `Gradient`). Every shape takes it — the analytic SDF
    /// shapes evaluate it per pixel; the tessellated paths (`drawPolygon`,
    /// `drawShape`, curves) shade it across their vertices.
    public func fill(_ gradient: Gradient) { drawer.fill(gradient) }
    /// Fill with a shader: its `shade(uv, info)` runs at every pixel a shape
    /// covers, `uv` 0...1 across the shape's own bounding box, with the pixel's
    /// canvas position, its signed distance to the edge, and (on a stroke) its
    /// fraction along the path in `info`. Coverage is applied after, so the edge
    /// is as sharp as a flat fill's. A mesh takes the shader as its surface
    /// texture, read at its uvs. See `Shader`.
    public func fill(_ shader: Shader) { drawer.fill(shader) }
    /// Fill with a `Paint`: a flat color, a gradient, or a shader carried as one value.
    public func fill(_ paint: Paint) { drawer.fill(paint) }
    public func noFill() { drawer.noFill() }
    public func stroke(_ color: Color) { drawer.stroke(color) }
    /// Stroke with a gradient (see `Gradient`). An `.alongPath` gradient runs
    /// start-to-end along lines, curves, and stroked paths, and sweeps around
    /// region shapes' outlines.
    public func stroke(_ gradient: Gradient) { drawer.stroke(gradient) }
    /// Stroke with a shader (see `fill(_ shader:)`): `info.along` runs 0...1 along
    /// the stroke and `info.distance` across it, zero on the outline.
    public func stroke(_ shader: Shader) { drawer.stroke(shader) }
    /// Stroke with a `Paint`: a flat color, a gradient, or a shader carried as one value.
    public func stroke(_ paint: Paint) { drawer.stroke(paint) }
    public func noStroke() { drawer.noStroke() }
    /// Set the stroke's width. A 2D stroke reads it in the drawing's own units,
    /// which `scale` widens. A line drawn with 3D points reads it in `units`:
    /// canvas points by default, the same width near the camera and far from it,
    /// or `.world`, the scene's own units, so the line thins as it recedes. The
    /// unit is stated with the width every time, so a later `strokeWeight(2)` is
    /// back in canvas points. See `StrokeUnits`.
    public func strokeWeight(_ weight: Double, in units: StrokeUnits = .screen) {
        drawer.strokeWeight(weight, in: units)
    }
    /// Draw region shapes as a constant-width band along their outline instead of
    /// a solid interior (the `fill` color paints the band; an active `stroke`
    /// borders both edges). `width` is the band thickness, centered on the edge.
    /// Call `solid()` to return to filled shapes. Points, lines, and rings ignore it.
    public func hollow(_ width: Double) { drawer.hollow(width) }
    /// Return to solid fills (the default), undoing `hollow(_:)`.
    public func solid() { drawer.solid() }
    /// Set how following shapes combine with the canvas: `.normal` (default, lay
    /// over) or a combining mode like `.add` (sum colors as light, so overlapping
    /// marks brighten — best on a dark background), `.screen`, `.multiply`,
    /// `.subtract`, `.lightest`, or `.darkest`. Applies to every primitive — SDF
    /// shapes, tessellated paths, images, and text — and, like other state, is
    /// saved and restored by `withState { }`. See `BlendMode`.
    public func blendMode(_ mode: BlendMode) { drawer.blendMode(mode) }
    /// Set where a shape's stroke sits on its outline: `.center` (default, half
    /// inside / half outside), `.inside`, or `.outside`. Inside keeps the shape's
    /// footprint fixed; outside grows it by the stroke weight. Applies to the
    /// analytic SDF shapes; lines, point markers, and the tessellated paths
    /// (`drawPolyline`/`drawPolygon`/`drawShape`) stay centered. See `StrokeAlign`.
    public func strokeAlign(_ align: StrokeAlign) { drawer.strokeAlign(align) }
    /// Set how a stroked path turns its corners: `.miter` (default, a sharp point
    /// that bevels off past the miter limit), `.bevel` (always flat), or `.round`
    /// (arced). Applies to the stroked paths with interior corners — `drawPolyline`,
    /// the `drawPolygon` outline, `drawShape` contours, and the flattened
    /// `drawBezier`. The analytic SDF shapes draw their own outlines, so they have
    /// no joins to style. See `StrokeJoin`.
    public func strokeJoin(_ join: StrokeJoin) { drawer.strokeJoin(join) }
    /// Set how the open ends of a stroked path finish: `.butt` (default, flat at
    /// the endpoint), `.round` (a half-disk tip), or `.square` (a flat extension
    /// half the weight past the end). Applies to the open stroked paths —
    /// `drawLine`, `drawBezier`, `drawPolyline`, and open `drawShape` contours;
    /// closed outlines have no ends to cap. See `StrokeCap`.
    public func strokeCap(_ cap: StrokeCap) { drawer.strokeCap(cap) }
    /// Set how the stroke width varies along a path: `.uniform` (default, one
    /// width the whole way), `.taper(start:end:)` (thin at the ends, full in the
    /// middle), `.ramp(from:to:)` (a straight wedge), `.nib(angle:)` (a flat
    /// calligraphy pen, thick across its edge and thin along it), or `.values(_:)`.
    /// The profile multiplies `strokeWeight` rather than replacing it. Applies to
    /// the stroked paths (`drawLine`, `drawBezier`, `drawPolyline`, `drawCurve`,
    /// and `drawShape` / `drawPolygon` outlines); the analytic shapes keep their
    /// constant width. See `StrokeProfile`.
    public func strokeProfile(_ profile: StrokeProfile) { drawer.strokeProfile(profile) }
    /// Set the stroke's width profile from a closure over the path fraction
    /// (`0` at the start of the path, `1` at its end), returning the fraction of
    /// `strokeWeight` to draw there: `strokeProfile { t in sin(t * .pi) }`.
    ///
    /// The closure runs where the stroke is expanded rather than on the sketch, so
    /// it can't reach `time` or a `@Param` directly. Copy what it needs into a
    /// local first (`let clock = time`) and capture that. The named profiles take
    /// their animation as an argument instead, so `.nib(angle: time)` is fine.
    public func strokeProfile(_ multiplier: @escaping @Sendable (_ t: Double) -> Double) {
        drawer.strokeProfile(StrokeProfile(multiplier))
    }
    /// Return to a constant-width stroke (the default), undoing `strokeProfile(_:)`.
    public func noStrokeProfile() { drawer.noStrokeProfile() }
    /// Repeat a shape along the path instead of expanding it into a continuous
    /// ribbon: `strokeBrush(.spray())` sprays round stamps either side of the
    /// line, `strokeBrush(.chisel())` lays down squares that turn with it.
    ///
    /// The stamp takes its size from `strokeWeight` and its color from `stroke`,
    /// so a brush changes a stroke's texture, not its weight or its color, and an
    /// ambient `strokeProfile` still shapes the size along the path. Applies to
    /// the stroked paths (`drawLine`, `drawBezier`, `drawPolyline`, `drawCurve`,
    /// `drawMark`, and `drawShape` / `drawPolygon` outlines); the analytic shapes
    /// keep their continuous outline. See `Brush`.
    public func strokeBrush(_ brush: Brush) { drawer.strokeBrush(brush) }
    /// Return to a continuous stroke (the default), undoing `strokeBrush(_:)`.
    public func noStrokeBrush() { drawer.noStrokeBrush() }
    /// Shade every stroke in a material: `strokeMedium(.pencil)` draws in graphite
    /// whose paper tooth breaks a light line into speckles, `.charcoal` and
    /// `.pastel` are the same dry renderer at coarser settings, `.bristles` streaks
    /// two pigments along the path, `.dryBrush` runs dry on the paper's grain,
    /// `.wet` drags the paint under it, and `.oil` lights its own relief.
    ///
    /// The stroke's color is the pigment and its alpha the density, so a mark
    /// recorded with an opacity response thins the pigment where the hand did. A
    /// medium mark lays one coat where it crosses itself. Applies to the stroked
    /// paths (`drawLine`, `drawBezier`, `drawPolyline`, `drawCurve`, `drawMark`,
    /// and `drawShape` / `drawPolygon` outlines) and to the circle, ellipse, rect,
    /// triangle, ngon, star, trapezoid, and parallelogram outlines, which hand
    /// their outline to the ribbon while a medium is on. A vector export writes
    /// the flat ribbon. See `StrokeMedium`.
    public func strokeMedium(_ medium: StrokeMedium) { drawer.strokeMedium(medium) }
    /// Return to a plain ribbon (the default), undoing `strokeMedium(_:)`.
    public func noStrokeMedium() { drawer.noStrokeMedium() }
    /// Fill every shape as what it is made of: `fillMedium(.impasto)` lays thick
    /// paint that rises along the outline and is lit as a surface, `.knife` spreads
    /// it in flat passes, `.wash` glazes what is under it and `.gouache` covers it,
    /// `.chrome` reflects, `.glass` and `.facetedGlass` refract what is drawn
    /// under them, and `.rock`, `.marble`, and `.sand` are stone and grain.
    ///
    /// The fill's color is the pigment (the tint, for the metal and the glasses)
    /// and its alpha the opacity. Applies to `drawShape`, `drawPolygon`, and the
    /// circle, ellipse, rect, triangle, ngon, star, trapezoid, and parallelogram,
    /// which hand their outline to the fill path while a medium is on. A vector
    /// export writes the fill flat. See `FillMedium`.
    public func fillMedium(_ medium: FillMedium) { drawer.fillMedium(medium) }
    /// Return to a flat fill (the default), undoing `fillMedium(_:)`.
    public func noFillMedium() { drawer.noFillMedium() }
    /// Cut every stroke into dashes: `strokeDash([12, 8])` lays 12-point dashes
    /// with 8-point gaps along the path, and `strokeDash(.dots(spacing: 10))`
    /// under `strokeCap(.round)` lays dots. The lengths are in the path's own
    /// units, so `scale` scales them with the weight, and an odd count repeats
    /// itself. `phase` slides the pattern along the path; a positive phase
    /// carries the dashes forward, so `strokeDash([12, 8], phase: time * 60)`
    /// marches them.
    ///
    /// Each dash takes `strokeCap` at its ends and keeps `strokeJoin` at a
    /// corner inside it, while a profile, a brush, and an along-path gradient
    /// read their place on the whole path. Applies to the stroked paths
    /// (`drawLine`, `drawBezier`, `drawPolyline`, `drawCurve`, `drawArc`, and
    /// the `drawShape` / `drawPolygon` outlines) and, while a dash is on, to
    /// `drawCircle`, `drawEllipse`, `drawRect`, `drawTriangle`, `drawNgon`, and
    /// `drawStar`, whose outlines then go the same way; the rest of the analytic
    /// shapes keep a continuous outline. See `StrokeDash`.
    ///
    /// A line drawn with 3D points reads the lengths in `units`: canvas points
    /// along the line as the camera shows it by default, so the dashes are the
    /// same length near and far, or `.world`, the scene's own units along the
    /// line in space, so each dash stays on its stretch of the line while the
    /// camera moves and shortens as it recedes. The unit is stated with the
    /// pattern every time, so a later `strokeDash([12, 8])` is back in canvas
    /// points. A 2D stroke reads the lengths in the drawing's own units
    /// whichever is named.
    public func strokeDash(_ dash: StrokeDash, in units: StrokeUnits = .screen) {
        drawer.strokeDash(dash, in: units)
    }
    /// The same, from the dash and gap lengths: `strokeDash([12, 8])`, or
    /// `strokeDash([0.2, 0.1], in: .world)` for a line in space.
    public func strokeDash(_ lengths: [Double], phase: Double = 0, in units: StrokeUnits = .screen) {
        drawer.strokeDash(StrokeDash(lengths, phase: phase), in: units)
    }
    /// Return to a whole stroke (the default), undoing `strokeDash(_:)`.
    public func noStrokeDash() { drawer.noStrokeDash() }
    public func pointSize(_ size: Double) { drawer.pointSize(size) }
    public func pointMarker(_ marker: PointMarker) { drawer.pointMarker(marker) }
    public func drawPoint(_ x: Double, _ y: Double,
                          file: StaticString = #fileID, line: Int = #line, column: Int = #column) {
        markSite(file, line, column, .xy); defer { clearSite() }
        drawer.drawPoint(x, y)
    }
    public func drawPoint(_ x: Double, _ y: Double, _ size: Double,
                          file: StaticString = #fileID, line: Int = #line, column: Int = #column) {
        markSite(file, line, column, .xy(radius: 2)); defer { clearSite() }
        drawer.drawPoint(x, y, size)
    }
    public func drawPoint(at p: Vector2,
                          file: StaticString = #fileID, line: Int = #line, column: Int = #column) {
        markSite(file, line, column, .point); defer { clearSite() }
        drawer.drawPoint(p.x, p.y)
    }
    public func drawPoint(at p: Vector2, size: Double,
                          file: StaticString = #fileID, line: Int = #line, column: Int = #column) {
        markSite(file, line, column, .point(radius: 1)); defer { clearSite() }
        drawer.drawPoint(p.x, p.y, size)
    }
    public func drawCircle(_ x: Double, _ y: Double, _ radius: Double,
                           file: StaticString = #fileID, line: Int = #line, column: Int = #column) {
        markSite(file, line, column, .xy(radius: 2)); defer { clearSite() }
        drawer.drawCircle(x, y, radius)
    }
    public func drawCircle(center: Vector2, radius: Double,
                           file: StaticString = #fileID, line: Int = #line, column: Int = #column) {
        markSite(file, line, column, .point(radius: 1)); defer { clearSite() }
        drawer.drawCircle(center.x, center.y, radius)
    }
    public func drawCircle(_ circle: Circle) {
        drawer.drawCircle(circle)
    }
    /// Draw a composed signed-distance field — its shapes merge (smooth union,
    /// subtract, intersect, morph) into one region, filled with the current `fill`
    /// (or each leaf's `.colored`) and stroked along the merged outline. Build the
    /// field with the `SDF` value type, e.g.
    /// `drawSDF(SDF.circle(radius: 120).smoothUnion(.rect(width: 200, height: 80).at(90, 0), k: 40))`.
    public func drawSDF(_ sdf: SDF) {
        drawer.drawSDF(sdf)
    }
    /// Draw a composed *3D* signed-distance field — its solids merge (smooth union,
    /// subtract, intersect, morph) into one sphere-traced surface, lit by the scene's
    /// lights and depth-composited with the meshes. Requires an active camera; build
    /// the field with the `SDF3D` value type, e.g.
    /// `drawSDF3D(SDF3D.sphere(radius: 1).smoothUnion(.box(size: 1).at(1.2, 0, 0), k: 0.5))`.
    public func drawSDF3D(_ sdf: SDF3D) {
        drawer.drawSDF3D(sdf)
    }
    /// Draw a density grid as a cloud filling a cube `size` world units on each
    /// edge, centered at the model origin: smoke, fog in a box, a glowing
    /// nebula, a scanned volume. The `medium` says what it is made of (how
    /// thickly it blocks light, the color it scatters the scene's lights in, its
    /// own glow); see `Volume` for building the grid. Requires an active camera.
    /// The cloud composites over the frame's finished solids through their
    /// depth, so a solid inside it is veiled by what lies in front and hides what
    /// lies behind, whichever was drawn first.
    ///
    /// ```swift
    /// drawVolume(smoke, size: 4, medium: .smoke)
    /// ```
    public func drawVolume(_ volume: Volume, size: Double = 1, medium: Medium = Medium()) {
        drawer.drawVolume(.grid(volume), width: size, height: size, depth: size, medium: medium)
    }
    /// Draw a density grid as a cloud filling a `width` x `height` x `depth` box
    /// centered at the model origin; see `drawVolume(_:size:medium:)`.
    public func drawVolume(_ volume: Volume, width: Double, height: Double, depth: Double,
                           medium: Medium = Medium()) {
        drawer.drawVolume(.grid(volume), width: width, height: height, depth: depth, medium: medium)
    }
    /// Draw a grid a compute kernel wrote (`compute(_:writing:)` on a
    /// `ComputeTexture3D`) as a cloud filling a cube `size` world units on each
    /// edge, the way `drawVolume(_:size:medium:)` draws a `Volume`: the texture's
    /// red channel is the density, read on the same corner-to-corner lattice, and
    /// the grid never leaves the GPU, so a kernel can refill it every frame.
    ///
    /// ```swift
    /// compute(fillCloud, writing: cloud)
    /// drawVolume(cloud, size: 4, medium: .cloud)
    /// ```
    public func drawVolume(_ texture: ComputeTexture3D, size: Double = 1, medium: Medium = Medium()) {
        drawer.drawVolume(.texture(texture), width: size, height: size, depth: size, medium: medium)
    }
    /// Draw a grid a compute kernel wrote as a cloud filling a `width` x `height`
    /// x `depth` box centered at the model origin; see `drawVolume(_:size:medium:)`.
    public func drawVolume(_ texture: ComputeTexture3D, width: Double, height: Double, depth: Double,
                           medium: Medium = Medium()) {
        drawer.drawVolume(.texture(texture), width: width, height: height, depth: depth, medium: medium)
    }

    // MARK: SDF-combinator blocks (sugar over `SDF` + `drawSDF`, and `SDF3D` + `drawSDF3D`)
    //
    // Inside a block, the bare draw calls are captured and merged under the block's
    // operator instead of drawn one by one; the merged field is drawn (with the current
    // fill/stroke) when the block closes. In 2D that's the SDF region shapes
    // (`drawCircle`/`drawRect`/`drawNgon`/…); in 3D (with a camera set) it's the SDF-able
    // mesh primitives (`drawSphere`/`drawBox`/`drawCapsule`/`drawCone`/`drawTorus`/
    // `drawCylinder`/`drawRoundedBox`/`drawOctahedron`), which merge as raymarched fields
    // rather than rasterizing as separate solids; the same block serves both. Blocks
    // nest, the transform stack works inside them, and each call's own `fill` becomes that
    // leaf's color (so colors blend at a smooth seam). Non-mergeable draws (2D lines/text/
    // images, or a non-primitive mesh in 3D) inside a block are ignored.

    /// Merge the shapes drawn inside (hard union: the area covered by any of them).
    public func union(_ body: () -> Void) {
        drawer.beginCombine(op: .union, k: 0); body(); drawer.endCombine()
    }
    /// Smoothly merge the shapes drawn inside: they melt together over a blend of `k`.
    public func smoothUnion(k: Double, _ body: () -> Void) {
        drawer.beginCombine(op: .smoothUnion, k: k); body(); drawer.endCombine()
    }
    /// Carve the later shapes out of the first one drawn inside.
    public func subtract(_ body: () -> Void) {
        drawer.beginCombine(op: .subtract, k: 0); body(); drawer.endCombine()
    }
    /// Smoothly carve the later shapes out of the first (blend of radius `k`).
    public func smoothSubtract(k: Double, _ body: () -> Void) {
        drawer.beginCombine(op: .smoothSubtract, k: k); body(); drawer.endCombine()
    }
    /// Keep only where every shape drawn inside overlaps.
    public func intersect(_ body: () -> Void) {
        drawer.beginCombine(op: .intersect, k: 0); body(); drawer.endCombine()
    }
    /// Smooth intersection of the shapes drawn inside (blend of radius `k`).
    public func smoothIntersect(k: Double, _ body: () -> Void) {
        drawer.beginCombine(op: .smoothIntersect, k: k); body(); drawer.endCombine()
    }
    /// Merge the shapes drawn inside with a 45° chamfer of the given size along each seam
    /// (a machined joint; colors stay a crisp pick per side, not a melt). A radius below
    /// zero is held at zero, here and in the stairs and columns scopes, as the value
    /// forms on `SDF` hold it.
    public func chamferUnion(radius: Double, _ body: () -> Void) {
        drawer.beginCombine(op: .chamferUnion, k: max(radius, 0)); body(); drawer.endCombine()
    }
    /// Carve the later shapes out of the first, each cut's rim beveled at 45°.
    public func chamferSubtract(radius: Double, _ body: () -> Void) {
        drawer.beginCombine(op: .chamferSubtract, k: max(radius, 0)); body(); drawer.endCombine()
    }
    /// Keep only where every shape drawn inside overlaps, the edge beveled at 45°.
    public func chamferIntersect(radius: Double, _ body: () -> Void) {
        drawer.beginCombine(op: .chamferIntersect, k: max(radius, 0)); body(); drawer.endCombine()
    }
    /// Merge the shapes drawn inside through a staircase of `steps` steps over `radius`
    /// along each seam.
    public func stairsUnion(radius: Double, steps: Int, _ body: () -> Void) {
        drawer.beginCombine(op: .stairsUnion, k: max(radius, 0), extra: Double(max(steps, 1)))
        body(); drawer.endCombine()
    }
    /// Carve the later shapes out of the first, each cut's rim stepped.
    public func stairsSubtract(radius: Double, steps: Int, _ body: () -> Void) {
        drawer.beginCombine(op: .stairsSubtract, k: max(radius, 0), extra: Double(max(steps, 1)))
        body(); drawer.endCombine()
    }
    /// Keep only where every shape drawn inside overlaps, the edge stepped.
    public func stairsIntersect(radius: Double, steps: Int, _ body: () -> Void) {
        drawer.beginCombine(op: .stairsIntersect, k: max(radius, 0), extra: Double(max(steps, 1)))
        body(); drawer.endCombine()
    }
    /// Merge the shapes drawn inside through a row of `count` circular ribs of overall
    /// size `radius` along each seam (a fluted joint).
    public func columnsUnion(radius: Double, count: Int, _ body: () -> Void) {
        drawer.beginCombine(op: .columnsUnion, k: max(radius, 0), extra: Double(max(count, 1)))
        body(); drawer.endCombine()
    }
    /// Carve the later shapes out of the first, each cut's rim fluted with ribs.
    public func columnsSubtract(radius: Double, count: Int, _ body: () -> Void) {
        drawer.beginCombine(op: .columnsSubtract, k: max(radius, 0), extra: Double(max(count, 1)))
        body(); drawer.endCombine()
    }
    /// Keep only where every shape drawn inside overlaps, the edge fluted with ribs.
    public func columnsIntersect(radius: Double, count: Int, _ body: () -> Void) {
        drawer.beginCombine(op: .columnsIntersect, k: max(radius, 0), extra: Double(max(count, 1)))
        body(); drawer.endCombine()
    }

    // MARK: The sculpt block (combine mode and melt as mutable state)
    //
    // Where the blocks above fix one operator for everything inside, `sculpt { }` reads
    // like working clay: shapes `add()` on (the default) or `carve()` away, melting over
    // the current `blend(_:)` radius, and the verbs switch that state mid-block. Built
    // for the live-coding loop, where a form grows a line at a time and one flipped verb
    // turns a bump into a dent. Same capture as the other blocks (2D region shapes, or
    // the SDF-able mesh primitives under a camera; the transform stack works inside).

    /// Sculpt one merged form from the shapes drawn inside. The first shape is the base;
    /// each later one folds under the mode and melt state active when it was drawn:
    /// `add()` (the default) unions on, `carve()` subtracts, and `blend(_:)` sets how far
    /// the seams melt (0 = hard, the opening state). Nested blocks land as one piece
    /// under the state at their close.
    public func sculpt(_ body: () -> Void) {
        drawer.beginSculpt(); body(); drawer.endCombine()
    }
    /// Inside `sculpt { }`: switch to adding, so subsequent shapes union onto the form.
    public func add() { drawer.sculptAdd() }
    /// Inside `sculpt { }`: switch to carving, so subsequent shapes cut away from the form.
    public func carve() { drawer.sculptCarve() }
    /// Inside `sculpt { }`: set the melt radius for subsequent shapes (0 = a hard seam).
    public func blend(_ k: Double) { drawer.sculptBlend(k) }
    /// Mirror the field drawn inside across the x and/or y (and, in 3D, z) plane of the
    /// current frame. The `z` flag only applies to a 3D field.
    public func mirrored(x: Bool = true, y: Bool = false, z: Bool = false, _ body: () -> Void) {
        drawer.beginCombineDomain(.mirror(x: x, y: y), .mirror(x: x, y: y, z: z))
        body(); drawer.endCombine()
    }
    /// Tile the field drawn inside on a grid of `spacing`, `count` copies to each side.
    public func repeated(spacing: Vector2, count: Int, _ body: () -> Void) {
        let n = Float(max(0, count))
        drawer.beginCombineDomain(
            .repeatTiles(spacing: SIMD2(Float(spacing.x), Float(spacing.y)), count: SIMD2(n, n)),
            .repeatTiles(spacing: SIMD3(Float(spacing.x), Float(spacing.y), 0), count: SIMD3(n, n, n)))
        body(); drawer.endCombine()
    }
    /// Tile a 3D field drawn inside on a grid of `spacing`, `count` copies to each side
    /// along each axis (a zero spacing component leaves that axis untiled).
    public func repeated(spacing: Vector3, count: Int, _ body: () -> Void) {
        let n = Float(max(0, count))
        drawer.beginCombineDomain(
            .repeatTiles(spacing: SIMD2(Float(spacing.x), Float(spacing.y)), count: SIMD2(n, n)),
            .repeatTiles(spacing: SIMD3(Float(spacing.x), Float(spacing.y), Float(spacing.z)),
                         count: SIMD3(n, n, n)))
        body(); drawer.endCombine()
    }
    /// Repeat the field drawn inside as `count` evenly spaced copies around a center (2D) or
    /// an axis (3D), folding one built wedge into a radial ring (a mandala in 2D, a rosette or
    /// sunburst in 3D). Draw the wedge off the center/axis (e.g. `translate(r, 0)` in 2D,
    /// `translate(r, 0, 0)` in 3D) so the copies fan out around it. The `axis` only applies in 3D.
    public func repeatedRadially(count: Int, around axis: Vector3 = Vector3(0, 1, 0),
                                 _ body: () -> Void) {
        let n = Float(max(count, 1))
        let len = (axis.x * axis.x + axis.y * axis.y + axis.z * axis.z).squareRoot()
        let unit: SIMD3<Float> = len > 1e-6
            ? SIMD3(Float(axis.x / len), Float(axis.y / len), Float(axis.z / len))
            : SIMD3(0, 1, 0)
        drawer.beginCombineDomain(.polar(count: n), .polar(axis: unit, count: n))
        body(); drawer.endCombine()
    }
    public func drawEllipse(_ x: Double, _ y: Double, _ radiusX: Double, _ radiusY: Double,
                            file: StaticString = #fileID, line: Int = #line, column: Int = #column) {
        markSite(file, line, column, .xy(width: 2, height: 3)); defer { clearSite() }
        drawer.drawEllipse(x, y, radiusX, radiusY)
    }
    public func drawEllipse(center: Vector2, radiusX: Double, radiusY: Double,
                            file: StaticString = #fileID, line: Int = #line, column: Int = #column) {
        markSite(file, line, column, .point(width: 1, height: 2)); defer { clearSite() }
        drawer.drawEllipse(center.x, center.y, radiusX, radiusY)
    }
    /// Draw an `Ellipse`, turned by its `rotation`.
    public func drawEllipse(_ ellipse: Ellipse) {
        guard ellipse.rotation != 0 else {
            drawer.drawEllipse(ellipse.center.x, ellipse.center.y, ellipse.radiusX, ellipse.radiusY)
            return
        }
        drawer.pushState()
        drawer.translate(ellipse.center)
        drawer.rotate(ellipse.rotation)
        drawer.drawEllipse(0, 0, ellipse.radiusX, ellipse.radiusY)
        drawer.popState()
    }
    public func drawTriangle(_ x: Double, _ y: Double, _ radius: Double,
                             file: StaticString = #fileID, line: Int = #line, column: Int = #column) {
        markSite(file, line, column, .xy(radius: 2)); defer { clearSite() }
        drawer.drawTriangle(x, y, radius)
    }
    public func drawTriangle(center: Vector2, radius: Double,
                             file: StaticString = #fileID, line: Int = #line, column: Int = #column) {
        markSite(file, line, column, .point(radius: 1)); defer { clearSite() }
        drawer.drawTriangle(center.x, center.y, radius)
    }
    public func drawTriangle(_ x: Double, _ y: Double, _ base: Double, _ height: Double,
                             file: StaticString = #fileID, line: Int = #line, column: Int = #column) {
        markSite(file, line, column, .xy(width: 2, height: 3).fromApex); defer { clearSite() }
        drawer.drawTriangle(x, y, base, height)
    }
    public func drawTriangle(apex: Vector2, base: Double, height: Double,
                             file: StaticString = #fileID, line: Int = #line, column: Int = #column) {
        markSite(file, line, column, .point(width: 1, height: 2).fromApex); defer { clearSite() }
        drawer.drawTriangle(apex.x, apex.y, base, height)
    }
    public func drawTriangle(_ a: Vector2, _ b: Vector2, _ c: Vector2,
                             file: StaticString = #fileID, line: Int = #line, column: Int = #column) {
        markSite(file, line, column, .points([0, 1, 2])); defer { clearSite() }
        drawer.drawTriangle(a, b, c)
    }
    public func drawTriangle(_ x1: Double, _ y1: Double, _ x2: Double, _ y2: Double,
                             _ x3: Double, _ y3: Double,
                             file: StaticString = #fileID, line: Int = #line, column: Int = #column) {
        markSite(file, line, column, .scalars([0, 1, 2, 3, 4, 5])); defer { clearSite() }
        drawer.drawTriangle(x1, y1, x2, y2, x3, y3)
    }
    public func drawNgon(_ x: Double, _ y: Double, _ radius: Double, sides: Int,
                         file: StaticString = #fileID, line: Int = #line, column: Int = #column) {
        markSite(file, line, column, .xy(radius: 2)); defer { clearSite() }
        drawer.drawNgon(x, y, radius, sides: sides)
    }
    public func drawNgon(center: Vector2, radius: Double, sides: Int,
                         file: StaticString = #fileID, line: Int = #line, column: Int = #column) {
        markSite(file, line, column, .point(radius: 1)); defer { clearSite() }
        drawer.drawNgon(center.x, center.y, radius, sides: sides)
    }
    public func drawStar(_ x: Double, _ y: Double, _ outerRadius: Double, _ innerRadius: Double, points: Int,
                         file: StaticString = #fileID, line: Int = #line, column: Int = #column) {
        markSite(file, line, column, .xy(radii: [2, 3])); defer { clearSite() }
        drawer.drawStar(x, y, outerRadius, innerRadius, points: points)
    }
    public func drawStar(center: Vector2, outerRadius: Double, innerRadius: Double, points: Int,
                         file: StaticString = #fileID, line: Int = #line, column: Int = #column) {
        markSite(file, line, column, .point(radii: [1, 2])); defer { clearSite() }
        drawer.drawStar(center.x, center.y, outerRadius, innerRadius, points: points)
    }
    public func drawPentagon(_ x: Double, _ y: Double, _ radius: Double,
                             file: StaticString = #fileID, line: Int = #line, column: Int = #column) {
        markSite(file, line, column, .xy(radius: 2)); defer { clearSite() }
        drawer.drawPentagon(x, y, radius)
    }
    public func drawPentagon(center: Vector2, radius: Double,
                             file: StaticString = #fileID, line: Int = #line, column: Int = #column) {
        markSite(file, line, column, .point(radius: 1)); defer { clearSite() }
        drawer.drawPentagon(center.x, center.y, radius)
    }
    public func drawHexagon(_ x: Double, _ y: Double, _ radius: Double,
                            file: StaticString = #fileID, line: Int = #line, column: Int = #column) {
        markSite(file, line, column, .xy(radius: 2)); defer { clearSite() }
        drawer.drawHexagon(x, y, radius)
    }
    public func drawHexagon(center: Vector2, radius: Double,
                            file: StaticString = #fileID, line: Int = #line, column: Int = #column) {
        markSite(file, line, column, .point(radius: 1)); defer { clearSite() }
        drawer.drawHexagon(center.x, center.y, radius)
    }
    public func drawHeptagon(_ x: Double, _ y: Double, _ radius: Double,
                             file: StaticString = #fileID, line: Int = #line, column: Int = #column) {
        markSite(file, line, column, .xy(radius: 2)); defer { clearSite() }
        drawer.drawHeptagon(x, y, radius)
    }
    public func drawHeptagon(center: Vector2, radius: Double,
                             file: StaticString = #fileID, line: Int = #line, column: Int = #column) {
        markSite(file, line, column, .point(radius: 1)); defer { clearSite() }
        drawer.drawHeptagon(center.x, center.y, radius)
    }
    public func drawOctagon(_ x: Double, _ y: Double, _ radius: Double,
                            file: StaticString = #fileID, line: Int = #line, column: Int = #column) {
        markSite(file, line, column, .xy(radius: 2)); defer { clearSite() }
        drawer.drawOctagon(x, y, radius)
    }
    public func drawOctagon(center: Vector2, radius: Double,
                            file: StaticString = #fileID, line: Int = #line, column: Int = #column) {
        markSite(file, line, column, .point(radius: 1)); defer { clearSite() }
        drawer.drawOctagon(center.x, center.y, radius)
    }
    public func drawRhombus(_ x: Double, _ y: Double, _ width: Double, _ height: Double, cornerRadius: Double = 0,
                            file: StaticString = #fileID, line: Int = #line, column: Int = #column) {
        markSite(file, line, column, .xy(width: 2, height: 3)); defer { clearSite() }
        drawer.drawRhombus(x, y, width, height, cornerRadius: cornerRadius)
    }
    public func drawRhombus(center: Vector2, width: Double, height: Double, cornerRadius: Double = 0,
                            file: StaticString = #fileID, line: Int = #line, column: Int = #column) {
        markSite(file, line, column, .point(width: 1, height: 2)); defer { clearSite() }
        drawer.drawRhombus(center.x, center.y, width, height, cornerRadius: cornerRadius)
    }
    public func drawVesica(_ x: Double, _ y: Double, _ width: Double, _ height: Double, cornerRadius: Double = 0,
                           file: StaticString = #fileID, line: Int = #line, column: Int = #column) {
        markSite(file, line, column, .xy(width: 2, height: 3)); defer { clearSite() }
        drawer.drawVesica(x, y, width, height, cornerRadius: cornerRadius)
    }
    public func drawVesica(center: Vector2, width: Double, height: Double, cornerRadius: Double = 0,
                           file: StaticString = #fileID, line: Int = #line, column: Int = #column) {
        markSite(file, line, column, .point(width: 1, height: 2)); defer { clearSite() }
        drawer.drawVesica(center.x, center.y, width, height, cornerRadius: cornerRadius)
    }
    public func drawMoon(_ x: Double, _ y: Double, _ outerRadius: Double, _ innerRadius: Double,
                         _ offset: Double, cornerRadius: Double = 0,
                         file: StaticString = #fileID, line: Int = #line, column: Int = #column) {
        markSite(file, line, column, .xy(radii: [2, 3, 4])); defer { clearSite() }
        drawer.drawMoon(x, y, outerRadius, innerRadius, offset, cornerRadius: cornerRadius)
    }
    public func drawMoon(center: Vector2, outerRadius: Double, innerRadius: Double,
                         offset: Double, cornerRadius: Double = 0,
                         file: StaticString = #fileID, line: Int = #line, column: Int = #column) {
        markSite(file, line, column, .point(radii: [1, 2, 3])); defer { clearSite() }
        drawer.drawMoon(center.x, center.y, outerRadius, innerRadius, offset, cornerRadius: cornerRadius)
    }
    public func drawCross(_ x: Double, _ y: Double, _ length: Double, _ thickness: Double, cornerRadius: Double = 0,
                          file: StaticString = #fileID, line: Int = #line, column: Int = #column) {
        markSite(file, line, column, .xy(radii: [2, 3])); defer { clearSite() }
        drawer.drawCross(x, y, length, thickness, cornerRadius: cornerRadius)
    }
    public func drawCross(center: Vector2, length: Double, thickness: Double, cornerRadius: Double = 0,
                          file: StaticString = #fileID, line: Int = #line, column: Int = #column) {
        markSite(file, line, column, .point(radii: [1, 2])); defer { clearSite() }
        drawer.drawCross(center.x, center.y, length, thickness, cornerRadius: cornerRadius)
    }
    /// A filled ring (annulus) between `innerRadius` and `outerRadius`. Unlike the
    /// other region shapes it's **fill-only**: it takes the current `fill` and
    /// ignores `stroke`. For an outlined ring, draw two `drawCircle`s with `noFill()`.
    public func drawRing(_ x: Double, _ y: Double, _ innerRadius: Double, _ outerRadius: Double,
                         file: StaticString = #fileID, line: Int = #line, column: Int = #column) {
        markSite(file, line, column, .xy(radii: [2, 3])); defer { clearSite() }
        drawer.drawRing(x, y, innerRadius, outerRadius)
    }
    /// A filled ring (annulus). **Fill-only** — takes `fill`, ignores `stroke`; for
    /// an outlined ring, draw two `drawCircle`s with `noFill()`.
    public func drawRing(center: Vector2, innerRadius: Double, outerRadius: Double,
                         file: StaticString = #fileID, line: Int = #line, column: Int = #column) {
        markSite(file, line, column, .point(radii: [1, 2])); defer { clearSite() }
        drawer.drawRing(center.x, center.y, innerRadius, outerRadius)
    }
    public func drawTrapezoid(_ x: Double, _ y: Double, _ topWidth: Double, _ bottomWidth: Double, _ height: Double,
                              file: StaticString = #fileID, line: Int = #line, column: Int = #column) {
        markSite(file, line, column, .xy(widths: [2, 3], height: 4)); defer { clearSite() }
        drawer.drawTrapezoid(x, y, topWidth, bottomWidth, height)
    }
    public func drawTrapezoid(center: Vector2, topWidth: Double, bottomWidth: Double, height: Double,
                              file: StaticString = #fileID, line: Int = #line, column: Int = #column) {
        markSite(file, line, column, .point(widths: [1, 2], height: 3)); defer { clearSite() }
        drawer.drawTrapezoid(center.x, center.y, topWidth, bottomWidth, height)
    }
    public func drawParallelogram(_ x: Double, _ y: Double, _ width: Double, _ height: Double, _ skew: Double,
                                  file: StaticString = #fileID, line: Int = #line, column: Int = #column) {
        markSite(file, line, column, .xy(widths: [2, 4], height: 3)); defer { clearSite() }
        drawer.drawParallelogram(x, y, width, height, skew)
    }
    public func drawParallelogram(center: Vector2, width: Double, height: Double, skew: Double,
                                  file: StaticString = #fileID, line: Int = #line, column: Int = #column) {
        markSite(file, line, column, .point(widths: [1, 3], height: 2)); defer { clearSite() }
        drawer.drawParallelogram(center.x, center.y, width, height, skew)
    }
    public func drawEgg(_ x: Double, _ y: Double, _ bottomRadius: Double, _ topRadius: Double,
                        file: StaticString = #fileID, line: Int = #line, column: Int = #column) {
        markSite(file, line, column, .xy(radii: [2, 3])); defer { clearSite() }
        drawer.drawEgg(x, y, bottomRadius, topRadius)
    }
    public func drawEgg(center: Vector2, bottomRadius: Double, topRadius: Double,
                        file: StaticString = #fileID, line: Int = #line, column: Int = #column) {
        markSite(file, line, column, .point(radii: [1, 2])); defer { clearSite() }
        drawer.drawEgg(center.x, center.y, bottomRadius, topRadius)
    }
    public func drawHeart(_ x: Double, _ y: Double, _ size: Double,
                          file: StaticString = #fileID, line: Int = #line, column: Int = #column) {
        markSite(file, line, column, .xy(radius: 2)); defer { clearSite() }
        drawer.drawHeart(x, y, size)
    }
    public func drawHeart(center: Vector2, size: Double,
                          file: StaticString = #fileID, line: Int = #line, column: Int = #column) {
        markSite(file, line, column, .point(radius: 1)); defer { clearSite() }
        drawer.drawHeart(center.x, center.y, size)
    }
    public func drawCutDisk(_ x: Double, _ y: Double, _ radius: Double, _ cut: Double,
                            file: StaticString = #fileID, line: Int = #line, column: Int = #column) {
        markSite(file, line, column, .xy(radii: [2, 3])); defer { clearSite() }
        drawer.drawCutDisk(x, y, radius, cut)
    }
    public func drawCutDisk(center: Vector2, radius: Double, cut: Double,
                            file: StaticString = #fileID, line: Int = #line, column: Int = #column) {
        markSite(file, line, column, .point(radii: [1, 2])); defer { clearSite() }
        drawer.drawCutDisk(center.x, center.y, radius, cut)
    }
    public func drawUnevenCapsule(_ a: Vector2, _ b: Vector2, _ ra: Double, _ rb: Double,
                                  file: StaticString = #fileID, line: Int = #line, column: Int = #column) {
        markSite(file, line, column, .points([0, 1])); defer { clearSite() }
        drawer.drawUnevenCapsule(a, b, ra, rb)
    }
    public func drawUnevenCapsule(_ x1: Double, _ y1: Double, _ x2: Double, _ y2: Double, _ ra: Double, _ rb: Double,
                                  file: StaticString = #fileID, line: Int = #line, column: Int = #column) {
        markSite(file, line, column, .scalars([0, 1, 2, 3])); defer { clearSite() }
        drawer.drawUnevenCapsule(Vector2(x1, y1), Vector2(x2, y2), ra, rb)
    }
    public func drawHorseshoe(_ x: Double, _ y: Double, _ radius: Double, _ thickness: Double, gap: Double,
                              file: StaticString = #fileID, line: Int = #line, column: Int = #column) {
        markSite(file, line, column, .xy(radii: [2, 3])); defer { clearSite() }
        drawer.drawHorseshoe(x, y, radius, thickness, gap: gap)
    }
    public func drawHorseshoe(center: Vector2, radius: Double, thickness: Double, gap: Double,
                              file: StaticString = #fileID, line: Int = #line, column: Int = #column) {
        markSite(file, line, column, .point(radii: [1, 2])); defer { clearSite() }
        drawer.drawHorseshoe(center.x, center.y, radius, thickness, gap: gap)
    }
    public func drawParabola(_ x: Double, _ y: Double, _ width: Double, _ height: Double,
                             file: StaticString = #fileID, line: Int = #line, column: Int = #column) {
        markSite(file, line, column, .xy(width: 2, height: 3)); defer { clearSite() }
        drawer.drawParabola(x, y, width, height)
    }
    public func drawParabola(center: Vector2, width: Double, height: Double,
                             file: StaticString = #fileID, line: Int = #line, column: Int = #column) {
        markSite(file, line, column, .point(width: 1, height: 2)); defer { clearSite() }
        drawer.drawParabola(center.x, center.y, width, height)
    }
    public func drawRoundedX(_ x: Double, _ y: Double, _ length: Double, _ thickness: Double,
                             file: StaticString = #fileID, line: Int = #line, column: Int = #column) {
        markSite(file, line, column, .xy(radii: [2, 3])); defer { clearSite() }
        drawer.drawRoundedX(x, y, length, thickness)
    }
    public func drawRoundedX(center: Vector2, length: Double, thickness: Double,
                             file: StaticString = #fileID, line: Int = #line, column: Int = #column) {
        markSite(file, line, column, .point(radii: [1, 2])); defer { clearSite() }
        drawer.drawRoundedX(center.x, center.y, length, thickness)
    }
    public func drawBlobbyCross(_ x: Double, _ y: Double, _ radius: Double, blobbiness: Double = 0.5,
                                file: StaticString = #fileID, line: Int = #line, column: Int = #column) {
        markSite(file, line, column, .xy(radius: 2)); defer { clearSite() }
        drawer.drawBlobbyCross(x, y, radius, blobbiness: blobbiness)
    }
    public func drawBlobbyCross(center: Vector2, radius: Double, blobbiness: Double = 0.5,
                                file: StaticString = #fileID, line: Int = #line, column: Int = #column) {
        markSite(file, line, column, .point(radius: 1)); defer { clearSite() }
        drawer.drawBlobbyCross(center.x, center.y, radius, blobbiness: blobbiness)
    }
    public func drawTunnel(_ x: Double, _ y: Double, _ width: Double, _ height: Double,
                           file: StaticString = #fileID, line: Int = #line, column: Int = #column) {
        markSite(file, line, column, .xy(width: 2, height: 3)); defer { clearSite() }
        drawer.drawTunnel(x, y, width, height)
    }
    public func drawTunnel(center: Vector2, width: Double, height: Double,
                           file: StaticString = #fileID, line: Int = #line, column: Int = #column) {
        markSite(file, line, column, .point(width: 1, height: 2)); defer { clearSite() }
        drawer.drawTunnel(center.x, center.y, width, height)
    }
    public func drawStairs(_ x: Double, _ y: Double, _ stepWidth: Double, _ stepHeight: Double, steps: Int,
                           file: StaticString = #fileID, line: Int = #line, column: Int = #column) {
        markSite(file, line, column, .xy(width: 2, height: 3)); defer { clearSite() }
        drawer.drawStairs(x, y, stepWidth, stepHeight, steps: steps)
    }
    public func drawStairs(center: Vector2, stepWidth: Double, stepHeight: Double, steps: Int,
                           file: StaticString = #fileID, line: Int = #line, column: Int = #column) {
        markSite(file, line, column, .point(width: 1, height: 2)); defer { clearSite() }
        drawer.drawStairs(center.x, center.y, stepWidth, stepHeight, steps: steps)
    }
    public func drawCoolS(_ x: Double, _ y: Double, _ size: Double,
                          file: StaticString = #fileID, line: Int = #line, column: Int = #column) {
        markSite(file, line, column, .xy(radius: 2)); defer { clearSite() }
        drawer.drawCoolS(x, y, size)
    }
    public func drawCoolS(center: Vector2, size: Double,
                          file: StaticString = #fileID, line: Int = #line, column: Int = #column) {
        markSite(file, line, column, .point(radius: 1)); defer { clearSite() }
        drawer.drawCoolS(center.x, center.y, size)
    }
    public func drawArc(_ x: Double, _ y: Double, _ radiusX: Double, _ radiusY: Double,
                        start: Double, stop: Double, mode: ArcMode = .open,
                        file: StaticString = #fileID, line: Int = #line, column: Int = #column) {
        markSite(file, line, column, .xy(width: 2, height: 3).turning(4, 5)); defer { clearSite() }
        drawer.drawArc(x, y, radiusX, radiusY, start: start, stop: stop, mode: mode)
    }
    public func drawArc(center: Vector2, radiusX: Double, radiusY: Double,
                        start: Double, stop: Double, mode: ArcMode = .open,
                        file: StaticString = #fileID, line: Int = #line, column: Int = #column) {
        markSite(file, line, column, .point(width: 1, height: 2).turning(3, 4)); defer { clearSite() }
        drawer.drawArc(center.x, center.y, radiusX, radiusY, start: start, stop: stop, mode: mode)
    }
    /// Draw an `Arc`, closed the way `mode` says (the curve alone by default).
    public func drawArc(_ arc: Arc, mode: ArcMode = .open) {
        drawer.drawArc(arc.center.x, arc.center.y, arc.radius, arc.radius,
                       start: arc.start, stop: arc.stop, mode: mode)
    }
    public func drawPolyline(_ points: [Vector2], closed: Bool = false) {
        drawer.drawPolyline(points, closed: closed)
    }

    /// Stroke a recorded `StrokeMark` at the width and opacity it asked for at
    /// every point along the way. Draws nothing until two points are recorded.
    ///
    /// ```swift
    /// if mouseIsPressed { record(into: &mark) }
    /// drawMark(mark)
    /// ```
    public func drawMark(_ mark: StrokeMark) { drawer.drawMark(mark) }

    /// Record where the pointer is now into `mark`, timed by this frame.
    ///
    /// Sugar for `mark.record(Vector2(mouseX, mouseY), deltaTime: deltaTime, pressure: pressure)`:
    /// it hands the mark the three things it needs to measure a stroke, and using
    /// `deltaTime` is what makes the mark come out the same at any frame rate.
    /// Call it from `draw()` while the pointer is down.
    public func record(into mark: inout StrokeMark) {
        mark.record(Vector2(mouseX, mouseY), deltaTime: deltaTime, pressure: pressure)
    }
    /// A filled polygon through `points`, plus a stroked closed outline when a
    /// stroke is set. A convex outline fills as a fan from its first point; one
    /// that turns back on itself or crosses itself is triangulated instead,
    /// under the nonzero rule. For an outline with holes, build a `Shape` and
    /// draw it with `drawShape`.
    public func drawPolygon(_ points: [Vector2]) { drawer.drawPolygon(points) }
    public func drawShape(_ shape: Shape) { drawer.drawShape(shape) }

    /// Build a curved or straight outline inline and draw it: trace it with the
    /// pen methods on `Path` (`move`/`line`/`curve`/`quadCurve`/`cubicCurve`/`close`),
    /// then it fills (if closed) and strokes like any `Shape`.
    ///
    /// ```swift
    /// drawShape { p in
    ///     p.move(to: Vector2(200, 300))
    ///     p.curve(to: Vector2(400, 200))   // smooth through the points
    ///     p.curve(to: Vector2(600, 360))
    ///     p.close()
    /// }
    /// ```
    public func drawShape(_ build: (inout Path) -> Void) {
        var path = Path()
        build(&path)
        drawer.drawShape(path.shape(tolerance: drawer.curveTolerance))
    }

    /// A smooth curve through `points`. By default a Catmull-Rom spline that
    /// passes through each point with tangents derived from its neighbors.
    /// `spline: .centripetal` is the same curve with no loop or cusp where the
    /// points are unevenly spaced, and `spline: .hobby` fits the whole run at once
    /// so the bend flows evenly (see `HobbySpline`). `closed: false` (the default)
    /// draws an open, stroked "wiggle"; `closed: true` makes a closed, fillable
    /// loop. Sugar over `Shape(curveThrough:closed:spline:)`.
    public func drawCurve(_ points: [Vector2], closed: Bool = false, spline: Spline = .catmullRom) {
        guard points.count >= 2 else { return }
        let flat = spline.sampled(through: points, closed: closed, tolerance: drawer.curveTolerance)
        drawer.drawShape(Shape(contours: [Contour(flat, closed: closed)]))
    }
    public func drawRect(_ rectangle: Rectangle, cornerRadius: Double = 0) {
        drawer.drawRect(rectangle, cornerRadius: cornerRadius)
    }
    public func drawRect(_ x: Double, _ y: Double, _ width: Double, _ height: Double, cornerRadius: Double = 0,
                         file: StaticString = #fileID, line: Int = #line, column: Int = #column) {
        markSite(file, line, column, .xy(width: 2, height: 3).fromCorner); defer { clearSite() }
        drawer.drawRect(Rectangle(x: x, y: y, width: width, height: height), cornerRadius: cornerRadius)
    }
    public func drawRect(corner: Vector2, width: Double, height: Double, cornerRadius: Double = 0,
                         file: StaticString = #fileID, line: Int = #line, column: Int = #column) {
        markSite(file, line, column, .point(width: 1, height: 2).fromCorner); defer { clearSite() }
        drawer.drawRect(Rectangle(corner: corner, width: width, height: height), cornerRadius: cornerRadius)
    }
    public func drawRect(center: Vector2, width: Double, height: Double, cornerRadius: Double = 0,
                         file: StaticString = #fileID, line: Int = #line, column: Int = #column) {
        markSite(file, line, column, .point(width: 1, height: 2)); defer { clearSite() }
        drawer.drawRect(Rectangle(center: center, width: width, height: height), cornerRadius: cornerRadius)
    }

    /// A rectangle with a radius per corner (see `CornerRadii`): `.top(20)`
    /// for a tab, `.left(r)` for a card that meets a straight edge, or all four
    /// named. The same four anchors as `cornerRadius:`; four equal radii draw
    /// exactly as that one radius does.
    public func drawRect(_ rectangle: Rectangle, cornerRadii: CornerRadii) {
        drawer.drawRect(rectangle, cornerRadii: cornerRadii)
    }
    public func drawRect(_ x: Double, _ y: Double, _ width: Double, _ height: Double, cornerRadii: CornerRadii,
                         file: StaticString = #fileID, line: Int = #line, column: Int = #column) {
        markSite(file, line, column, .xy(width: 2, height: 3).fromCorner); defer { clearSite() }
        drawer.drawRect(Rectangle(x: x, y: y, width: width, height: height), cornerRadii: cornerRadii)
    }
    public func drawRect(corner: Vector2, width: Double, height: Double, cornerRadii: CornerRadii,
                         file: StaticString = #fileID, line: Int = #line, column: Int = #column) {
        markSite(file, line, column, .point(width: 1, height: 2).fromCorner); defer { clearSite() }
        drawer.drawRect(Rectangle(corner: corner, width: width, height: height), cornerRadii: cornerRadii)
    }
    public func drawRect(center: Vector2, width: Double, height: Double, cornerRadii: CornerRadii,
                         file: StaticString = #fileID, line: Int = #line, column: Int = #column) {
        markSite(file, line, column, .point(width: 1, height: 2)); defer { clearSite() }
        drawer.drawRect(Rectangle(center: center, width: width, height: height), cornerRadii: cornerRadii)
    }

    /// Draw every circle in `circles` in one call (all share the current
    /// fill/stroke/transform; each is still its own instanced quad).
    public func drawCircles(_ circles: [Circle]) { drawer.drawCircles(circles) }
    /// Draw a circle of the same `radius` at each center in `centers`.
    public func drawCircles(_ centers: [Vector2], radius: Double) {
        drawer.drawCircles(centers, radius: radius)
    }
    /// Draw a `pointSize` marker at each point in `points`.
    public func drawPoints(_ points: [Vector2]) { drawer.drawPoints(points) }
    /// Draw a marker of the same `size` at each point in `points`.
    public func drawPoints(_ points: [Vector2], size: Double) { drawer.drawPoints(points, size: size) }
    /// Draw every rectangle in `rectangles`, each with the same `cornerRadius`.
    public func drawRects(_ rectangles: [Rectangle], cornerRadius: Double = 0) {
        drawer.drawRects(rectangles, cornerRadius: cornerRadius)
    }
    /// Draw every rectangle in `rectangles`, each with the same `cornerRadii`.
    public func drawRects(_ rectangles: [Rectangle], cornerRadii: CornerRadii) {
        drawer.drawRects(rectangles, cornerRadii: cornerRadii)
    }

    // MARK: Retained batches

    /// Record everything drawn in `body` into a reusable `Batch` whose geometry
    /// lives on the GPU, so replaying it each frame costs (almost) nothing (see
    /// `Batch`). Record once, in `setup()`, and hold the result; the body records
    /// from an identity transform, and state it changes is restored on exit, like
    /// `withState { }`.
    public func makeBatch(_ body: () -> Void) -> Batch {
        drawer.makeBatch(body)
    }

    /// Replay a recorded `Batch`. The transform in force moves the whole replay
    /// as a unit, so one recording can be stamped at many placements; the active
    /// layer, clip, and `depth(at:)` apply to it like any draw call.
    public func drawBatch(_ batch: Batch) {
        drawer.drawBatch(batch)
    }

    /// Draw `image` at its native pixel size with its top-left corner at `(x, y)`.
    /// Load it once with `loadImage` (in `setup()`); it follows the transform stack,
    /// so `translate`/`rotate`/`scale` move and warp it, and composites in draw order.
    public func drawImage(_ image: Image, _ x: Double, _ y: Double) {
        drawer.drawImage(image, in: Rectangle(x: x, y: y,
                                              width: Double(image.width), height: Double(image.height)))
    }
    /// Draw `image` at its native pixel size with its top-left corner at `corner`,
    /// the `Vector2` twin of ``Sketch/drawImage(_:_:_:)``.
    public func drawImage(_ image: Image, corner: Vector2) {
        drawer.drawImage(image, in: Rectangle(x: corner.x, y: corner.y,
                                              width: Double(image.width), height: Double(image.height)))
    }
    /// Draw `image` at its native pixel size, centered on `center`: the anchor a
    /// sprite is placed by, and the point it turns about once the origin is
    /// moved there. A picture with an odd side centered on a whole number lands
    /// half a pixel off the pixel grid along that side and reads a little soft;
    /// add a half to the center on that axis only, or draw it by its corner.
    public func drawImage(_ image: Image, center: Vector2) {
        drawer.drawImage(image, in: Rectangle(center: center, width: Double(image.width),
                                              height: Double(image.height)))
    }
    /// Draw `image` scaled to fill a `width`×`height` box with its top-left at `(x, y)`.
    public func drawImage(_ image: Image, _ x: Double, _ y: Double, _ width: Double, _ height: Double) {
        drawer.drawImage(image, in: Rectangle(x: x, y: y, width: width, height: height))
    }
    /// Draw `image` scaled to fill a `width`×`height` box with its top-left at
    /// `corner`, the `Vector2` twin of ``Sketch/drawImage(_:_:_:_:_:)``.
    public func drawImage(_ image: Image, corner: Vector2, width: Double, height: Double) {
        drawer.drawImage(image, in: Rectangle(x: corner.x, y: corner.y, width: width, height: height))
    }
    /// Draw `image` scaled to fill a `width`×`height` box centered on `center`.
    public func drawImage(_ image: Image, center: Vector2, width: Double, height: Double) {
        drawer.drawImage(image, in: Rectangle(center: center, width: width, height: height))
    }
    /// Draw `image` into `rect`, choosing what happens when the two do not have
    /// the same shape: `.stretch` squashes it, `.contain` puts the whole picture
    /// inside and leaves the box showing, `.cover` fills the box and crops the
    /// overflow. Both of the last two keep the picture's proportions and center
    /// it. Cropping costs nothing extra: the quad reads a smaller part of the
    /// picture rather than being clipped.
    ///
    /// ```swift
    /// drawImage(photo, in: panel, fit: .cover)      // fills the panel, edges lost
    /// drawImage(photo, in: panel, fit: .contain)    // all of it, bars top and bottom
    /// ```
    public func drawImage(_ image: Image, in rect: Rectangle, fit: ImageFit) {
        drawer.drawImage(image, in: rect, fit: fit)
    }

    /// Draw `image` into a `width`×`height` box with its top-left at `(x, y)`,
    /// with the same choice of `fit` as ``Sketch/drawImage(_:in:fit:)``.
    public func drawImage(_ image: Image, _ x: Double, _ y: Double,
                          _ width: Double, _ height: Double, fit: ImageFit) {
        drawer.drawImage(image, in: Rectangle(x: x, y: y, width: width, height: height), fit: fit)
    }

    /// Draw `image` stretched into `rect` — the `Rectangle` form of `drawImage`.
    public func drawImage(_ image: Image, in rect: Rectangle) {
        drawer.drawImage(image, in: rect)
    }

    /// Draw part of `image` into a `width`×`height` box with its top-left at
    /// `(x, y)`. The last four numbers are the part to read, in the image's own
    /// pixels measured from its top-left: `sourceX`, `sourceY`, `sourceWidth`,
    /// `sourceHeight`. One cell of a sprite sheet, a tile of a tile set, or a
    /// frame of a film strip draws this way with no cropping first.
    ///
    /// The draw reads only inside the part, so a cell drawn larger than it is
    /// never picks up the border of the cell beside it, and a cell drawn at its
    /// own size or larger looks exactly like the same cell cropped out first.
    /// Drawn smaller, the picture's smaller levels average across cell edges;
    /// a sheet with a few pixels of space between its cells keeps those edges
    /// clean too. The part of the rectangle that runs off the picture draws
    /// nothing.
    ///
    /// A negative `sourceWidth` or `sourceHeight` reads the part backward from
    /// the edge named, which draws it mirrored in the same box.
    ///
    /// ```swift
    /// let frame = frameCount / 4 % 8                  // eight 64-pixel frames in a row
    /// drawImage(walk, 100, 100, 128, 128, Double(frame) * 64, 0, 64, 64)
    /// ```
    public func drawImage(_ image: Image, _ x: Double, _ y: Double, _ width: Double, _ height: Double,
                          _ sourceX: Double, _ sourceY: Double,
                          _ sourceWidth: Double, _ sourceHeight: Double) {
        drawer.drawImage(image, in: Rectangle(x: x, y: y, width: width, height: height),
                         sourcePixels: Rectangle(x: sourceX, y: sourceY,
                                                 width: sourceWidth, height: sourceHeight))
    }

    /// Draw the part of `image` inside `source`, a rectangle in the image's own
    /// pixels measured from its top-left, stretched into `rect`. The `Rectangle`
    /// form of ``Sketch/drawImage(_:_:_:_:_:_:_:_:_:)``, with the same promise:
    /// the draw reads only inside `source`.
    ///
    /// ```swift
    /// let tile = Rectangle(x: Double(column) * 16, y: Double(row) * 16, width: 16, height: 16)
    /// drawImage(tiles, in: Rectangle(x: x, y: y, width: 48, height: 48), source: tile)
    /// ```
    public func drawImage(_ image: Image, in rect: Rectangle, source: Rectangle) {
        drawer.drawImage(image, in: rect, sourcePixels: source)
    }

    // MARK: Layered effects

    /// Make a full-canvas off-screen layer to draw into and then read back or
    /// filter (see `RenderTarget`). `scale` is the layer's internal resolution as a
    /// fraction of the canvas (1 = full); drop it for cheap blur/glow layers.
    /// Create it inside `draw()`; it's a per-frame handle.
    /// `precision` picks the layer's bits per channel: half float by default, or
    /// `.float32` for a layer whose values are sums (see `LayerPrecision`).
    public func makeRenderTarget(scale: Double = 1, precision: LayerPrecision = .float16) -> RenderTarget {
        RenderTarget(width: Int(width.rounded()), height: Int(height.rounded()),
                     scale: scale, drawer: drawer, precision: precision)
    }

    /// Make an off-screen layer of an explicit pixel size (rather than the canvas
    /// size), for a layer that isn't full-canvas.
    public func makeRenderTarget(width: Int, height: Int, scale: Double = 1,
                                 precision: LayerPrecision = .float16) -> RenderTarget {
        RenderTarget(width: width, height: height, scale: scale, drawer: drawer, precision: precision)
    }

    /// Redirect everything drawn in `body` into `target` instead of the canvas.
    /// Scoped like `withState { }`: drawing state and transforms carry in, and the
    /// target holds the result for `target.image` / `target.filtered(_:)`.
    /// Call `background(_:)` inside to clear the layer: it clears only this
    /// layer, and all of it, whatever an earlier block of the frame drew there.
    ///
    /// The order of a frame's blocks decides nothing: a layer is filled after
    /// the layers it reads, so a block can draw the `image` of a layer whose own
    /// block comes later and show this frame's picture. Two layers that draw
    /// each other have no such order; one is drawn first and shows the other as
    /// it stood before this frame, and a note says which, once.
    ///
    /// `target` is a layer made with `makeRenderTarget`. A filter's or a
    /// combine's result, a generated pattern, and a layer's `depth` are made by
    /// the renderer from something else: a block on one of them is skipped, and
    /// a note says so once. To draw over a result, draw its image into a layer
    /// of your own first.
    public func withTarget(_ target: RenderTarget, _ body: () -> Void) {
        drawer.withTarget(target, body)
    }

    /// Draw `body` over the finished frame. The block's drawing is held back and
    /// drawn after the frame's own passes (the temporal anti-aliasing, the depth
    /// of field, the motion blur, the lens flare, and the `postProcess` filters),
    /// so a caption, a frame, or a readout drawn here stays sharp and untinted
    /// whatever the scene under it does, and over an accumulating canvas
    /// (`noClear()`) it never joins the pile. Everything in the block lands above
    /// everything outside it, in the block's own call order, however the calls
    /// were interleaved. Scoped like `withState { }`: drawing state and transforms
    /// carry in and any change is restored on exit. A blend mode blends against
    /// the finished frame, a `withClip` inside clips the overlay alone, and the
    /// overlay carries its own depth, cleared, so a 3D shape drawn here sorts
    /// against the others in the block and sits over the scene without joining
    /// its shadows or its lens.
    ///
    /// ```swift
    /// depthOfField()
    /// withOverlay {
    ///     fill(.white)
    ///     drawText("f/1.4", 24, height - 24)   // sharp over the blurred room
    /// }
    /// ```
    public func withOverlay(_ body: () -> Void) {
        drawer.withOverlay(body)
    }

    /// Fill a full-canvas layer with a procedural pattern (see `Generator`),
    /// returning it as a `RenderTarget` you can draw (`gen.image`), filter
    /// (`gen.filtered(_:)`), or feed into another effect. Call it inside `draw()`.
    public func generate(_ generator: Generator, scale: Double = 1) -> RenderTarget {
        drawer.generate(generator, width: Int(width.rounded()),
                        height: Int(height.rounded()), scale: scale)
    }

    /// Fill a layer of an explicit size (rather than the canvas size) with a
    /// procedural pattern. The pattern composes for that size (cells stay
    /// square at the layer's own aspect), so a tile or panel gets its own
    /// undistorted pattern instead of a squashed full-canvas one.
    public func generate(_ generator: Generator, width: Int, height: Int,
                         scale: Double = 1) -> RenderTarget {
        drawer.generate(generator, width: width, height: height, scale: scale)
    }

    /// Fill a full-canvas layer with a pattern generator's own value, written
    /// as a gray, for use as a map. A generator mixes its two colors in light,
    /// so the middle of a white-on-black pattern is drawn lighter than
    /// `Color(white: 0.5)` and a map made from it leans one way: a displacement
    /// pushes on average, and an angle field crowds toward the far end of its
    /// turn. This form keeps the number instead. Where the pattern's value is
    /// 0.5 the layer holds `Color(white: 0.5)`, which every map reads as half
    /// (`.displace`, `.mask`, `.disperse`, the fields of
    /// `.lineIntegralConvolution`).
    ///
    /// ```swift
    /// let field = generate(map: .noise(scale: 3))
    /// let moved = picture.combined(with: field, .displace(amount: 0.05))
    /// ```
    ///
    /// Leave the generator's colors at white on black; with other colors each
    /// channel keeps its own value the same way. As a picture the layer looks
    /// darker than `generate(_:)` draws it, so draw that one and feed this one.
    /// A `.shader` generator returns its colors as written already, so its
    /// layer is the one `generate(_:)` fills.
    public func generate(map generator: Generator, scale: Double = 1) -> RenderTarget {
        asMap(generate(generator, scale: scale), of: generator)
    }

    /// A pattern generator's own value as a map, on a layer of an explicit
    /// size (see `generate(map:scale:)`).
    public func generate(map generator: Generator, width: Int, height: Int,
                         scale: Double = 1) -> RenderTarget {
        asMap(generate(generator, width: width, height: height, scale: scale), of: generator)
    }

    /// The generator's layer with its stored values kept as the numbers a map
    /// reads; a shader's layer holds those numbers as it stands.
    private func asMap(_ layer: RenderTarget, of generator: Generator) -> RenderTarget {
        if case .shader = generator.kind { return layer }
        return layer.filtered(Filter(kind: .valueMap))
    }

    /// Run a user-supplied `Shader` as a source layer, returning the `RenderTarget`
    /// it filled. Sugar for `generate(.shader(shader))`; draw it with `.image`,
    /// filter it, or feed it into another effect. `scale` keeps the layer at
    /// fewer texels (or more); a shader that measures by `info.pixel` draws the
    /// same picture at any scale, softer or sharper.
    public func generate(_ shader: Shader, scale: Double = 1) -> RenderTarget {
        generate(.shader(shader), scale: scale)
    }

    /// Run a user-supplied `Shader` as a source layer of an explicit size (rather
    /// than the canvas size): the shader's `info.resolution` is that size times
    /// `scale`, so a tile or panel gets its own undistorted render.
    public func generate(_ shader: Shader, width: Int, height: Int,
                         scale: Double = 1) -> RenderTarget {
        generate(.shader(shader), width: width, height: height, scale: scale)
    }

    /// Make a full-canvas feedback layer: a layer that remembers itself across
    /// frames, for trails, tunnels, and video-feedback looks (see `Feedback`).
    /// Unlike `makeRenderTarget()`, it's **persistent**: create it once in `setup()`
    /// and store it; its identity is what carries state from one frame to the next.
    /// `scale` is its internal resolution as a fraction of the canvas (1 = full).
    ///
    /// `precision` picks the pair's bits per channel, single precision by
    /// default. A loop writes its own result back every frame, and a half float
    /// is stored cut off, never rounded, so in half float every frame loses a
    /// little beyond what the sketch asked for: a fade at 0.98 is 3.4% dark
    /// after a hundred frames, and a mean that keeps 0.98 of itself settles 4%
    /// dark and short of opaque. Single precision holds both to the number
    /// written. It costs twice the memory, and a filter or a combine over the
    /// layer works in single precision too, which a blur or a bloom pays for;
    /// `.float16` is the loop at half the memory, for a look that does not
    /// need its light held (see `LayerPrecision`).
    public func makeFeedback(scale: Double = 1, precision: LayerPrecision = .float32) -> Feedback {
        Feedback(width: Int(width.rounded()), height: Int(height.rounded()),
                 scale: scale, drawer: drawer, precision: precision)
    }

    /// Make a feedback layer of an explicit pixel size, rather than the canvas size.
    public func makeFeedback(width: Int, height: Int, scale: Double = 1,
                             precision: LayerPrecision = .float32) -> Feedback {
        Feedback(width: width, height: height, scale: scale, drawer: drawer, precision: precision)
    }

    /// Make a history of a layer's past frames for `Filter.slitScan(_:delay:)`:
    /// a ring of `capacity` frames the renderer keeps on the GPU across frames.
    /// Like a `Feedback` layer it is **persistent**: make it once in `setup()`
    /// and hold it, since its identity is what carries the frames from one
    /// `draw()` to the next. It takes the size of the first layer scanned
    /// through it; a layer of another size starts it over. See `LayerHistory`
    /// for what it costs.
    public func makeLayerHistory(capacity: Int = 48) -> LayerHistory {
        LayerHistory(capacity: capacity)
    }

    /// Draw into `feedback`, with last frame's content handed in as `prev`. Read,
    /// fade, and transform `prev`, then draw new content on top; the result becomes
    /// next frame's `prev`. Composite the layer onto the canvas with
    /// `drawImage(feedback.image, 0, 0)`. Scoped like `withTarget { }`.
    public func withFeedback(_ feedback: Feedback, _ body: (Image) -> Void) {
        drawer.withFeedback(feedback, body)
    }

    /// Draw into `feedback` without the closure parameter, reading last frame by name
    /// via `feedback.previous` inside. The `withTarget`-shaped form of `withFeedback`.
    public func withTarget(_ feedback: Feedback, _ body: () -> Void) {
        drawer.withTarget(feedback, body)
    }

    /// Make a full-canvas simulation field that evolves by `sim` each frame (see
    /// `SimField`/`Sim`): reaction-diffusion, Game of Life, other fields, or a kernel of
    /// your own (`Sim.shader`). Like `makeFeedback()`, it's **persistent**: create it once
    /// in `setup()` and store it. `scale` is the field's internal resolution as a fraction
    /// of the canvas; lower it for coarser features and chunkier cells. `edge` is what a
    /// cell on the border reads past the field (a torus by default, walls with `.clamped`;
    /// see `FieldEdge`), and `precision` how exactly the state keeps a number (`.float32`
    /// for a state that counts; see `LayerPrecision`).
    public func makeSimField(_ sim: Sim, scale: Double = 1, edge: FieldEdge = .wrapping,
                             precision: LayerPrecision = .float16) -> SimField {
        SimField(sim: sim, width: Int(width.rounded()), height: Int(height.rounded()),
                 scale: scale, drawer: drawer, edge: edge, precision: precision)
    }

    /// Make a simulation field of an explicit pixel size, rather than the canvas size.
    public func makeSimField(_ sim: Sim, width: Int, height: Int, scale: Double = 1,
                             edge: FieldEdge = .wrapping,
                             precision: LayerPrecision = .float16) -> SimField {
        SimField(sim: sim, width: width, height: height, scale: scale, drawer: drawer,
                 edge: edge, precision: precision)
    }

    /// Draw into `field` to seed or force its simulation: the marks land on the field's
    /// current state, which then evolves one step. What a mark means is per-sim (white
    /// = alive for Game of Life, injected chemical for reaction-diffusion, the mark's
    /// color as injected dye for a fluid). Composite the field onto the canvas with
    /// `drawImage(field.image, 0, 0)`. Scoped like `withTarget { }`; leave the block
    /// empty to let the field evolve untouched.
    ///
    /// `force` is the velocity impulse a `.fluid` field receives where the block's marks
    /// land — pass the brush's motion (the change in `mouseX`/`mouseY` since last frame)
    /// or an animated vector so the painted color swirls. The single-field sims ignore it.
    public func withField(_ field: SimField, force: Vector2 = .zero, _ body: () -> Void) {
        drawer.withField(field, force: force, body)
    }

    /// Apply `filter` to the whole finished frame, before it's shown: the quick
    /// way to bloom or blur everything without managing a layer. Call it in
    /// `draw()`; multiple calls chain in order.
    public func postProcess(_ filter: Filter) { drawer.postProcess(filter) }
    /// Tint every following `drawImage`: each texel is multiplied by `color`, so
    /// its RGB recolors the image and its alpha fades it. White at full alpha (the
    /// default) leaves the image unchanged. Like other state, it's saved and
    /// restored by `withState { }`.
    public func tint(_ color: Color) { drawer.tint(color) }
    /// How the pictures that follow are read when drawn larger than they are:
    /// `.linear` (the default) blends neighboring pixels, `.nearest` keeps each
    /// pixel a hard square, which is what pixel art, a low-resolution canvas,
    /// or a photo dithered to two levels want at several canvas pixels a cell.
    /// No enlarged copy is made; the GPU reads the picture that way, drawn flat,
    /// laid on points of space, or painted on a mesh. A picture drawn smaller
    /// than its pixels is blended under either. Drawing state beside `tint`,
    /// saved by `withState { }`. See `ImageSampling`.
    public func imageSampling(_ mode: ImageSampling) { drawer.imageSampling(mode) }
    /// Stop tinting images — draw them unchanged again (the default), undoing `tint(_:)`.
    public func noTint() { drawer.noTint() }
    /// Set the active text font for `drawText` to a bitmap (pixel-grid) font —
    /// `.builtIn` (Ollin's bundled Cozette pixel font), a loaded BDF/`.fnt`, or
    /// a sprite grid.
    public func textFont(_ font: BitmapFont) { drawer.textFont(font) }
    /// Set the active text font for `drawText` to an outline (vector `.ttf`/`.otf`)
    /// font — `OutlineFont(name:)`, `.system`, a file, or bundled data. One load
    /// draws at any `textSize`, and each glyph is a `Shape` (fill *and* stroke).
    /// The default font is `OutlineFont.systemMedium`, so text works with no setup.
    public func textFont(_ font: OutlineFont) { drawer.textFont(font) }
    /// Set the active text font for `drawText` to a stroke (single-line / plotter)
    /// font: `StrokeFont.builtIn` (Hershey Sans) or a loaded `.jhf`. Glyphs are
    /// open pen paths drawn with the current `stroke`; `fill` is ignored.
    public func textFont(_ font: StrokeFont) { drawer.textFont(font) }
    /// Set the rendered text height in points — the height one line of glyphs
    /// occupies on screen. Defaults to 24.
    public func textSize(_ size: Double) { drawer.textSize(size) }
    /// Set how `drawText` anchors text to its position: horizontal
    /// `.left`/`.center`/`.right` and vertical `.top`/`.middle`/`.baseline`/`.bottom`
    /// (default `.left`, `.baseline`). See `HorizontalTextAlign` / `VerticalTextAlign`.
    public func textAlign(_ horizontal: HorizontalTextAlign, _ vertical: VerticalTextAlign = .baseline) {
        drawer.textAlign(horizontal, vertical)
    }
    /// Set how outline text is rendered: `.outline` (default, per-glyph vector fill
    /// — takes `fill` *and* `stroke`) or `.atlas` (the SDF-atlas scale path for
    /// paragraphs and large glyph counts — far cheaper per glyph, still crisp under
    /// magnification, fill-only). A no-op for bitmap and stroke fonts. See `TextMode`.
    public func textMode(_ mode: TextMode) { drawer.textMode(mode) }
    /// Set the base direction a line of text runs in: `.automatic` (default, read
    /// from the text itself), `.leftToRight`, or `.rightToLeft`. It decides where
    /// the neutral characters (spaces, brackets, digits) land on a line that mixes
    /// scripts, and which end the line starts at. Outline fonts only, since bitmap
    /// and stroke fonts have no shaping engine. See `TextDirection`.
    public func textDirection(_ direction: TextDirection) { drawer.textDirection(direction) }
    /// Stretch wrapped text so it runs the full width of its box, both edges flush.
    ///
    /// Justification needs to know how far a line should run, and only the box form
    /// of `drawText` says that, so this applies to `drawText(_:in:)` and nothing
    /// else. The last line of each paragraph is left at its natural width, because
    /// it is short for a reason the box had nothing to do with. `textAlign` then
    /// says which way that last line sits.
    ///
    /// The system's layout engine decides where the extra room goes, which is what
    /// makes this work in any script: between the words in English, between the
    /// characters in Japanese. It works down a column as readily as across a line.
    ///
    /// ```swift
    /// textJustify()
    /// drawText(paragraph, in: Rectangle(x: 80, y: 80, width: 400, height: 600))
    /// ```
    public func textJustify(_ on: Bool = true) { drawer.textJustify(on) }
    /// Leave wrapped text at its natural width, the default. See `textJustify`.
    public func noTextJustify() { drawer.noTextJustify() }
    /// Let a full stop or comma at the end of a line sit past that end.
    ///
    /// Wrapping normally keeps every character inside the box. A stop may not open a
    /// line, so a stop that will not fit takes the character it follows to the next
    /// line with it. This lets that stop hang past the edge instead, which keeps the
    /// line full and the edge even. It is the Japanese ぶら下げ, and the same move
    /// Latin typesetters make to keep a margin looking straight.
    ///
    /// It applies where the wrap happens, so this is a `drawText(_:in:)` setting.
    /// The characters that may hang are the stops and the commas: `。`, `、`, their
    /// full-width and half-width forms, and the Latin `.` and `,`. A hung character
    /// does not count toward the line, so alignment and justification measure the
    /// rest of it.
    ///
    /// ```swift
    /// textHangingPunctuation()
    /// drawText(passage, in: box)
    /// ```
    public func textHangingPunctuation(_ on: Bool = true) { drawer.textHangingPunctuation(on) }
    /// Keep every character inside the box, the default. See `textHangingPunctuation`.
    public func noTextHangingPunctuation() { drawer.noTextHangingPunctuation() }
    /// Draw `string` at `(x, y)` using the active `textFont`/`textSize`/`textAlign`.
    /// How it paints follows the font kind: an **outline** (`.ttf`/`.otf`) font
    /// (the default, `OutlineFont.systemMedium`) takes `fill` *and* `stroke`; a
    /// **bitmap** font uses `fill` only (it ignores `stroke`); a **stroke**
    /// (single-line) font uses `stroke` only.
    /// `\n` starts a new line; text follows the transform stack (so it rotates/scales).
    public func drawText(_ string: String, _ x: Double, _ y: Double) {
        drawer.drawText(string, x, y)
    }
    /// Draw `string` anchored at `position`, the `Vector2` form of `drawText`.
    public func drawText(_ string: String, at position: Vector2) {
        drawer.drawText(string, position.x, position.y)
    }
    /// Draw `string` at `(x, y)` styled for this one call: any of `size`,
    /// `color`, and `align` that are given apply to this text alone, and the
    /// standing `textSize`/`textAlign`/`fill` state comes back untouched. The
    /// one-line label, replacing the four-call preamble:
    ///
    /// ```swift
    /// drawText("area", x, y, size: 17, color: ink, align: .center, .top)
    /// ```
    ///
    /// `color` paints the glyphs in exactly that color whatever the font kind
    /// (it sets the fill, or the stroke for a stroke font, and suppresses the
    /// outline decoration a standing `stroke` would add). `align` takes the
    /// same pair as `textAlign(_:_:)`, vertical defaulting to `.baseline`. An
    /// argument left out changes nothing, so the call composes with state set
    /// the usual way.
    public func drawText(_ string: String, _ x: Double, _ y: Double,
                         size: Double? = nil, color: Color? = nil,
                         align horizontal: HorizontalTextAlign? = nil, _ vertical: VerticalTextAlign? = nil) {
        drawer.drawText(string, x, y, size: size, color: color,
                        alignH: horizontal, alignV: horizontal == nil ? nil : (vertical ?? .baseline))
    }
    /// `drawText(_:_:_:size:color:align:_:)` anchored at `position`: the styled
    /// one-call label, in the `Vector2` form.
    ///
    /// ```swift
    /// drawText("Hello", at: center, size: 32, color: .white, align: .center, .middle)
    /// ```
    public func drawText(_ string: String, at position: Vector2,
                         size: Double? = nil, color: Color? = nil,
                         align horizontal: HorizontalTextAlign? = nil, _ vertical: VerticalTextAlign? = nil) {
        drawText(string, position.x, position.y,
                 size: size, color: color, align: horizontal, vertical)
    }
    /// The on-screen width of `string`'s widest line, in points, at the current
    /// `textFont`/`textSize` — for laying text out.
    public func textWidth(_ string: String) -> Double { drawer.textWidth(string) }
    /// The characters in `string` the current font cannot draw, in the order they
    /// appear. An **outline** font asks the whole system, so this is empty unless no
    /// installed face has the character at all (it then draws as a box rather than
    /// vanishing). A **bitmap** or **stroke** font has only the glyphs in its own
    /// file, and anything else advances the pen and draws nothing, so this is the
    /// way to find out before you draw.
    ///
    /// ```swift
    /// textFont(BitmapFont.builtIn)
    /// print(textMissingCharacters("日本語"))     // ["日", "本", "語"]
    /// ```
    public func textMissingCharacters(_ string: String) -> [Character] {
        drawer.textMissingCharacters(string)
    }
    /// The glyphs of `string` as vector `Shape`s positioned at `(x, y)` with the
    /// current `textFont`/`textSize`/`textAlign` — text as first-class geometry to
    /// fill, stroke, warp, sample, or animate. An outline font returns one `Shape`
    /// per glyph; a bitmap font returns its lit pixels as squares.
    public func textToShapes(_ string: String, _ x: Double, _ y: Double) -> [Shape] {
        drawer.textToShapes(string, x, y)
    }
    /// `textToShapes` anchored at `position` — the `Vector2` form.
    public func textToShapes(_ string: String, at position: Vector2) -> [Shape] {
        drawer.textToShapes(string, position.x, position.y)
    }
    /// Distance from the baseline to the top of the tallest glyphs, in points, at
    /// the current `textFont`/`textSize`.
    public func textAscent() -> Double { drawer.textAscent() }
    /// Distance from the baseline to the bottom of the lowest descenders, in
    /// points, at the current `textFont`/`textSize`.
    public func textDescent() -> Double { drawer.textDescent() }
    /// The baseline-to-baseline distance a new line advances by, in points, at the
    /// current `textFont`/`textSize`.
    public func textLeading() -> Double { drawer.textLeading() }
    /// The bounding box `string` occupies if drawn at `(x, y)` with the current
    /// text state (widest line by full block height).
    public func textBounds(_ string: String, _ x: Double, _ y: Double) -> Rectangle {
        drawer.textBounds(string, x, y)
    }
    /// `textBounds` anchored at `position` — the `Vector2` form.
    public func textBounds(_ string: String, at position: Vector2) -> Rectangle {
        drawer.textBounds(string, position.x, position.y)
    }
    /// Draw `string` wrapped into `rect`: words break at the box width and
    /// `textAlign` positions the block within the box. The default vertical
    /// alignment, `.baseline`, reads as `.top` in a box, so the block starts at
    /// the box's top edge. Explicit `\n`s start new paragraphs. Works for every
    /// font kind.
    public func drawText(_ string: String, in rect: Rectangle) {
        drawer.drawText(string, in: rect)
    }
    /// The wrapped box form, styled for this one call: any of `size`, `color`,
    /// and `align` that are given apply to this text alone (see
    /// `drawText(_:_:_:size:color:align:_:)`), and the standing state comes
    /// back untouched.
    public func drawText(_ string: String, in rect: Rectangle,
                         size: Double? = nil, color: Color? = nil,
                         align horizontal: HorizontalTextAlign? = nil, _ vertical: VerticalTextAlign? = nil) {
        drawer.withTextStyle(size: size, color: color,
                             alignH: horizontal,
                             alignV: horizontal == nil ? nil : (vertical ?? .baseline)) {
            drawer.drawText(string, in: rect)
        }
    }
    /// Draw `string` glyph by glyph, handing each glyph to `perGlyph` for its own
    /// transform or color before you stamp it with `TextGlyph.draw()`. Single line,
    /// using the current `textFont`/`textSize`/`textAlign`. Per-letter waves,
    /// rainbows, springs — effects with no single built-in call.
    public func drawText(_ string: String, _ x: Double, _ y: Double, perGlyph: (TextGlyph) -> Void) {
        drawer.drawText(string, x, y, perGlyph: perGlyph)
    }
    /// `drawText(perGlyph:)` anchored at `position` — the `Vector2` form.
    public func drawText(_ string: String, at position: Vector2, perGlyph: (TextGlyph) -> Void) {
        drawer.drawText(string, position.x, position.y, perGlyph: perGlyph)
    }
    /// Draw `string` with its glyphs following `path`: each glyph centered on the
    /// curve at its distance along the run (plus `offset`) and rotated to the
    /// tangent. Animate `offset` to flow the text along the path. Single line,
    /// takes `fill`/`stroke` like `drawText`.
    public func drawText(_ string: String, along path: Path, offset: Double = 0) {
        drawer.drawText(string, along: path, offset: offset)
    }
    public func translate(_ offset: Vector2) { drawer.translate(offset) }
    public func translate(_ x: Double, _ y: Double) { drawer.translate(Vector2(x, y)) }
    public func drawLine(_ a: Vector2, _ b: Vector2,
                         file: StaticString = #fileID, line: Int = #line, column: Int = #column) {
        markSite(file, line, column, .points([0, 1])); defer { clearSite() }
        drawer.drawLine(a, b)
    }
    public func drawLine(_ x1: Double, _ y1: Double, _ x2: Double, _ y2: Double,
                         file: StaticString = #fileID, line: Int = #line, column: Int = #column) {
        markSite(file, line, column, .scalars([0, 1, 2, 3])); defer { clearSite() }
        drawer.drawLine(Vector2(x1, y1), Vector2(x2, y2))
    }
    /// Draw a `LineSegment` from its `start` to its `end`.
    public func drawLine(_ segment: LineSegment) {
        drawer.drawLine(segment.start, segment.end)
    }
    /// Draw an arrow from one point to another: a stroked shaft ending in a
    /// solid triangular head whose tip is exactly `to`. The whole mark, head
    /// included, takes the current `stroke`, so one `stroke(...)` colors it;
    /// `strokeWeight` thickens the shaft and, left to themselves, the head
    /// measurements scale with it. A diagram's pointer, a vector field's
    /// glyph, a force made visible:
    ///
    /// ```swift
    /// stroke(.crimson)
    /// strokeWeight(3)
    /// drawArrow(from: center, to: mouse)
    /// drawArrow(from: p, to: p + v, headLength: 12)
    /// ```
    ///
    /// The head is an equal coat of the same ink (the shaft stops at its
    /// base), so translucent arrows layer cleanly.
    public func drawArrow(from a: Vector2, to b: Vector2,
                          headLength: Double? = nil, headWidth: Double? = nil) {
        drawer.drawArrow(from: a, to: b, headLength: headLength, headWidth: headWidth)
    }
    /// `drawArrow(from:to:)` with the two points as scalar coordinates.
    public func drawArrow(_ x1: Double, _ y1: Double, _ x2: Double, _ y2: Double,
                          headLength: Double? = nil, headWidth: Double? = nil,
                          file: StaticString = #fileID, line: Int = #line, column: Int = #column) {
        markSite(file, line, column, .scalars([0, 1, 2, 3])); defer { clearSite() }
        drawer.drawArrow(from: Vector2(x1, y1), to: Vector2(x2, y2),
                         headLength: headLength, headWidth: headWidth)
    }
    public func drawOrientedBox(_ a: Vector2, _ b: Vector2, thickness: Double,
                                file: StaticString = #fileID, line: Int = #line, column: Int = #column) {
        markSite(file, line, column, .points([0, 1])); defer { clearSite() }
        drawer.drawOrientedBox(a, b, thickness: thickness)
    }
    public func drawOrientedBox(_ x1: Double, _ y1: Double, _ x2: Double, _ y2: Double, thickness: Double,
                                file: StaticString = #fileID, line: Int = #line, column: Int = #column) {
        markSite(file, line, column, .scalars([0, 1, 2, 3])); defer { clearSite() }
        drawer.drawOrientedBox(x1, y1, x2, y2, thickness: thickness)
    }
    public func drawOrientedVesica(_ a: Vector2, _ b: Vector2, width: Double,
                                   file: StaticString = #fileID, line: Int = #line, column: Int = #column) {
        markSite(file, line, column, .points([0, 1])); defer { clearSite() }
        drawer.drawOrientedVesica(a, b, width: width)
    }
    public func drawOrientedVesica(_ x1: Double, _ y1: Double, _ x2: Double, _ y2: Double, width: Double,
                                   file: StaticString = #fileID, line: Int = #line, column: Int = #column) {
        markSite(file, line, column, .scalars([0, 1, 2, 3])); defer { clearSite() }
        drawer.drawOrientedVesica(x1, y1, x2, y2, width: width)
    }
    public func drawBezier(_ start: Vector2, _ control: Vector2, _ end: Vector2) {
        drawer.drawBezier(start, control, end)
    }
    public func drawBezier(_ x1: Double, _ y1: Double, _ cx: Double, _ cy: Double,
                           _ x2: Double, _ y2: Double) {
        drawer.drawBezier(x1, y1, cx, cy, x2, y2)
    }
    public func rotate(_ radians: Double) { drawer.rotate(radians) }
    public func scale(_ amount: Double) { drawer.scale(amount, amount) }
    public func scale(_ x: Double, _ y: Double) { drawer.scale(x, y) }

    /// Replicate everything drawn next into `folds` copies rotated evenly around
    /// the current origin (the kaleidoscope, or mandala, mode). Draw one wedge;
    /// the folds complete the picture. `mirrored: true` adds a reflected copy per
    /// fold (mirrored across the local x-axis), the classic kaleidoscope look.
    ///
    /// ```swift
    /// translate(width / 2, height / 2)   // fold around the canvas center
    /// symmetry(8, mirrored: true)
    /// drawCircle(240, 40, 30)            // appears 16 times
    /// ```
    ///
    /// The fold pivot and mirror axis are the origin and x-axis at this call, so
    /// `translate` first to place the center (and `rotate` to aim the mirror
    /// seam); transforms applied *after* compose inside every fold. Drawing
    /// state like `fill`: it persists until `noSymmetry()`, and `withState { }`
    /// restores it. Replication covers all 2D drawing (shapes, strokes, images,
    /// text, SDF fields) and applies to SVG export; 3D geometry and GPU
    /// particles are untouched.
    public func symmetry(_ folds: Int, mirrored: Bool = false) {
        drawer.symmetry(folds, mirrored: mirrored)
    }

    /// Stop replicating draw calls: back to drawing each one once (the default).
    public func noSymmetry() { drawer.noSymmetry() }

    // MARK: 3D transforms

    // The spatial siblings of the 2D `translate`/`rotate`/`scale` above: these move
    // 3D geometry (a point cloud) inside the active `camera`, in right-handed, y-up
    // world units, composing on a 4×4 model matrix that `withState` saves and restores
    // like the 2D one. They don't affect 2D drawing (shapes/images/text keep using the
    // 2D transform), so both stacks stay live in a 3D frame. A 2D-only sketch ignores
    // them. Set a `camera` first; the cloud is placed in the scene by the model matrix.

    /// Move subsequent 3D geometry by `offset` in world units.
    public func translate(_ offset: Vector3) { drawer.translate(offset) }
    /// Move subsequent 3D geometry by `(x, y, z)` in world units.
    public func translate(_ x: Double, _ y: Double, _ z: Double) { drawer.translate(x, y, z) }
    /// Rotate subsequent 3D geometry by `radians` about the world x-axis (right-handed).
    public func rotateX(_ radians: Double) { drawer.rotateX(radians) }
    /// Rotate subsequent 3D geometry by `radians` about the world y-axis (right-handed).
    public func rotateY(_ radians: Double) { drawer.rotateY(radians) }
    /// Rotate subsequent 3D geometry by `radians` about the world z-axis (right-handed).
    public func rotateZ(_ radians: Double) { drawer.rotateZ(radians) }
    /// Rotate subsequent 3D geometry by `radians` about an arbitrary `axis`.
    public func rotate(_ radians: Double, axis: Vector3) { drawer.rotate(radians, axis: axis) }
    /// Rotate subsequent 3D geometry by a whole turn: a body's `rotation`, or
    /// one composed from several.
    public func rotate(_ rotation: Rotation3D) {
        drawer.rotate(rotation.angle, axis: rotation.axis)
    }
    /// Scale subsequent 3D geometry per axis by `(x, y, z)`.
    public func scale(_ x: Double, _ y: Double, _ z: Double) { drawer.scale(x, y, z) }
    /// Scale subsequent 3D geometry by per-axis `factors`. Uniform scale is
    /// `scale(Vector3(s, s, s))`.
    public func scale(_ factors: Vector3) { drawer.scale(factors) }
    /// Compose an arbitrary 4x4 `matrix` onto subsequent 3D geometry, for a
    /// transform that arrives whole (a streamed body anchor, a joint pose) rather
    /// than as separate translate/rotate/scale steps. Composes like the calls
    /// above and is saved/restored by `withState`.
    public func transform(_ matrix: simd_float4x4) { drawer.transform(matrix) }

    public func pushState() { drawer.pushState() }
    public func popState() { drawer.popState() }

    /// Run `body` with the current transform and style saved, then restored.
    /// Prefer this scoped form over bare `pushState()`/`popState()`.
    public func withState(_ body: () -> Void) {
        drawer.pushState()
        defer { drawer.popState() }
        body()
    }

    /// `withState` with the placement built in: run `body` translated to
    /// `position`, turned by `rotation`, and scaled by `scale`, then restore
    /// everything. The one-line form of the most common scoped block:
    ///
    /// ```swift
    /// withState(at: p, rotation: a) { drawRect(center: .zero, width: 40, height: 8) }
    /// ```
    ///
    /// is the same as
    ///
    /// ```swift
    /// withState { translate(p); rotate(a); drawRect(…) }
    /// ```
    ///
    /// Inside the block the origin sits at `position`, so draw around `.zero`.
    /// The moves apply in the fixed order translate, rotate, scale; for any
    /// other order, write the block out.
    public func withState(at position: Vector2, rotation: Double = 0, scale: Double = 1,
                          _ body: () -> Void) {
        withState {
            translate(position)
            if rotation != 0 { rotate(rotation) }
            if scale != 1 { self.scale(scale) }
            body()
        }
    }

    /// `withState` placed in space: run `body` translated to `position`, then
    /// restore everything. The 3D sibling of `withState(at:rotation:scale:)`,
    /// for the place-and-draw block around a mesh:
    ///
    /// ```swift
    /// withState(at: Vector3(x, 0.5, z)) { drawBox(size: 1) }
    /// ```
    public func withState(at position: Vector3, _ body: () -> Void) {
        withState {
            translate(position)
            body()
        }
    }

    /// Run `body` with drawing confined to `shape`'s filled region, restoring the
    /// previous clip (and any drawing state the block changed, like `withState`)
    /// on exit. The region honors the shape's `winding` rule and is fixed where
    /// the current transform places it, like a drawn fill; nesting intersects
    /// regions. Everything drawn inside is clipped: fills, strokes, images, text,
    /// even 3D geometry, with the edge anti-aliased at MSAA resolution. Clipping
    /// is scoped to the current drawing surface, so a `layer { }` opened inside
    /// starts unclipped (clip inside the layer block instead).
    public func withClip(_ shape: Shape, _ body: () -> Void) {
        drawer.withClip(shape, body)
    }

    /// Run `body` with drawing confined to `rect`.
    public func withClip(_ rect: Rectangle, _ body: () -> Void) {
        drawer.withClip(Shape([
            Vector2(rect.x, rect.y),
            Vector2(rect.x + rect.width, rect.y),
            Vector2(rect.x + rect.width, rect.y + rect.height),
            Vector2(rect.x, rect.y + rect.height),
        ]), body)
    }

    /// Run `body` inside `rect` as if it were the whole canvas: drawing is
    /// clipped to it, and the coordinate system is remapped so `0...width` and
    /// `0...height` land on the box. That is how one window shows several
    /// parameterizations of the same piece at once.
    ///
    /// ```swift
    /// for (i, cell) in grid(columns: 3, rows: 2, padding: 40, gutter: 24).cells.enumerated() {
    ///     withViewBox(cell.frame) {
    ///         randomSeed(i)
    ///         drawThePiece()          // written as though it owned the window
    ///     }
    /// }
    /// ```
    ///
    /// `fit` says what happens when the box is not the canvas's shape, and means
    /// what it means for a picture (see ``ImageFit``): `.contain` puts the whole
    /// virtual canvas inside the box and leaves the box showing along two edges,
    /// `.cover` fills the box and crops what runs past it, `.stretch` squashes to
    /// fit exactly. A box of the canvas's own shape gets the same answer from all
    /// three.
    ///
    /// Two things are remapped for the block so the code inside needs no changes.
    /// `background(_:)` fills this box's virtual canvas rather than setting the
    /// frame's clear color, which belongs to every box at once. And the mouse
    /// arrives in the box's coordinates, so an interactive piece works in each
    /// box independently. Both are restored on the way out, and boxes nest.
    ///
    /// The canvas reported by `width` and `height` does not change, on purpose:
    /// the point is that the code inside believes it has the whole canvas.
    public func withViewBox(_ rect: Rectangle, fit: ImageFit = .contain,
                            _ body: () -> Void) {
        guard rect.width > 0, rect.height > 0, width > 0, height > 0 else { return }
        let canvas = Vector2(width, height)
        let placed: Rectangle
        switch fit {
        case .stretch: placed = rect
        case .contain: placed = Rectangle(fitting: canvas, in: rect)
        case .cover:   placed = Rectangle(covering: canvas, in: rect)
        }
        // Written straight into the properties, never through `setMouse`: that is
        // the runner's input path, so it logs a pointer event into a running take
        // and does nothing at all during a replay.
        let savedMouse = Vector2(mouseX, mouseY)
        mouseX = (savedMouse.x - placed.x) * width / placed.width
        mouseY = (savedMouse.y - placed.y) * height / placed.height
        drawer.viewBoxCanvases.append(canvas)
        defer {
            drawer.viewBoxCanvases.removeLast()
            mouseX = savedMouse.x
            mouseY = savedMouse.y
        }
        withClip(rect) {
            translate(placed.x, placed.y)
            scale(placed.width / width, placed.height / height)
            body()
        }
    }

    /// Hand the view of the canvas to whoever is watching: drag to pan, scroll
    /// to zoom. Call it once each `draw()`, before the drawing it should move.
    ///
    /// ```swift
    /// override func draw() {
    ///     background(.white)
    ///     viewControl()
    ///     drawTheWholePiece()      // now pannable and zoomable
    /// }
    /// ```
    ///
    /// The 2D counterpart of ``Sketch/cameraControl(target:radius:azimuth:elevation:fieldOfView:near:far:)``,
    /// and opt-in the same way: a sketch that never calls it never pays. What it
    /// leaves in force is a plain transform, so everything drawn after it moves
    /// together, and anything drawn *before* it stays put, which is where a
    /// fixed backdrop or a title belongs.
    ///
    /// `center` and `zoom` frame the opening view, and after the first call
    /// they are the view's home: passing the same values every frame changes
    /// nothing, so a constant framing never fights the dragging, and a value
    /// that changes (a `@Param` turned in the inspector, an edit on the live
    /// stage) glides the view there while the viewer has not dragged or
    /// scrolled it yet. Once they have, the view is theirs, a changed value
    /// moves only the home, and `resetView()` is what opens on the new one.
    /// The default opens on the whole canvas at its own size. `zoom` is how
    /// many screen pixels one canvas unit covers, and `range` bounds where the
    /// scroll wheel can take it.
    ///
    /// Neither gesture is damped, unlike the 3D camera: an orbit gains from a
    /// little inertia, and a flat plane under a finger does not. A drag moves
    /// the content exactly as far as the pointer went, and a zoom is anchored on
    /// the pointer, so the thing you are pointing at stays under it.
    ///
    /// The mouse is remapped into the coordinates now on screen for the rest of
    /// the frame, so `drawCircle(mouseX, mouseY, 20)` lands under the pointer at
    /// any zoom and hit-testing keeps working. The pointer itself is put back
    /// before the next frame. Read ``Sketch/viewCenter`` and ``Sketch/viewZoom``
    /// to see where the view is, and ``Sketch/resetView()`` to put it back.
    public func viewControl(center: Vector2? = nil, zoom: Double = 1,
                            in range: ClosedRange<Double> = 0.05...50) {
        let middle = Vector2(width / 2, height / 2)
        view2D.frame(center: center ?? middle, zoom: zoom)
        let pointer = Vector2(mouseX, mouseY)
        view2D.update(pointer: pointer, dragging: mouseIsPressed, scroll: scrollDeltaY,
                      pinch: pinchScale, canvasCenter: middle, range: range, dt: deltaTime)
        translate(middle)
        scale(view2D.zoom, view2D.zoom)
        translate(-view2D.center)
        // The rest of the frame reads the pointer where it is pointing, not where
        // it is on the glass. `performDraw` puts the real one back afterwards.
        let content = view2D.contentPoint(pointer, canvasCenter: middle)
        mouseX = content.x
        mouseY = content.y
    }

    /// The content point the middle of the canvas is looking at (see
    /// ``Sketch/viewControl(center:zoom:in:)``).
    public var viewCenter: Vector2 { view2D.center }

    /// How many screen pixels one canvas unit covers under the current view.
    public var viewZoom: Double { view2D.zoom }

    /// Forget where the viewer took the view, so the next `viewControl()` opens
    /// on the framing it is passed, the current home. The escape hatch behind a
    /// reset key.
    public func resetView() { view2D = View2D() }

    /// Run `body` with drawing confined to `circle`. The circle is flattened to a
    /// fine polygon for the clip (like the vector exporters), dense enough that
    /// the edge reads round at canvas resolution.
    public func withClip(_ circle: Circle, _ body: () -> Void) {
        let n = max(48, Int((circle.radius * 0.8).rounded(.up)))
        let points = (0..<n).map { k -> Vector2 in
            let a = 2 * Double.pi * Double(k) / Double(n)
            return circle.center + Vector2(cos(a) * circle.radius, sin(a) * circle.radius)
        }
        drawer.withClip(Shape(points), body)
    }

    // MARK: Runner plumbing (called by SketchRunner)

    func setCanvasSize(width: Double, height: Double) {
        self.width = width
        self.height = height
    }

    package func setMouse(x: Double, y: Double) {
        takeRecorder?.log(.pointer(x: x, y: y), at: frameCount)
        guard takePlayer == nil else { return }
        ingestMouse(x: x, y: y)
    }

    fileprivate func ingestMouse(x: Double, y: Double) {
        mouseX = x
        mouseY = y
    }

    /// The primary button from the view: the held state plus the
    /// once-per-press hooks.
    package func handleMouseButton(pressed: Bool) {
        takeRecorder?.log(.button(pressed: pressed), at: frameCount)
        guard takePlayer == nil else { return }
        ingestMouseButton(pressed: pressed)
    }

    fileprivate func ingestMouseButton(pressed: Bool) {
        mouseIsPressed = pressed
        if pressed { mousePressed() } else { mouseReleased() }
    }

    /// The held state alone, with no hooks: a host widget dragging the camera
    /// feeds the button state without a click the sketch should react to.
    func setMouseButtonState(_ pressed: Bool) {
        takeRecorder?.log(.buttonState(pressed: pressed), at: frameCount)
        guard takePlayer == nil else { return }
        mouseIsPressed = pressed
    }

    /// Where the run sits on the desk this frame. Pushed every frame rather
    /// than on a move, so a window being dragged is current in the frame that
    /// draws during the drag.
    func setPlacement(canvas: Rectangle?, screen: Rectangle?) {
        canvasOnScreen = canvas
        screenFrame = screen
    }

    /// Take this frame's headroom from the screen's reading of it. A screen
    /// reports what it grants to whatever on it asked for headroom, another
    /// app's window included, so a sketch that asked for none reads 1 rather
    /// than somebody else's grant, the same ceiling its frames are drawn under.
    func setDisplayHeadroom(fromScreen headroom: Double) {
        displayHeadroom = Double(colorOutput.ceiling(displayHeadroom: Float(headroom)))
    }

    func setRightMousePressed(_ pressed: Bool) {
        takeRecorder?.log(.rightButton(pressed: pressed), at: frameCount)
        guard takePlayer == nil else { return }
        rightMouseIsPressed = pressed
    }

    /// Record how hard the pointer is pressed, and whether the device measuring it
    /// can vary at all. `canVary` latches on: a session that has felt real pressure
    /// once keeps reporting the capability even between presses, when the platform
    /// has nothing to tell us.
    package func setPressure(_ amount: Double, canVary: Bool) {
        takeRecorder?.log(.pressure(amount: amount, canVary: canVary), at: frameCount)
        guard takePlayer == nil else { return }
        ingestPressure(amount, canVary: canVary)
    }

    fileprivate func ingestPressure(_ amount: Double, canVary: Bool) {
        pressure = min(max(amount, 0), 1)
        if canVary { pressureIsAvailable = true }
    }

    /// What the tablet says about the stylus, from the view or a replay. The
    /// lean's availability latches on the way pressure's does: a session that
    /// has seen a pen keeps offering the pen path, since a stylus lifted out of
    /// range would otherwise take it away mid-stroke.
    func setStylus(_ reading: Stylus) {
        takeRecorder?.log(.stylus(reading), at: frameCount)
        applyStylus(reading)
    }

    func applyStylus(_ reading: Stylus) {
        var kept = reading
        kept.tiltIsAvailable = reading.tiltIsAvailable || stylus.tiltIsAvailable
        stylus = kept
    }

    /// Scroll delivered between frames, summed here and surfaced as `scrollDeltaY`
    /// at the start of the next `advance()`, so no wheel movement is lost.
    private var pendingScroll: Double = 0

    /// Record scroll-wheel movement from the view and fire the per-event hook. The
    /// accumulated total becomes `scrollDeltaY` next frame; for the hook itself,
    /// `scrollDeltaY` carries this event's own movement (the documented contract;
    /// without it the hook would read the previous frame's total, usually 0),
    /// and `advance()` overwrites it with the frame total before `draw()` polls it.
    func handleScroll(deltaY: Double) {
        takeRecorder?.log(.scroll(deltaY: deltaY), at: frameCount)
        guard takePlayer == nil else { return }
        ingestScroll(deltaY: deltaY)
    }

    fileprivate func ingestScroll(deltaY: Double) {
        pendingScroll += deltaY
        scrollDeltaY = deltaY
        mouseScrolled()
    }

    /// Pinches and turns delivered between frames, gathered here and surfaced
    /// as `pinchScale` and `turnAngle` at the start of the next `advance()`,
    /// the way the scroll is.
    private var pendingPinch: Double = 1
    private var pendingTurn: Double = 0

    /// Record one pinch from the view (or the phone) and fire its hook. The
    /// factor is this event's own change of size; a factor at or below zero
    /// is no size at all, so it is held just above zero, and a factor that is
    /// not a number is dropped.
    package func handlePinch(by factor: Double) {
        guard factor.isFinite else { return }
        let factor = max(factor, 0.01)
        takeRecorder?.log(.pinch(scale: factor), at: frameCount)
        guard takePlayer == nil else { return }
        ingestPinch(scale: factor)
    }

    fileprivate func ingestPinch(scale factor: Double) {
        pendingPinch *= factor
        pinchScale = factor
        fingersPinched()
    }

    /// Record one two-finger turn from the view (or the phone), in radians,
    /// clockwise on the screen, and fire its hook.
    package func handleTurn(by radians: Double) {
        guard radians.isFinite else { return }
        takeRecorder?.log(.turn(angle: radians), at: frameCount)
        guard takePlayer == nil else { return }
        ingestTurn(angle: radians)
    }

    fileprivate func ingestTurn(angle radians: Double) {
        pendingTurn += radians
        turnAngle = radians
        fingersTurned()
    }

    /// Files dropped on the window from the view: the pointer moves to where
    /// they landed, the paths join the inbox, and the per-drop hook fires. A
    /// drop is live input outside a take: neither recorded nor replayed, so a
    /// replay still takes one.
    func handleDroppedFiles(_ paths: [String], at point: Vector2) {
        guard !paths.isEmpty else { return }
        ingestMouse(x: point.x, y: point.y)
        droppedFileInbox.append(contentsOf: paths)
        filesDropped()
    }

    /// Record the held modifier keys from the view.
    func setModifiers(_ mods: ModifierKeys) {
        takeRecorder?.log(.modifiers(mods), at: frameCount)
        guard takePlayer == nil else { return }
        modifiers = mods
    }

    /// Record a key event from the view and update the held-key set. The view
    /// passes exactly one of `character`/`code` (a printing key vs. a named one);
    /// the other is `nil`. Updates `key`/`keyCode`/`keyIsPressed`, then fires
    /// `keyPressed()`/`keyReleased()`.
    func handleKey(character: Character?, code: KeyCode?, pressed: Bool) {
        takeRecorder?.log(.key(character: character.map(String.init), code: code,
                               pressed: pressed), at: frameCount)
        guard takePlayer == nil else { return }
        ingestKey(character: character, code: code, pressed: pressed)
    }

    fileprivate func ingestKey(character: Character?, code: KeyCode?, pressed: Bool) {
        key = character
        keyCode = code
        let token: KeyToken? = character.map(KeyToken.character) ?? code.map(KeyToken.code)
        if let token {
            if pressed { pressedKeys.insert(token) } else { pressedKeys.remove(token) }
        }
        keyIsPressed = !pressedKeys.isEmpty
        if pressed { keyPressed() } else { keyReleased() }
    }

    /// Record text the input system typed (a character, a confirmed
    /// composition, Return as `"\n"`) and fire `textTyped()`.
    func handleTypedText(_ text: String) {
        guard !text.isEmpty else { return }
        takeRecorder?.log(.typed(text: text), at: frameCount)
        guard takePlayer == nil else { return }
        ingestTypedText(text)
    }

    fileprivate func ingestTypedText(_ text: String) {
        typedTextInbox += text
        textTyped()
    }

    /// Record what an input method is composing, empty once it confirms or
    /// lets go.
    func handleComposingText(_ text: String) {
        guard text != composingText else { return }
        takeRecorder?.log(.composing(text: text), at: frameCount)
        guard takePlayer == nil else { return }
        composingText = text
    }

    /// Drop all held keys — called when the canvas loses keyboard focus, so a key
    /// held while focus leaves (no `keyUp` is delivered then) doesn't stick down.
    func clearHeldKeys() {
        takeRecorder?.log(.keysCleared, at: frameCount)
        guard takePlayer == nil else { return }
        ingestClearHeldKeys()
    }

    fileprivate func ingestClearHeldKeys() {
        pressedKeys.removeAll()
        keyIsPressed = false
    }

    /// Route one replayed event through the same paths live input takes, so
    /// the state changes and the hooks fire exactly as when it was recorded.
    func ingest(_ event: Take.Event) {
        switch event {
        case .pointer(let x, let y):
            ingestMouse(x: x, y: y)
        case .button(let pressed):
            ingestMouseButton(pressed: pressed)
        case .buttonState(let pressed):
            mouseIsPressed = pressed
        case .rightButton(let pressed):
            rightMouseIsPressed = pressed
        case .stylus(let reading):
            applyStylus(reading)
        case .pressure(let amount, let canVary):
            ingestPressure(amount, canVary: canVary)
        case .scroll(let deltaY):
            ingestScroll(deltaY: deltaY)
        case .pinch(let factor):
            ingestPinch(scale: factor)
        case .turn(let radians):
            ingestTurn(angle: radians)
        case .modifiers(let mods):
            modifiers = mods
        case .key(let character, let code, let pressed):
            ingestKey(character: character.flatMap { $0.first }, code: code, pressed: pressed)
        case .keysCleared:
            ingestClearHeldKeys()
        case .typed(let text):
            ingestTypedText(text)
        case .composing(let text):
            composingText = text
        }
    }

    /// `appliesAutomation` is false for the one pass a hand edit under a held
    /// clock asks for: the parameters keep what the hand set, so the picture
    /// follows the inspector, and the next real pass (a scrub, a step, play)
    /// lets the tracks win again.
    func advance(time: Double, deltaTime: Double, frameRate: Double,
                 appliesAutomation: Bool = true) {
        var time = time, deltaTime = deltaTime, frameRate = frameRate
        // A replay overrides the caller's clock with the recorded one, after
        // applying the frame's recorded events and parameter changes; a recording
        // writes down whichever clock is about to apply. Every driver (the
        // live window, each export loop, the benchmark) funnels through here,
        // which is what lets one seam record and replay them all.
        if let takePlayer {
            (time, deltaTime, frameRate) = takePlayer.step(
                self, frame: frameCount,
                fallback: (time: time, deltaTime: deltaTime, frameRate: frameRate))
        }
        // A parameter written down over time is set here, before the recorder
        // samples the parameters, so a run recorded while an automation played
        // writes down the values the curves actually held.
        if appliesAutomation { automationPlayer?.apply(to: self, at: time) }
        // A cue fading in moves its parameters here, after the automation (a
        // track still wins its parameter every frame) and before the recorder
        // samples them, so a take written during a fade holds the fade.
        advanceCue(by: deltaTime)
        takeRecorder?.recordFrame(of: self, time: time, deltaTime: deltaTime,
                                  frameRate: frameRate)
        frameCount += 1
        // The first frame has no frame before it. Every export driver hands a
        // real `deltaTime` here, but the live window's first frame has none yet,
        // and `time - 0` puts the start of the clock *on* the crossing at zero
        // rather than before it, so `every(_:)` missed its first beat in the
        // window while firing it in every export of the same sketch. A nominal
        // frame stands in, the same one an export at 60 fps hands over, rather
        // than the smallest step there is: divided by a period, a subnormal
        // underflows to negative zero, which is not on the far side of anything.
        self.previousTime = frameCount > 1
            ? self.time
            : time - (deltaTime > 0 ? deltaTime : 1.0 / 60)
        self.time = time
        self.deltaTime = deltaTime
        self.frameRate = frameRate
        // The pointer the frame before this one saw, snapshotted here because
        // the window writes the mouse only when it moves: reading it now (after
        // the previous frame's in-draw remaps were unwound, before this frame's
        // apply) is what makes `mouse - previousMouse` a true per-frame delta.
        self.previousMouse = frameCount > 1 ? pointerAtLastAdvance : mouse
        pointerAtLastAdvance = mouse
        // Surface scroll accumulated since the last frame, then reset the collector
        // so this frame's wheel events are gathered for the next one (nothing lost).
        scrollDeltaY = pendingScroll
        pendingScroll = 0
        pinchScale = pendingPinch
        pendingPinch = 1
        turnAngle = pendingTurn
        pendingTurn = 0
        for value in collectAdvancingValues() {
            value.advance(by: deltaTime)
            value.advance(to: time)
        }
    }

    /// The `@Eased` / `@Smoothed` properties on this sketch, and every other
    /// advancing value it holds, collected once (the held set is fixed by the
    /// end of `setup()`) through `heldObjects(of:)`, then cached.
    private func collectAdvancingValues() -> [FrameAdvancing] {
        if let cached = advancingValues { return cached }
        let found = heldObjects(of: (any FrameAdvancing).self)
        advancingValues = found
        return found
    }

    func performDraw() {
        if !extensionsDidSetup {                 // run extension setup once, lazily
            extensionsDidSetup = true
            for e in extensions { e.setup(self) }
        }
        drawer.beginFrame()
        drawer.runsOnFixedClock = OllinApp.isExporting || takePlayer != nil
        // The GPU takes the clock as a 32-bit float, which runs out of precision
        // in a run measured in days, so an installation hands it one that starts
        // over (`shaderClock`); every other run passes `time` through unchanged.
        // The frame number truncates rather than traps: at 60 frames a second a
        // `UInt32` fills after a bit over two years, and a piece on a wall must
        // wrap rather than stop.
        drawer.setComputeFrame(resolution: SIMD2(Float(width), Float(height)),
                               mouse: SIMD2(Float(mouseX), Float(mouseY)),
                               time: Float(shaderClock), dt: Float(deltaTime),
                               frameCount: UInt32(truncatingIfNeeded: max(0, frameCount)))
        // A frame may put the mouse into coordinates of its own: `withViewBox`
        // does it for a block, `viewControl()` for the rest of the frame. The
        // pointer is put back here rather than by each of them, because the
        // runner only writes the mouse when it moves, so a remap left standing
        // would be applied again to itself on every still frame after it.
        let pointer = Vector2(mouseX, mouseY)
        defer {
            mouseX = pointer.x
            mouseY = pointer.y
        }
        for e in extensions { e.beforeDraw(self) }
        draw()
        for e in extensions { e.afterDraw(self) }   // before the render — can draw
        drawer.endFrame()
    }

    /// Fired after a frame renders, with its timing: by the runner after a
    /// live frame, with the smoothed numbers, and by the headless drives after
    /// every frame they render, with the export clock's rate and the frame's
    /// own times (`OllinApp.reportHeadlessFrame`).
    func runAfterFrame(_ info: FrameInfo) {
        for e in extensions { e.afterFrame(self, info) }
    }

    /// A GPU frame capture the sketch asked for (see `captureGPUFrame(to:)`),
    /// waiting for the runner to take it on the next frame. One at a time: a
    /// second request before the first is served replaces it.
    var pendingGPUCapture: URL?

    /// Take the pending capture request, if any, leaving none behind. The runner
    /// calls this once per frame.
    func takeGPUCaptureRequest() -> URL? {
        defer { pendingGPUCapture = nil }
        return pendingGPUCapture
    }

    /// The extensions that want a frame's pixels, as an image and as a texture.
    /// Taken once per frame before the frame is drawn, and the frame is handed
    /// to exactly these once the GPU has finished it, so an extension that
    /// changes its mind in between still gets the frame it asked for and never
    /// one it did not.
    struct RenderedFrameAskers {
        let image: [SketchExtension]
        let texture: [SketchExtension]
        var isEmpty: Bool { image.isEmpty && texture.isEmpty }
    }

    /// Ask every registered extension, once, whether it wants this frame's
    /// pixels. The runner reads this each frame, so an extension can arm and
    /// disarm between frames, and pays for the grab only when someone asked.
    func renderedFrameAskers() -> RenderedFrameAskers {
        RenderedFrameAskers(image: extensions.filter { $0.wantsRenderedFrame },
                            texture: extensions.filter { $0.wantsRenderedTexture })
    }

    /// Hand a finished frame to the extensions that asked for it: the image to
    /// the ones that wanted an image, the texture to the ones that wanted a
    /// texture. Fired by the runner once the GPU has finished the frame.
    func runFrameRendered(image: CGImage?, texture: MTLTexture?, to askers: RenderedFrameAskers) {
        if let image {
            for e in askers.image { e.frameRendered(self, image: image) }
        }
        if let texture {
            for e in askers.texture { e.frameRendered(self, texture: texture) }
        }
    }
}
