#### <sup>[Ollin](../../README.md) → [Reference](../README.md) → [Drawing](./README.md) → `Accumulation`</sup>

---

## Accumulation

By default Ollin clears the canvas at the start of every frame. That means `draw()` paints a fresh picture each time, and motion is the default. `noClear()` turns the clearing off, so the canvas becomes a **persistent surface** that survives across frames. Drawing then *piles up* over time instead of starting blank. Use it for long-exposure stills and paint-on-canvas sketches, and pair it with [`blendMode(.add)`](../Drawing/Drawing.md#blendmode) for light that keeps arriving.

A pile only ever grows. Some pictures should *converge* as samples arrive instead, which is the light-accumulation ("sandpainting") look. Those want the running **mean**, the sum divided by the number of passes. `makeAccumulator()` keeps that mean for you. This page covers both.

<img src="../../Guide/Images/19-LayersAndEffects/Sandpainting.jpg" alt="Golden streamlines built from hundreds of thousands of faint accumulated dots, swirling around eddies like polished wood grain made of light" width="560">

### Contents

- [noClear](#noclear) - stop clearing the canvas each frame
- [background as the reset](#reset) - wipe the accumulated canvas
- [clearEachFrame](#cleareachframe) - return to the default
- [Accumulator](#accumulator) - a layer that keeps a running mean, so light converges
- [Notes](#notes)

<a id="noclear"></a>
### noClear()

```swift
noClear(precision: LayerPrecision = .float32)
```

Stop clearing the canvas each frame. From this point on, every frame draws on top of the accumulated result of all the frames before it. Most sketches call it once in `setup()`.

```swift
override func setup() {
    background(.black)   // the one base wipe, the canvas starts here
    noClear()            // then accumulate forever
}

override func draw() {
    blendMode(.add)                 // sum marks as light
    fill(Color(white: 1, alpha: 0.05))
    noStroke()
    drawCircle(random(width), random(height), 3)   // one faint dot per frame, piling up
}
```

Your `draw()` still records only that frame's *new* marks, because the geometry resets every frame as usual. What persists is the rendered canvas those marks accumulate onto.

Pair it with `blendMode(.add)` for the classic look. Each mark then adds a little light, so dense regions glow toward white while sparse ones hold a dim tint. Ollin blends in linear light, so the sum is physically correct. See the `Rendering/Accumulation` example, where slow pens leave faint traces that deepen where they cross again.

<a id="kept-frame"></a>
**A frame of a kept canvas is drawn like any other frame.** Its layers are filled, its solids are sorted by depth, and its lights and shadows are worked out. The one difference is where the canvas's own drawing lands: on top of what the frames before left. A layer drawn onto the canvas with `drawImage` joins the pile like any other mark. That holds for every kind of layer: a [render target](./Effects.md#withtarget), a [feedback layer](./Effects.md#feedback), a filtered or combined layer, a generated pattern, an [accumulator](#accumulator), and a field.

The pile is a picture, so it has no depth of its own. A solid covers the solids behind it that the same frame drew. It lies over everything kept from earlier frames, wherever those stood in space.

Some steps work on the finished frame, after the canvas's own drawing. They are a [`postProcess`](./Effects.md#postprocess) filter, the [overlay](./Effects.md#withoverlay), [depth of field](../3D/3D.md#depth-of-field), and [motion blur](../3D/3D.md#motion-blur). The [lens flare](../3D/LensFlare.md), the scattering under a skin material, and a [volume](../3D/Volumes.md) are three more. On a kept canvas each of them is shown and never kept. So a bloom over a long exposure glows with the light kept so far and never feeds on its own glow. To keep a volume on the pile, draw it into a layer and draw the layer.

A step that reads depth reads this frame's, and whatever this frame did not draw over counts as far away. A step that draws the scene again for itself draws this frame's solids over the background color, without the pile. [Glass](../3D/3D.md#scene-through-glass) does that for what lies behind a pane.

Three steps rebuild a frame that is drawn whole every time. They are [temporal anti-aliasing](../3D/3D.md#temporal-antialiasing), [temporal upscaling](../3D/3D.md#temporal-upscaling), and [frame interpolation](../3D/3D.md#frame-interpolation). A kept canvas is drawn once and added to, so they do nothing there. Where one of them would have run, a note in the console says so. A [`--path-traced`](../Output/PathTraced.md) export leaves a kept canvas to the ordinary renderer for the same reason.

`precision` is how many bits the canvas keeps per channel. Single precision, the default, keeps about seven digits, and a kept canvas needs them for two reasons. A long exposure of very faint marks keeps adding: in half float a mark stops counting once it is under about a thousandth of what the pixel already holds, and the pile levels off short of its true brightness. And a fade keeps its rate: a half float is stored cut off, never rounded, so a see-through wash painted over the canvas each frame takes a little more than it asks for.

`.float16` is the canvas at half the memory. The kept surface holds every sample of the multisampling, so single precision is 45 MB more than half float at 1080 and four times that at 2160. A very large export of a piece that does not need the digits can ask for it:

```swift
override func setup() {
    noClear(precision: .float16)     // half the memory; a long faint exposure levels off
}
```

<a id="reset"></a>
### background as the reset

While the canvas accumulates, [`background(_:)`](../Drawing/Drawing.md#background) wipes it to that color. That is how you reset a long exposure or start a new pass. Call it on the frame you want to clear:

```swift
override func draw() {
    if frameCount % 600 == 0 { background(.black) }   // wipe every 10s at 60fps
    // …accumulate…
}
```

Omit it entirely and the canvas accumulates without bound. Call it every frame and you are back to clearing each frame, which draws onto a fresh canvas every time.

<a id="cleareachframe"></a>
### clearEachFrame()

Return to the default and clear the canvas at the start of every frame. This undoes `noClear()`, and a later `noClear()` starts a new pile.

```swift
clearEachFrame()
```

<a id="accumulator"></a>
### Accumulator

An `Accumulator` is a layer that keeps the running **mean** of everything drawn into it, frame after frame. A `noClear` canvas holds a sum that only grows. An accumulator holds the sum *and* the number of passes, and gives back their ratio. A picture built from faint random samples then settles toward the picture those samples describe. That is how the depth-of-field look converges. Each frame scatters another pass of a million points. The grain falls with the square root of the passes: the average of a thousand passes is about thirty times less grainy than one pass, at the same brightness.

```swift
var light: Accumulator!

override func setup() { light = makeAccumulator() }        // make once, store it

override func draw() {
    background(.black)
    withAccumulator(light, passes: 4) {                    // this frame's samples
        blendMode(.add)
        drawParticles(samples, count: count, style: .light, maxSize: 1)
    }
    drawImage(light.developed(exposure: 30, ground: Color(hex: 0x151010)).image, 0, 0)
}
```

- `withAccumulator(_:passes:_:)` draws one pass of samples into the layer and adds it into the sum. The layer is a transient surface that the renderer clears every frame. A block that draws several passes' worth of samples declares that with `passes:`, so the mean divides by the right count. A count below one is taken as one, since what the block draws joins the sum either way, and a count past 16,777,216 as that many. Set `blendMode(.add)` inside the block so the samples sum as light, and draw particles with [`style: .light`](./DepthOfField.md#light), the radiometric deposit.
- `light.image` is the mean as an `Image`, in linear light. `light.sum` is the raw sum in single-precision float, and `light.passes` is the count, for a shader that divides on its own. The count is of the passes in the sum: a frame the window drew and could not show (it had no surface to give that refresh) is taken back out when the next frame is drawn.
- `light.developed(exposure:ground:)` prints the mean through [`Filter.develop`](./DepthOfField.md#develop). The mean is scaled by `exposure`, rolled off through the Reinhard curve, and laid on `ground`. That ground is added after the curve, as a display color. `light.filtered(_:)` runs any other filter over the mean, and `light.combined(with:_:)` makes the mean the base of a [`Combine`](./Effects.md#combined). `layer.combined(with: light, op)` makes it the second input.
- `light.reset()` starts the average over. Call it when the scene, the camera, or the lens moved, because the samples drawn before no longer describe the picture. It means the same anywhere in `draw()`: the frame it is called in starts the fresh mean, and that frame's pass is its first whether the block comes after the call or came before it. From the frame it is called in, `image` and `sum` hold nothing but what that frame's block adds: on a frame that adds no pass they are empty, and a print made with `developed` shows its ground. Before an accumulator's first block there is nothing to print yet, and `developed` draws nothing. `LineSpray` calls it for you.
- The sum lives in single-precision float whatever the layer's other settings are. A value that only grows then keeps every bit that half float would drop. The mean is served in half float, like any layer. An accumulator is **persistent**, the way `Feedback` is, so make it once in `setup()` and hold it.
- A frame's pass of nothing but `.light` particles is drawn in single precision too, because one pass can pile thousands of faint samples onto one pixel, and half float stops adding a sample once the pixel holds one to two thousand times what it brings. That pass needs no multisampling, since a light particle's coverage is its own, so it is also cheaper than a multisampled one. Anything else in the block, a shape or an image beside the particles, puts the pass in half float with multisampling, the way every layer is drawn.
- `makeAccumulator(precision: .float32)` draws that multisampled pass in single precision too. Ask for it when one pass piles thousands of faint shapes onto a pixel. Five thousand squares of one ten-thousandth each should leave a half. A half-float pass leaves an eighth, because it stops adding at 1,250 times a square. The single-precision pass keeps every square, at twice the memory. On a GPU that cannot multisample a single-precision layer, the pass stays half float.

Exposure is a print setting. It scales the mean once the mean has converged, so changing it does not restart the average. See the `Rendering/DepthOfField` example, and [Depth of field from light](./DepthOfField.md) for the lens built on top.

<a id="notes"></a>
### Notes

- **A pile brightens, but a mean converges.** A static scene drawn additively onto a `noClear` canvas keeps getting brighter until it saturates to white. That happens because the surface holds a sum, whatever the tone map does afterward. Keep such a scene moving, with a slow rotation, drifting particles, or a sweep. Light then flows across the canvas and reaches a steady glow. The other option is an [`Accumulator`](#accumulator). Its picture is the sum *divided by the passes*, so it settles at the same brightness however long it runs.
- **Float precision.** The accumulation surface composites in linear single precision. A faint sample, well below 1/255, adds up instead of quantizing away, and light can build past full brightness. Use [`toneMap(_:)`](../Drawing/HDR.md) to roll that built-up light off smoothly rather than clipping it. An accumulator keeps its own sum in single precision, and one made with `makeAccumulator(precision: .float32)` draws each pass in it too.
- **What half float costs a kept canvas.** `noClear(precision: .float16)` halves the canvas's memory, and gives up two things. A sample stops counting once it falls under roughly one part in a thousand of what the pixel already holds, so a long exposure of faint strokes stops brightening. And a fade runs fast, because a half float is stored cut off, never rounded: measured on an M2, a 2% black wash leaves a mark 3.4% darker than it should be after a hundred frames, and a 0.1% wash 31% darker after a thousand. A trail that fades to black hides that. A slow fade, or a canvas washed toward a light color, shows it: the canvas settles short of the color.
- **Window resizing resets it.** The persistent surface is sized to the window, so resizing reallocates it and starts the accumulation over.
- **Export works the same way.** The headless still (`--export --frame N`) drives the accumulation across frames just like the live window. The sequence, video, and GIF exports do the same. What you export therefore matches what you see.
