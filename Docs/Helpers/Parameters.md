#### <sup>[Ollin](../../README.md) → [Reference](../README.md) → [Helpers](./README.md) → `Parameters`</sup>

---

## Parameters

A `@Param` is a tunable parameter. Declare one on a sketch and read it like a normal property. The live host finds it and shows a control for it. So a value you would otherwise edit and recompile becomes one you adjust while the sketch runs. The control follows the property's type: a `Double` gets a slider, a `Bool` gets a toggle, and a `Color` gets a color well. You can also drive the same parameter from hardware, because an OSC address or a MIDI controller binds directly to it.

```swift
final class Pulse: Sketch {
    @Param(0...200) var radius = 120.0        // slider "Radius", from the name
    @Param("Speed", 0.1...4) var rate = 1.0   // explicit label
    @Param var filled = true                  // toggle

    override func draw() {
        background(.white)
        if filled { fill(.black) } else { noFill() }
        drawCircle(width / 2, height / 2, radius + sin(time * rate) * 40)
    }
}
```

A read of a number, an integer, or a switch costs what a stored property costs: under a nanosecond, so a loop may read one per vertex. A color, a vector, a palette, or a text value reads through a lock, about 40 nanoseconds on an M2, which a few reads a frame never show but a loop reading one for every vertex or every sample does. Read those into locals before such a loop starts:

```swift
final class Bands: Sketch {
    @Param(1...12) var turns = 3.0
    @Param var highlight = Color.white
    var colors = [Color](repeating: .black, count: 160_000)

    override func draw() {
        let highlight = self.highlight   // one locked read, not one per vertex
        for i in colors.indices {
            let t = Double(i) / Double(colors.count) * turns
            colors[i] = t - t.rounded(.down) < 0.1 ? highlight : .black
        }
    }
}
```

### Contents

- [The typed family](#family)
- [Groups, icons, and a description](#groups)
- [Show-rules: parameters that come and go](#show-rules)
- [Where the controls appear](#controls)
- [Saving what you turned](#saving)
- [Putting a parameter back](#reset)
- [Undoing a change](#undo)
- [Scrubbing values](#scrubbing)
- [Smoothing](#smoothing)
- [Driving a parameter from outside](#binding)
- [The parameter object](#param-object)

<a name="family"></a>

### The typed family

You declare every supported type the same way, and each one gets the matching inspector control:

| Property type | Control | Declaration |
| --- | --- | --- |
| `Double` | slider + value field | `@Param(0...200) var radius = 120.0` |
| `Int` | stepper (− value +) | `@Param(1...12) var rings = 5` |
| `Bool` | toggle | `@Param var filled = true` |
| enum (`ParamOption`) | pop-up menu | `@Param var style: Style = .dots` |
| `Color` | color well | `@Param var ink: Color = .black` |
| `Vector2` | paired x/y fields | `@Param(x: 0...1080, y: 0...1080) var anchor = Vector2(540, 540)` |
| `Vector3` | x/y/z fields | `@Param(x: -1...1, y: -1...1, z: 0...10) var eye = Vector3(0, 0, 5)` |
| `Rectangle` | x/y and w/h fields | `@Param(x: 0...1080, y: 0...1080, width: 10...1080, height: 10...1080) var region = …` |
| `Insets` | t/r/b/l fields | `@Param(0...200) var margins = Insets.all(40)` |
| `ClosedRange<Double>` | two-thumb slider + min/max fields | `@Param(in: 1...60) var sizes = 6.0...24.0` |
| `String` | text field | `@Param var caption = "hello"` |
| `Palette` | strip of swatches | `@Param var inks = Palette(.red, .white, .black)` |
| `Ramp` | gradient band with a handle per stop | `@Param var fade = Ramp([.black, .white])` |
| `ResponseCurve` | a graph whose points drag | `@Param var falloff = ResponseCurve([(0, 1), (0.5, 0.8), (1, 0)])` |
| `[Double]`, `[Int]` | a row of bars, one per value | `@Param(0...1) var accents = [1, 0.2, 0.6, 0.2]` |
| `Tempo` | slider in beats per minute | `@Param(60...160) var tempo: Tempo = 104` |
| `NoteLength` | pop-up menu of the named lengths | `@Param var length: NoteLength = .eighth` |
| `Easing` | pop-up menu of the named curves | `@Param var curve: Easing = .easeInOut` |
| `Environment` | pop-up menu of the twenty built-in environments | `@Param var surroundings = Environment.studio` |
| `ParamChoices` type | pop-up menu | `@Param var mood: LightingPreset = .standard` |

A numeric value is always clamped to its range, and the property's default is the starting value. The label comes from the property name, so `noiseScale` becomes "Noise Scale". When that label reads poorly, pass one explicitly as the first argument.

A `Double` can also take a `step:`. Every write then snaps to that increment, so the sketch reads exactly the values the slider offers:

```swift
@Param(0...1, step: 0.25) var mix = 0.5
```

An enum becomes a menu when it conforms to `ParamOption`. Declare it `CaseIterable` as well:

```swift
enum Style: String, CaseIterable, ParamOption { case dots, rings, meshLines }
@Param var style: Style = .dots
```

The menu shows the case names in humanized form, so `meshLines` reads as "Mesh Lines", and `optionLabel` overrides that wording. The saved selection is keyed on the case *name*. This means renaming a case loses a tuned choice, while reordering the cases is safe. Ollin's own mode enums already conform, so a mode parameter needs no declaration at all. `@Param var blend: BlendMode = .normal` gets its menu directly, and `StrokeCap`, `StrokeJoin`, `Colormap`, and `RenderQuality` do the same. A quality tier becomes a live control in the same way. `@Param var quality = RenderQuality.default` feeds `globalIlluminationQuality(quality)`, or the matching shadow, raymarch, and volumetric calls.

A type that is not an enum but has a fixed set of named built-in values gets a menu through `ParamChoices` instead. Provide `paramChoices`, a list of `(name, value)` pairs, and the inspector shows the humanized names. `LightingPreset`, `Material`, `Easing`, `Fog`, and `Environment` already conform, so `@Param var finish: Material = .glossy` puts the whole curated library on a menu and `@Param var surroundings = Environment.studio` the twenty built-in environments (an environment built another way, a `.sky(...)` or a built-in with `lightingOnly()` applied, is off that menu; keep the parameter on the plain built-in and apply the modifier where the sketch uses it). The menu finds the current selection through the type's `Equatable` conformance. That is why the parameterized `Material` helpers (`.glass(...)`, `.metal(...)`, `.skin(radius:)`) stay off the menu, because a menu needs fixed values. Pick the nearest built-in and adjust its parameters from there.

A long roster reads better folded. Give the type `paramChoiceGroups`, a list of titles with the names under each, and the menu shows one submenu per title:

```swift
struct Wood: ParamChoices, Equatable {
    let grain: Int
    static let pine = Wood(grain: 1), oak = Wood(grain: 2), redOak = Wood(grain: 3)

    static var paramChoices: [(name: String, value: Wood)] {
        [("pine", .pine), ("oak", .oak), ("redOak", .redOak)]
    }
    static var paramChoiceGroups: [(title: String, names: [String])] {
        [("Oak", ["oak", "redOak"])]
    }
}
```

Name each choice after the static member that holds it. A [save from the inspector](#saving) writes a choice into the sketch as that member, `.redOak`. Where a name cannot be the member, give the type `paramChoiceMembers`, which lists such names with what follows the type's dot. `NoteLength` does this for its dotted lengths, so the choice named `dottedQuarter` is written `.quarter.dotted`. A type of your own does the same:

```swift
struct Beat: ParamChoices, Equatable {
    let length: Double
    static let quarter = Beat(length: 1)
    var dotted: Beat { Beat(length: length * 1.5) }

    static var paramChoices: [(name: String, value: Beat)] {
        [("quarter", .quarter), ("dottedQuarter", .quarter.dotted)]
    }
    static var paramChoiceMembers: [String: String] {
        ["dottedQuarter": "quarter.dotted"]
    }
}
```

A choice no group names stays on the menu's first level, and a name the roster does not hold is ignored. Inside a submenu a choice drops the group's own word, so "Red Oak" under "Oak" reads "Red". The closed menu still shows the whole name, and the submenu that holds the current choice is checked. The segmented style shows every choice on one line and has no use for groups. A host of your own reads the grouping from `ParamControl.Menu`: `groups` is a list of `Group` values, each a title and the indices of its options, beside the flat `options` every host already reads.

The color well opens the system color panel, with its eyedropper, so you can tune a sketch's ink while it runs. That panel is one window the whole system shares, and it comes back wherever it was last left. If that is on top of the inspector, it is moved beside the window as it opens, so the row you are editing stays in view. Once it is up, it stays where you put it. The vector, rectangle, and insets forms take a range per field and clamp each field on its own. The min/max pair of a range parameter stays ordered inside its `in:` bounds. Drag the minimum past the maximum, and the maximum moves along with it.

#### Curves

A shaping curve is a value like any other, so a parameter can hold one. `@Param var curve: Easing = .easeInOut` gets a menu of every built-in curve, folded by family: Linear and Smoothstep stand on the first level, and each of the ten families (Sine, Quad, Cubic, and the rest) is a submenu of its ease-in, ease-out, and ease-in-out. The sketch calls the curve as usual:

```swift
@Param var spacing: Easing = .linear
// …
let r = radius * spacing(Double(i) / Double(rings - 1))
```

Each built-in curve carries its own name. The menu selects on that name, and a tuned choice is saved under it. The three friendly aliases are the cubic curves themselves, so `.easeInOut` reads on the menu as "Ease In Out Cubic". A curve you build from a closure (`Easing { t in t * t }`) is not on the menu. It equals itself and nothing else, so the row shows the first entry instead, and a reload restores that entry rather than your closure. Write a closure curve directly into the code that uses it, and keep the parameter for the named curves.

<a name="response-curve"></a>

#### A curve you shape

A [`ResponseCurve`](Animation.md#response-curve) parameter is a small graph of the curve with a dot on each of its points. It suits a falloff or a response you would rather shape by eye than by formula. The sketch reads it as a function from 0 to 1, the way it reads an `Easing`:

```swift
@Param(count: 2...8) var falloff = ResponseCurve([(0, 1), (0.3, 0.85), (0.7, 0.2), (1, 0)])

override func draw() {
    background(.white)
    noStroke()
    for ring in 0..<20 {
        let t = Double(ring) / 19
        fill(Color(white: 1 - falloff(t)))
        drawCircle(width / 2, height / 2, 400 * (1 - t))
    }
}
```

Drag a dot to move its point. A dot stops short of its neighbors, so the order the graph shows is the order the curve holds. A press away from every dot adds a point there, on the curve, and goes on dragging it. The `+` button adds one in the middle of the widest gap, again on the curve, so the shape does not move. The `−` button takes the selected point away. `in` and `out` beside the name are the selected point's place and height, and they scrub or take a typed number like any value box. `count:` sets how many points the curve may hold, which is where the two buttons stop. A curve given more points than that keeps both its ends and drops inner points from the end.

The line in the graph is drawn by asking the curve for its height across the box, so the row shows exactly what `falloff(t)` returns. Saving writes the points back as the pairs you would type (`ResponseCurve([(0, 1), (0.25, 0.9), (1, 0)])`), and `--param falloff=1@0,0.7@0.4,0@1` sets the curve for a run, each height at its place.

<a name="bars"></a>

#### A list of numbers as bars

A list of numbers is a row of bars, one per value: a step pattern, a weight for each ring, a level for each band. Every value is held to the range and snapped to `step:` when one is given. A list of whole numbers lands on whole steps.

```swift
@Param(0...1) var accents = [1, 0.2, 0.6, 0.2, 0.9, 0.2, 0.5, 0.1]
@Param(0...12) var notes = [0, 3, 7, 10]

override func draw() {
    let step = frameCount / 8 % accents.count
    background(.white)
    fill(.black)
    drawCircle(width / 2, height / 2, 100 + 300 * accents[step])
}
```

Drag across the bars to paint them. Each bar takes the height under the pointer, and a quick stroke that skips bars between two frames still paints the ones it skipped. A range that crosses zero, `-1...1`, grows its bars up and down from the zero line. The selected bar's number and value sit beside the name. A pattern of 8, 12, 16 bars or more has a small mark under every fourth bar, so it reads in beats.

The number of bars is the list's own, fixed by the declaration. A restored value with more numbers keeps its first ones. One with fewer keeps the list's values past its end, so a list lengthened in the source keeps the bars it was tuned to. Saving writes the list back as typed. Whole numbers stay whole while every value is whole, and a list written with a point keeps one on every value. `--param accents=1,0.2,0.6,0.2` sets it for a run.

Both kinds move smoothly between two values of the same length. A [cue](Cues.md) fade or a timeline key moves each bar of a list and each point of a curve. Two lists or two curves of different lengths hold until the next key. Over [OSC](../Integration/OSCQuery.md) a list is one address per bar and a curve one address per point. The [phone's remote surface](../Integration/Remote.md) paints the bars and drags the points by touch.

#### Palettes and gradients

A `Palette` parameter is a strip of blocks, one per color. A `Ramp` parameter is one blended band with a handle per stop. You edit both the same way. Click a block or a handle to select it, and the color well beside the label then edits that color. The `+` and `−` buttons add and remove a color, and `count:` sets the limits they stop at:

```swift
@Param(count: 2...8) var inks = Palette(.red, .white, .black)
@Param(count: 2...6) var fade = Ramp([.black, .white])
```

A palette's colors are spread evenly, so only their order matters. A ramp's handles drag along the band but never past their neighbors, so the order the strip shows is the order the ramp holds. The band is drawn by asking the ramp for the color at each step, not by fading between the stops. So what you see is the blend the sketch draws, in whatever color space the ramp mixes in. Editing a ramp's stops never changes that space.

A palette given more colors than `count:` allows drops the extra ones from the end. A palette shorter than the lower bound is left alone, because there is no color to invent. That lower bound only stops the remove button. The [Parameters example](../../Examples/Live/Parameters/Sketch.swift) has one of each.

#### Control styles

A few kinds take a `style:` when the default control is not the right fit:

```swift
@Param(1...100_000, style: .field) var iterations = 2000.0    // no track, just the value box
@Param(x: 0...1080, y: 0...1080, style: .pad) var anchor = …  // adds a draggable XY pad
@Param(in: 1...60, style: .field) var sizes = 6.0...24.0      // fields only, no two-thumb track
@Param(style: .segmented) var mode: Style = .dots             // every case visible at once
```

`.field` removes a numeric control's track. Use it for a precise quantity, or for a range too wide for a slider to resolve. The XY pad maps its square to the two ranges, with the top-left corner at both lower bounds. That matches the canvas origin, so dragging the dot feels like dragging on the canvas. A segmented control suits two to four short names. When the segments do not fit beside the label, the row wraps them into a full-width control underneath. Keep longer case lists on the default menu.

#### Your own types

`ParamValue` is public, so you can conform your own type. The conformance provides the clamp, the `ParamStored` round-trip, and the `ParamControl` the type edits with. The control must be one of the existing kinds, because the inspector takes no custom rows. So a custom type appears as a slider, a menu, fields, and so on. The conformance is a mapping from your type onto the closest built-in control. `ParamOption` covers the common case, which is any `CaseIterable` enum, and `ParamChoices` covers the named-catalog case. Both take almost no work. Write a full `ParamValue` conformance only when a wrapped scalar or compound type needs to be a parameter.

A full conformance names its constraints type, and the wrapper takes that payload under `constraints:`. An opacity held as a fraction maps onto the slider through the numeric constraints the framework already has, so its clamp is `Double`'s:

```swift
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

@Param(constraints: .init(range: 0...1)) var veil = Opacity(0.5)
@Param("Fade", constraints: .init(range: 0...1, step: 0.25)) var fade = Opacity(1)
```

A type that fits in 64 bits can also answer `bits(of:)` and `value(fromBits:)`, the pair `Double`, `Int`, and `Bool` answer, and its reads then skip the lock the way theirs do; the default for both is `nil`, which reads through the lock, and a type that answers one must answer the other.

The built-in constraint types are there to borrow: `ParamNumericConstraints` for anything on a slider or a stepper, `ParamRangeConstraints` for a two-thumb range (whose `outer` is the span the two thumbs move inside), `ParamVectorConstraints` and `ParamVector3Constraints` for a point, `ParamRectangleConstraints` for a rectangle or a set of insets, `ParamSwatchConstraints` for a palette or a ramp, and `ParamCurveConstraints(count:)` for a curve, whose `count` bounds its points. A list of numbers takes its element's own constraints: `Array.Constraints` is `ParamNumericConstraints` of the element, so the range and step apply to every value. Each carries the bounds its control needs and a `style` where the control has more than one shape (`ParamVectorStyle.fields` against `.pad`, for instance). A type whose `Constraints` is `Void` needs no payload, so `@Param var caption = Caption("hello")` is the whole declaration. The `constraints:` form is the primitive. To read `@Param(0...1)` for your type too, put a short initializer over it in an extension of `Param`, the way the built-in kinds do:

```swift
extension Param where Value == Opacity {
    convenience init(wrappedValue: Opacity, _ range: ClosedRange<Double>,
                     icon: String? = nil, group: ParamGroup? = nil, help: String? = nil) {
        self.init(wrappedValue: wrappedValue, constraints: .init(range: range),
                  icon: icon, group: group, help: help)
    }
}
```

From there your type is one more kind. The inspector shows the control the conformance chose, the value persists across reloads through its `ParamStored` payload, and `--param` reads text against that payload. Smoothing stays with `Double`. The save button writes the payload's literal into the file. It keeps a wrapper around that literal, so `Opacity(0.5)` comes back as `Opacity(0.75)`, and `.init(0.5)` as `.init(0.75)`. That holds only when the call holds what it is given: a type whose `init` turns 50 into a half has no known spelling for a new value, and is refused by name. A default of zero is refused the same way, since at zero a call that halves and one that keeps look alike; give the parameter another default and the save reads it. So is a default that wraps more than one plain value, which has no single place for the tuned one, and a type of your own that edits as a color well or a pair of fields, since the save could only write the framework's `Color` or `Vector2` over it.

<a name="groups"></a>

### Groups, icons, and a description

Every form takes an optional `icon:`, `group:`, and `help:`:

```swift
@Param(10...375, icon: "circle.dashed", group: "Rings") var radius = 175.0
@Param(1...12, icon: "circle.grid.2x2", group: "Rings") var rings = 5
@Param(0...4, icon: "speedometer", group: "Motion",
       help: "How fast the rings breathe, in cycles a second.") var speed = 1.0
```

`group:` names an inspector section. Each group renders as its own titled card, in the order the groups first appear in the sketch. Parameters without a group come first, under the default "Parameters" header. `icon:` is an SF Symbol name shown at the start of the row. Rows without an icon stay aligned with the others when a card mixes both.

`help:` is a sentence about the parameter: what it is, its unit, where its value came from. The inspector shows it when the pointer rests on the row's label, so the explanation lives where the value is tuned. A label the row had to trim shows the whole name first, then the sentence. `--list-params` prints the sentence under the parameter's row, and a [web page](../Output/Web.md#parameters-as-controls) sets it as the label's tooltip. A parameter without one shows nothing.

#### Folded groups

A sketch with many parameters usually has a few that are useful but not needed at first glance. Declare their group `.folded`, and it becomes a disclosure section that starts closed. The everyday parameters then all stay visible:

```swift
@Param(0...30, group: .folded("Advanced")) var jitter = 0.0
@Param(-2...2, group: .folded("Advanced")) var orbit = 0.0
```

One `.folded` member folds the whole group, so the other members can keep the plain spelling (a `ParamGroup` carries the `name` and whether it `isFolded`). Click the header to open or close the group. The hosts remember that state per sketch, so a group you opened is open the next time that sketch runs. The default (unnamed) group cannot fold. Folding is display only. A parameter behind a closed header still holds, persists, and restores its value. OSC or MIDI keep driving it, exactly as they drive a hidden row.

<a name="show-rules"></a>

### Show-rules: parameters that come and go

A sketch with many parameters often has some that only matter while another parameter turns them on. A toon band count means nothing outside toon shading, and a glass thickness does nothing at transmission zero. A show-rule hides such a row until it matters. Set the rule in `setup()`, and reach both parameters through `$`:

```swift
override func setup() {
    $toonBands.show(when: $shading) { $0 == .toon }
    $thickness.show(when: $transmission) { $0 > 0 }
}
```

The rule reads the other parameter's current value, and the inspector re-checks it while the sketch runs. Turn transmission up and the thickness row appears. Turn it back to zero and the row goes away. A group whose rows are all hidden drops its whole card, so a mode switch can swap entire sections in and out.

Hiding is display only. A hidden parameter still holds its value, persists it across reloads, restores it, and keeps following an OSC or MIDI binding. Calling `show(when:_:)` again replaces the rule, and a parameter without a rule always shows. The [Materials Explorer example](../../Examples/3D/Materials/Explorer/Sketch.swift) uses show-rules across its whole panel, with one rule for each dependent finish scalar.

<a name="controls"></a>

### Where the controls appear

Under the live-reload host (`swift run OllinLive path/to/Sketch.swift`), every `@Param` is a control in the inspector sidebar. Tuned values survive a reload. When you save the file and the sketch hot-swaps, the host re-applies the values you set. So a parameter does not snap back to its default mid-session. If an edit changes a property's *type*, the stale tuned value is dropped and the newly written default takes effect.

A standalone run of an example shows the same controls in the inspector panel, under View ▸ Show Inspector (⌘/). The examples gallery shows them in its right sidebar.

Headless export never opens an inspector, so a render uses the defaults written in code, or the values `--param` gives on the command line. Once a tuned value is right, [save it into the declaration](#saving).

<a name="saving"></a>

### Saving what you turned

A tuned value lives in the running process, so it is gone when you quit the host. The **Save parameters to Sketch.swift** button under the rows writes it into the file instead. Each value you changed goes into the `@Param` line that declared it (a look you want to come back to *during* a run is a [cue](./Cues.md), saved from the card under the rows and called back over a fade):

```swift
@Param(0...200) var radius = 120.0            // before, and after the save:
@Param(0...200) var radius = 86.5             // your file, one number newer
```

Only the parameters you moved are written. A parameter nobody touched keeps whatever the file says, so editing a default by hand still takes effect. Everything around the value stays as you wrote it. The attribute, the range, the label, the spacing, and a comment at the end of the line all survive. The value is the only text that changes, because the file is scanned rather than written out again.

A value that lists several things keeps its layout while its length holds. A list of numbers, a palette, and a curve are changed item by item, so the lines they are spread over and the notes beside the items stay. Add or remove an item, and the whole value is written again on one line. A value that goes on past its first line (`Color.red` with `.withAlpha(0.5)` on the next) is one value, and the whole of it is replaced.

Some parameters cannot be written, and the lines under the button name each one with its reason. They stay until you turn a value or put one back, since after that they describe values that are no longer the ones showing. A default the sketch computes has no literal value to replace:

```swift
@Param(0...900) var radius = side / 3    // "radius is set to side / 3, so there is no value to replace."
```

The same answer covers a default that names another value (`houseRadius`) and one that is arithmetic (`600.0 / 2`), on one line or carried onto the next. A parameter declared in another file is named as one this file does not declare. Write the default as a literal value if you want the save to reach that parameter.

A save writes only what it can read in full, and refuses the rest by name. That covers a call around more than one value (`Tempo(120, beatsPerBar: 3)`), a choice that is not on its menu, and a default of a type of your own that the value cannot be written as. It also covers a declaration that is not the one the sketch was built from: if you have retyped a parameter, given it another range, or reworded its line since the sketch on screen was compiled, the value the sketch holds may not be what the new line means, so the save leaves that line alone until the sketch has been rebuilt from it. A value made by running a block of code (`{ … }()`) is worked out too. If the file holds an `@Param` line the scanner cannot read, nothing in that file is written, and the line under the button gives its line number. The same goes for code with a string, a comment, or a bracket left open, which is what the performance host's code can be while you are typing in it: there is no telling where anything ends, so the save waits until it is closed.

A few details matter here. A number is written as the number the sketch held, with every digit it needs to read back as the same value, so the file draws what was on screen. A value you set by hand is short all the same, because the inspector's controls land on short values. A slider, a dragged box, a ramp's stop, a curve's point, and a painted bar all move in steps finer than a pointer can place. A typed number is the number you typed, every digit of it, though its box shows six figures. A picked color lands on four decimals a channel. A value that arrived from somewhere else (a fader, a message, a cue in mid fade) is written with all its digits. A whole default stays whole as long as the value is whole, and a fraction is always written as a `Double`: with its decimal point, or with an exponent when it is very small or very large (`1e-05`). A range whose upper end is below zero is written with room around its dots (`-5.0 ... -2.0`), which Swift needs. A menu choice is written as the member that holds it, behind the path you wrote in front of it (`.rings`, `Style.rings`, `Sketch.Style.rings`). Brackets around a value stay where they are, and the value inside them is what changes. A parameter with `smoothing:` is written as the value it is heading for, not the one it is passing through.

In the live host the button writes the file, and the sketch keeps running. Nothing is reloaded, because the sketch on screen already holds every value that was written. The clock, the canvas, and the variation carry on, and the file is the truth from then on: **Reset** goes to the saved value, and the next reload reads it from the text. One case still reloads. A save made while the file has changed under the sketch, or while a rebuild is on its way, is followed by the reload that was coming anyway. A sketch opened through a symbolic link has its own file written, and the link stays a link. The file keeps its permissions, and a file marked read-only is left alone and named. In the [performance host](../Tools/LiveCoding.md) it writes into the code on the stage instead, and ⌘S still decides what reaches the disk. There too the sketch is left running, and the next ⌘↩ reads the saved lines as the sketch's own, so it [carries the run on](../Tools/LiveCoding.md#what-the-edit-changed) rather than starting over. This is the same mechanism as [dragging a shape](../Tools/DragToEdit.md), applied to a property's default rather than to a draw call's arguments.

<a name="reset"></a>

### Putting a parameter back

A parameter you turned shows a small dot after its name. Click the dot, or right-click the row and choose **Reset**, and the value goes back to what its `@Param` line declares. **Reset all** beside the save button puts every parameter back, and a group's card offers its own **Reset** once one of its rows is turned. The sketch keeps running: nothing is reloaded and `setup()` does not run again, so the clock, the seed, and an accumulating canvas carry on, and a value that only `setup()` read keeps what `setup()` built from it. A smoothed parameter jumps rather than glides, as it does on a reload. A parameter on a [timeline](../Tools/Timeline.md) track goes back for one frame and then follows its track again.

A reset also forgets the value as tuned. The dot leaves, the save button skips the parameter, and the next reload takes the file's value, so a default you then edit by hand is read. After a [save](#saving) the line declares the saved value, so that is where a reset goes.

From code, `resetParameters()` puts every parameter back (`resetParameters(named: ["radius", "speed"])` a chosen few), and a live host is told, so its tuned record follows. `$radius.reset()` puts one parameter back without telling anyone: under a live host its dot stays, and the value it went back to is the one the next reload carries. `$radius.declaredValue` reads what the line gives it, clamped to the range like any other value. It moves when a live host saves the parameter's value into the line, and back again if that save is undone. The [remote surface](../Integration/Remote.md) offers the same **Reset all** from the phone.

<a name="undo"></a>

### Undoing a change

Every change made by hand in the inspector can be undone. Press ⌘Z, or choose Edit ▸ Undo, to put the last value back, and ⇧⌘Z to bring it forward again. The Edit menu names the step, as in "Undo Change Radius".

One gesture is one step. A drag across a slider passes through many values, and undo takes the whole drag back at once. A number typed into a box is one step from its first key to Return, however slowly you type it. A held arrow key or **+** button is one step too. A drag that ends where it began leaves no step at all.

Undo puts back the row's dot along with its value. If the change you undo was the first one to that parameter, the dot leaves and the save button skips the parameter again (unless the line has changed since, by a save or by your own edit of its default, as below). A **Reset** is a single step, whether it was one row, a group, or everything, and undoing it brings back the values and their dots.

A step names its parameter, so it survives a reload. Save the file, let the sketch hot-swap, and ⌘Z still puts the earlier value back. A step for a parameter the sketch no longer declares does nothing.

Undo and a save know about each other. Undo a change you have since saved, and the old value comes back with its dot: the file now says the saved value, so the old one is yours again to keep or to save. The same holds when you edited the default in the file yourself and the sketch reloaded. Redo goes back to the value the file says, and the dot leaves. In the performance host a save into the code is itself a step on the same list. Undo it and the text goes back, and a parameter that still holds the saved value gets its dot again. Typing over a saved value is never taken for an undo.

Undo has three limits. Only changes made by hand in the inspector are steps, so a value moved by a fader, a cue, or a [timeline](../Tools/Timeline.md) track is not one, and the timeline panel keeps its own undo for keys. A parameter with `smoothing:` jumps on an undo rather than gliding, as it does on a reset. And the steps belong to the window: in the [performance host](../Tools/LiveCoding.md) they share one list with the typing in the code editor, in the order things happened.

<a name="scrubbing"></a>

### Scrubbing values

Every numeric value box scrubs. Drag horizontally across it to change the value, as professional inspectors do. A drag about a sidebar's width covers the whole range, even a count from 0 to 10,000. A whole number with a short range moves a step every eight points. Hold **Option** while dragging for a fine adjustment at a tenth of the speed. Hold **Shift** to step on round marks at the same speed. In a box from 10 to 375 the marks fall every 10, and from 0 to 1 every 0.1. Shift leaves four to forty marks across the range, so it steps through the range rather than running to an end. A plain click starts typing instead.

While you type in a box, the **up and down arrows** step it to the next mark. A mark is the declared step, or a tenth of Shift's mark in a box with no step. Shift takes Shift's marks, and Option a tenth again where the box has no step to keep. An arrow starts from the number you have typed so far, so typing 12 and pressing up gives 13. A whole number's **−** and **+** buttons repeat while you hold them. What you type stays as you typed it until you press Return or Tab, or click away. Only then is it clamped to the range. Meanwhile, a number already inside the range shows on the canvas as you type. In a box that runs from 10 to 30, typing 20 shows 20, never 10 after the first key. **Escape** puts back the value you started from. A click on the inspector's empty surface ends the typing. The slider, the box, and the scrub all drive the same parameter.

A box shows a value without trailing zeros or a thousands separator: `175`, `0.25`, `25000`. A drag lands on round values, so a slider leaves `2.4` rather than a long fraction. The save button writes the same digits the box shows.

<a name="smoothing"></a>

### Smoothing

```swift
@Param(20...400, smoothing: .eased(0.3)) var radius = 120.0   // 0.3s glide
@Param(0...1, smoothing: .smoothed) var mix = 0.5             // adaptive 1€ filter
```

Pass a `smoothing:` and the parameter glides to each new value instead of jumping. `.eased(duration, curve:)` glides over a fixed time along an [`Easing`](../Helpers/Animation.md#easing) curve, so the glide always takes the same time. `.smoothed(minCutoff:beta:)` runs the value through the [1€ filter](../Helpers/Animation.md#smoothed). The filter stays steady while the parameter rests, and it responds faster as the parameter moves. That usually feels better when you move a control on live hardware.

The smoothing lives on the parameter, so every source gets it. A MIDI fader, an OSC message, and a drag of the inspector slider all glide the same way. The sketch advances the glide each frame on its own, as `@Eased` and `@Smoothed` do. Smoothing applies only to `Double` parameters, and the other kinds switch instantly.

<a name="binding"></a>

### Driving a parameter from outside

An [OSCQuery](../Integration/OSCQuery.md) server goes one step further than a binding. It publishes every parameter as a tree a control app browses, so the app builds a control per parameter with the right range, and nobody types an address.

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="../../Guide/Images/42-ControlsAndSignals/BindingFlow-dark.jpg">
  <img src="../../Guide/Images/42-ControlsAndSignals/BindingFlow.jpg" alt="A diagram of three boxes, a MIDI knob, an OSC message, and the inspector slider, with arrows converging on one @Param box, and one arrow onward to a dial labeled: the sketch reads radius" width="680">
</picture>

The projected value (`$radius`) is the parameter object itself, and it is what the integration libraries bind to:

```swift
osc.bind("/radius", to: $radius)            // an OSC address (OllinOSC)
midi.bind(controlChange: 7, to: $radius)    // a MIDI CC knob (OllinMIDI)
midi.bindPitchBend(to: $lean)               // the pitch wheel, its rest at the midpoint
```

Each incoming value is mapped into the parameter's range and assigned, so a bound parameter updates on its own as messages arrive. The inspector control, the binding, and plain assignment in code all drive the same value, and the most recent write wins. Bindings target `Double` parameters. The `from:` input ranges and the other details are on the [OSC](../Integration/OSC.md#binding-to-a-param) and [MIDI](../Integration/MIDI.md#binding-to-a-param) pages.

A parameter is safe to read and write from any thread. The inspector drives it from the main thread, while an OSC or MIDI callback writes from its own queue.

<a name="param-object"></a>

### The parameter object

`$radius` has two more members:

```swift
$radius.jump(to: 200)   // jump straight there, skipping any smoothing glide
$radius.range       // the declared bounds (Double and Int parameters)
```

Assignment sets a new target, and the parameter glides to it when it is smoothed. `jump(to:)` lands immediately. The live host puts your tuned values back the same way across a reload, because gliding in from the default would look wrong there. What comes back is the value the parameter held when the reload came. So a parameter you turned and a fader then moved returns where the fader left it, which is also the value a save writes.

You can also sweep a parameter offline. `--export-sweep` renders a proof sheet along one parameter's range, with one tile per value. Every tile uses the same seed, so the parameter is the only thing that changes across the sheet. A seed keeps the meaning it has on the [Variations](../Core/Variations.md) page, where it is the sketch's identity. A sweep is a tuning tool. It shows on one sheet the values you would otherwise reach by dragging the inspector control:

```sh
swift run --package-path Examples Example-Live-Parameters --export-sweep sweep.png --sweep-param radius --from 40 --to 360
```

The full flag list is on the [Export](../Output/Export.md#contact-sheets-proofing-a-variation-space) page, and `OllinApp.contactSheet(of:sweeping:values:seed:)` is the code form. In code, you can name the parameter by its handle, `sweeping: \.$radius`, which the compiler checks.

You can also set a parameter from the command line, on any export path and on a standalone window:

```sh
swift run --package-path Examples Example-Live-Parameters --export keeper.png --param radius=40 --param paper=#101018
```

`--param name=value` can repeat. The value is read against the parameter's own kind. You can pass a color, a vector, a menu choice, or a swatch strip as easily as a number. The value is on the parameter before the canvas is sized and before `setup()` runs. So a `canvasSize` that reads a parameter takes the run's size, and anything built in `setup()` from it reads the run's value. It is applied again after `setup()`, so a `setup()` that sets the parameter itself does not undo it. Both passes go through the same `restore` path described below. Every export writes its parameter values into the file's recipe, so this flag is how a frame re-renders from the recipe it carries. The kinds and their spellings are on the [Export](../Output/Export.md#setting-a-parameter-for-the-run) page.

`--list-params` beside any sketch says what there is to set. Every parameter with its kind, what it accepts, and what it holds, each value in the spelling the flag reads back. See [Checking the machine](../Tools/Doctor.md#what-the-sketch-itself-declares).

To build your own control surface, call `parameters()`. It returns the sketch's parameters as `[ParamHandle]`. Each handle carries a stable `name` key, a display `label`, the `icon`, `group`, and `help` metadata, and the type-erased `param`. Its `control` describes the matching UI: the kind, the ranges, the options, and live get/set closures. `stored` and `restore(_:)` round-trip the value through the small `ParamStored` payload the hosts persist, and `restore(_:)` answers whether the payload was taken (one of another kind is ignored and answers `false`). The live host builds its inspector from exactly this, and most sketches never call it.

A parameter can also follow a curve instead of your hand on a control. An [`Automation`](../Core/Automation.md) writes a parameter's values down over time, and the sketch sets the parameter each frame from that track of keys. It is the same parameter, directed rather than tuned, and any export renders it exactly as the track sets it.

The [Parameters example](../../Examples/Live/Parameters/Sketch.swift) is the worked demo. It shows a spread of the typed family in three groups driving a ring pattern, and it is made for `swift run OllinLive Examples/Live/Parameters/Sketch.swift`.
