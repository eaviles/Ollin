#### <sup>[Ollin](../../README.md) → [Reference](../README.md) → [Drawing](./README.md) → `Depth of field from light`</sup>

---

## Depth of field from light

A blurred photograph is not a sharp picture with a blur on top. It is many rays of light that each landed in a slightly different place, because they passed through the lens out of focus. Ollin can render a picture the same way. Draw a scene as millions of faint points. Move every point to a random spot in a ball, and let the ball grow with the point's distance from the plane of focus. Then add all the points up as light. Lines on the focal plane stay sharp, and the rest softens into bokeh. There is no blur filter. The blur comes from where the light fell.

`LineSpray` is that technique as one call. It is built from four smaller features that you can also use on their own. They are the `.light` particle style, the `Accumulator`, the `Bokeh` lens value, and the `develop` filter that prints the result.

<img src="../Images/RingSphere.jpg" alt="A sphere made of a hundred and fifty rings of latitude seen through a real lens: the rim on the lit side crisp and bright, the far side dissolved into pale fog, and a burst of light at the center where short spokes pile up" width="680">

### Contents

- [LineSpray](#linespray) - lines of light through a lens, converging over frames
- [Bokeh](#bokeh) - the lens
- [Accumulator](#accumulator) - the running mean under it
- [The light particle style](#light) - particles that deposit light for an additive sum
- [develop](#develop) - printing accumulated light
- [Building your own](#own) - the same pipeline from the compute primitives
- [Notes](#notes)

<a id="linespray"></a>
### LineSpray

Give a `LineSpray` an array of `SprayLine`s once, in `setup()`. Then draw it every frame while a camera is set:

```swift
var spray: LineSpray!

override func setup() {
    var lines: [SprayLine] = []
    for i in 0 ..< 400 {
        let a = Vector3(random(-5, 5), random(-5, 5), random(-5, 5))
        let b = a + Vector3(random(-1, 1), random(-1, 1), random(-1, 1))
        lines.append(SprayLine(from: a, to: b, color: .white, intensity: 0.5))
    }
    spray = makeLineSpray(lines, sampling: .byLength(pointsPerPass: 50_000), passesPerFrame: 5)
    spray.bokeh = Bokeh(focalDistance: 20, strength: 0.08, minSize: 0.02)
}

override func draw() {
    background(.black)
    camera(.orbiting(target: .zero, radius: 20, azimuth: 0.4, elevation: 0.3, fieldOfView: .pi / 8))
    drawLineSpray(spray)
    drawImage(spray.developed(exposure: 400, ground: Color(hex: 0x151010)).image, 0, 0)
}
```

Each frame, `drawLineSpray` scatters `passesPerFrame` passes of points along the lines on the GPU, and adds them into a running mean. A pass spreads a line's points evenly along it. With `n` points the line is `n` equal pieces, and each point lands somewhere inside its own piece, at a new place every pass. Ollin then moves that spot to another spot inside the bokeh ball around it, and projects it through the sketch's `Camera3D`. The mean converges as passes add up, so the longer the sketch runs, the smoother the bokeh gets. When you change the camera, the lens, the lines, or the point size, the average restarts on its own. It restarts because the samples drawn before no longer describe the picture. `spray.passes` tells you how far it has converged.

A `SprayLine` is a segment with light at each end and a weight. Name the light as it is, or as a tone and a brightness:

```swift
SprayLine(from: a, to: b, light: radiance, weight: 1)                                 // linear RGB, per pass
SprayLine(from: a, to: b, color: .orange, endColor: .white, intensity: 2, weight: 1)  // a tone times a brightness
```

- `light` and `endLight` are linear RGB radiance emitted per pass, `SIMD3<Double>`, with no ceiling, so a line can be brighter than white. A scene that works out its light in linear units, a diffuse term times a tint, hands the numbers over unchanged.
- `color` and `endColor` are sRGB tones and `intensity` and `endIntensity` linear multipliers. The initializer converts them on the way in, `color.linearRGB × intensity`, so the two forms meet exactly: a white line at intensity 0.4 is the line whose light is 0.4 in every channel.
- A line's light per pass is its `light`, however many points draw it. Every point carries its share of that light. This keeps the exposure the same under either sampling mode. A line whose ends differ lays down the average of `light` and `endLight`, since its points carry the blend between them.
- `light` is the whole segment's, not a brightness per unit of it. Length never enters the exposure: a meter-long line and a millimeter-long one at the same `light` lay down the same light per pass. A scene that works in light per unit length multiplies by its own extent before handing the number over. A line whose ends are the same point puts every sample in one place, which is how a dot is drawn.
- `sampling` picks how a pass divides its points among the lines. `.byLength(pointsPerPass:)` gives every line points in proportion to its length times its `weight`, and never fewer than one. So a long line is drawn as densely as a short one. `.perLine(n)` gives every line `n` points, or the share of `n` its `weight` names: a line at weight 0.5 draws half of them, rounded and never fewer than one, and `n` is the most any line draws. A line's light is the same whatever its count, so a lower weight only makes it grainier as it converges. That is how a faint line asks for fewer points, and a weight that changes every frame rebuilds nothing.
- A line with no light at either end gets no points at all, under either sampling, so a scene that pads its line list with dark pieces (a fixed number of pieces per feature, some of which clip to nothing) costs what its lit pieces cost. Under `.byLength` the dark lines take no part in the sharing, so the lit ones divide the whole pass. A scene that goes dark still adds its passes, of no light, so its picture fades to dark rather than holding the last one. So does a scene handed over with nothing in it.
- Under `.perLine(n)` every primitive gets up to `n` points, a quad as much as a line, by the same `weight` rule. Under `.byLength(pointsPerPass:)` the quads draw from a **pool of their own**, shared by area times `weight`, because a length and an area are not the same units and one budget split between them would mean nothing: the number is the same one, spent twice.
- A scene of dots wants `.perLine(n)`. Under `.byLength` a share is the length times the `weight`, so a dot's share is zero however heavy it is. It falls to the floor of one point a pass. Its light is still right, since that one point carries all of it, but it fills in far more slowly than a line does. Where every line is a dot there is no length to share out, and each gets one point whatever `pointsPerPass` says.
- `pointSize` is the diameter that each sample's light spreads over, in canvas points. The total light is the same at any size, so a larger size softens the grain without changing the exposure. The default of 1 is a one-pixel point, which is the cheapest to draw. It is always a size above zero, and `passesPerFrame` is always at least one, whatever they are set to.
- `spray.setQuads(_:)` puts **surfaces** in the same spray. A `SprayQuad` is the parallelogram two edges span from a corner, sampled over its area rather than along a length, so a scene can be made of faces instead of a wireframe of one. Lines and quads scatter into the same accumulator in the same pass and print together: one picture, not two. A pass fills a quad evenly too. The quad is cut into as many cells of one area as it has points, in rows that follow its shape, and each cell holds one point.
- A quad's `light` is the **whole quad's**, exactly as a line's is. Scaling a quad spreads the same light over more surface rather than making it brighter, so a scene that works in light per unit area multiplies by its own extent on the way in.
- `bokeh.aperture` is the **shape light scatters through**, which is what a point too far from focus turns into. `.round` is the default and the ball every picture was made with before there was a choice. `.blades(6)` is an iris of six straight blades, the hexagonal sparkle a real camera draws; `.blades(count:rotation:)` turns it, counterclockwise on the canvas. Fewer than three blades reads round, since there is no shape to scatter in.
- A bladed iris is drawn the way the camera's other lenses draw it. The polygon has the area of the circle a round opening of the same `strength` reaches, so the blade count changes a highlight's shape and not its light or the area it covers. Unturned, a light past the plane of focus has the middle of an edge on its left, so three blades point a corner to the right. A light nearer than the plane of focus is turned half around, as a lens turns it. `depthOfField()` and a traced export draw the same iris the same way round. Take a perspective camera and a spray focused at the camera's focus distance, with `power` at 1, `minSize` at 0, and no `focusRange` on the canvas blur. A `strength` of the camera's `aperture` divided by that distance then draws the iris the same size, up to that blur's `maxBlur`.
- `.picture(_:)` takes any `Image` as the aperture instead, read across the hole: where the picture is dark, no light passes. One number is read from each texel, its red channel, so draw the hole in white or gray. It is read as light: a file's gray of 128 passes 0.22 of the light, the gray it is when the picture is drawn. A light past the plane of focus takes the picture's shape the way the picture is drawn, its top at the top. A light nearer than the plane of focus takes it turned half around. That covers an iris a sketch **drew** for itself and one it **loaded**, since a render target's `image` and a decoded file are the same thing here. A drawn one is a layer like any other: make it once, draw it every frame it is read (a layer no block opened this frame is empty, and an empty opening passes no light), and it is read as it was drawn this frame. Naming the same layer again every frame leaves the average alone, and a new layer every frame would restart it. When what a sketch draws into the layer changes, call `spray.reset()`, since the spray cannot see into a layer. Ollin bundles no masks.

```swift
spray.bokeh.aperture = .blades(6)                       // hexagonal sparkles
spray.bokeh.aperture = .blades(count: 5, rotation: .pi / 10)

// Or drawn. The layer is made once, in setup():
iris = makeRenderTarget(width: 128, height: 128)

// and drawn in draw(), every frame the spray reads it:
withTarget(iris) {
    background(.black)
    fill(.white)
    drawPolygon((0 ..< 7).map { i in
        let a = Double(i) / 7 * .tau
        return Vector2(64 + cos(a) * 56, 64 + sin(a) * 56)
    })
}
spray.bokeh.aperture = .picture(iris.image)
```

- An aperture moves **where** a sample lands, never **how much** light it carries. A hexagon, a triangle and the round ball print the same total light; what changes is the shape it is spread into. A mask is the exception by its nature, since what it darkens does not pass.
- A flat aperture spreads a little wider than the round one at the same `strength`. The ball is a volume, so its projection crowds the middle, while a hole is flat and even across itself. Blades also scatter in the aperture's own plane rather than through a ball, so they carry no depth jitter.
- `spray.picture` is an `Image` the quads read. Each quad's `pictureBounds` names the patch of it that belongs to that quad, in `0...1`, and the quad's light is multiplied by what it finds there, so a photograph or a sheet of glyphs becomes an object made of light for the lens to throw out of focus. The texels are read as light, the units a quad's own `light` is in and what the picture shows when it is drawn. A file's colors are decoded on the way, so its gray of 128 is 0.22 of white. A patch reads its own texels and none of its neighbor's on a sheet. The read is held half a texel inside the patch's edges, as [part of a picture](Images.md#part-of-a-picture) drawn with `drawImage` is, so a patch thinner than a texel reads its middle. A quad with no `pictureBounds` reads nothing and stands on its light alone, and so does every quad while the spray has no picture. Setting another picture restarts the average, and so does writing a pixel of the one it has. A layer is read as drawn this frame; when what a sketch draws into it changes, call `spray.reset()`, since the spray cannot see into a layer.
- `spray.lines` and `spray.quads` are the scene as it was last given, for reading back what a sketch put in.
- `spray.image` is the running mean as an `Image` in linear light, for when you would rather print it yourself.
- `spray.setLines(_:)` swaps in a new scene and restarts the average. It is built to be called every frame. The same lines again cost one comparison of the two lists and leave the average alone, which is what lets a sketch that rebuilds its scene each draw converge under `--settle`. Lines that moved restart it, and while the layout holds no buffer is made on the GPU: the records are rewritten into a ring of buffers the frames in flight are not reading. Under `.perLine` the layout holds while the number of lines does, whatever their weights or how many are dark, because a pass is the lit lines' points end to end and needs no table. Under `.byLength` a table names each point's line, so a scene whose shares round differently, or whose lines go dark or light, rebuilds it. Under `.byLength` that is every frame for a scene whose lines stretch or whose surfaces change size, since the shares move with the lengths, and a rebuild writes one entry for every point of a pass. It is a small cost beside scattering the points, and a scene that only turns never pays it, since its lengths hold. The points themselves are kept from frame to frame with room to drift, so a total that moves by a few points makes no new buffer.

```swift
spray.setQuads([
    SprayQuad(corner: Vector3(-2, -1, 0), edge1: Vector3(4, 0, 0), edge2: Vector3(0, 0, 4),
              color: .white, intensity: 0.4),                      // a lit floor
    SprayQuad(corner: Vector3(-1, 0, 1), edge1: Vector3(2, 0, 0), edge2: Vector3(0, 2, 0),
              light: SIMD3(repeating: 1),
              pictureBounds: Rectangle(x: 0, y: 0, width: 1, height: 1)),   // a picture, defocused
])
spray.picture = try? Image(resource: "poster", withExtension: "jpg", in: .module)
```

The `Rendering/LineSpray` example draws a whole scene through it, with the camera, the lens, and the print settings as parameters.

<a id="bokeh"></a>
### Bokeh

`Bokeh` describes the lens as a value:

```swift
Bokeh(focalDistance: 49, strength: 0.095, minSize: 0.015, power: 1, attenuation: 0)
```

- `focalDistance` is the distance from the camera to the plane of focus, along the view axis, in world units.
- `strength` is the ball's radius per unit of defocus, so it acts as the aperture. Every sample scatters inside a ball of radius `strength × defocus^power`, where `defocus` is the sample's distance from the focal plane. At a `strength` of 0 nothing blurs with distance, and every sample still scatters in the `minSize` ball. With both at 0 the lens is a pinhole.
- `minSize` is the smallest ball. It gives a line that is exactly in focus some width, rather than a hairline.
- `power` is the exponent applied to the defocus before it is scaled. A `power` of 1 grows the blur in proportion to distance. A `power` of 1.5 keeps the region near focus sharper and lets far things blur faster.
- `attenuation` fades light with distance from the focal plane. Each sample is multiplied by `exp(-attenuation × defocus)`.

Each of the five is zero or above. A value below zero, or one that is not a number, is zero, whether it is given to the initializer or set afterward. A line's and a quad's `weight` follow the same rule.

<a id="accumulator"></a>
### Accumulator

An `Accumulator` is a layer that keeps the running **mean** of everything drawn into it, frame after frame. The mean is what makes a picture built from faint samples converge instead of growing brighter without end. It is documented with the rest of [accumulation](./Accumulation.md#accumulator). `LineSpray` owns one as `spray.accumulator`. The [DepthOfField](../../Examples/Rendering/DepthOfField/Sketch.swift) example drives one directly.

<a id="light"></a>
### The light particle style

`drawParticles(_:style: .light)` draws a particle buffer as light rather than ink:

```swift
withAccumulator(light, passes: 4) {
    blendMode(.add)
    drawParticles(samples, style: .light)
}
```

- Coverage is the plain area ramp, so a particle deposits `color × alpha × area` wherever it lands. The deposit is exactly linear in the particle's size. It is the same whether the particle falls on a pixel's center or on its corner. The default `.marks` style instead remaps coverage to perceptual alpha. That is right for ink over a light ground, but wrong for a sum of light. In a sum of light it lifts a dot on a corner to more than twice the light of a dot on a center.
- `color` is read as linear radiance, not as an sRGB tone. If you want to write a tone in the kernel, convert it with `srgbToLinear`.
- A particle at or under one pixel takes a cheap path. Its quad is a single texel, so a million one-pixel points cost a million fragments rather than twenty-five million. The deposit is continuous across the one-pixel boundary, so a size that is animated through that boundary never steps in brightness.
- Inside an accumulator block that holds nothing else, the pass is single-sample and in single precision. A particle at or under one pixel then spreads its light over the four pixels around it in bilinear shares, which add up to all of it wherever it falls. A dot in focus keeps its whole light at any point count, and it lands where it falls rather than on the nearest pixel.
- A particle of size 0 draws nothing and costs nothing past its vertex, which is how a kernel marks a slot it has no light for.
- To deposit a point's whole light into its pixel, put the radiance in `color` and set `alpha = 4 / (π × size²)`. The disc's area then cancels out, and the pixel receives the radiance itself.
- **Name the largest size when you know it.** `drawParticles(buffer, style: .light, maxSize: 1)` says that no particle in the buffer is wider than one point. Each particle is then drawn as one vertex, a point primitive, instead of a quad of four, and the vertex work is most of what millions of sub-pixel points cost, so a spray draws in about half the time on the same pixels. `LineSpray` names its own `pointSize` for you. A particle wider than the named size is clipped to it, so name the largest. Past 511 texels a particle keeps the quad (a canvas point is one texel at canvas size and several in a supersampled export), so a named size never limits what a buffer can draw. The same label works for the `.marks` style.

<a id="develop"></a>
### develop

`Filter.develop(exposure:ground:)` prints a layer of accumulated light as a picture. It scales the layer's linear values by `exposure`, then rolls them off through the Reinhard curve `x / (1 + x)`, so nothing clips. After the curve, it adds `ground` as a display color that the curve never touches. `ground` is the paper the light is printed on. The result is written as the display value itself rather than re-encoded. That is what gives a picture accumulated from faint light, such as a sandpainting, its deep midtones. `Accumulator.developed(exposure:ground:)` and `LineSpray.developed(exposure:ground:)` apply this filter to the mean.

```swift
drawImage(light.developed(exposure: 30, ground: Color(hex: 0x151010)).image, 0, 0)
```

<a id="own"></a>
### Building your own

`LineSpray` samples lines. The same pipeline runs from the compute primitives over any geometry a kernel can evaluate, such as a curve, a surface, or a point cloud. Each frame, do three things:

1. Pack the camera with `cameraParams()` and append the lens after it. Dispatch a kernel with `compute(_:buffers:count:params:)`, binding your scene buffer and a particle buffer. In the kernel, move a point into camera space with the packed `view`. Then scatter it with `ballSample(seed) × radius`, and project it with `ollin_project_eye(p.camera, eye, u.resolution)`. `ballPoint(u)` and `irisPoint(u, blades, turn)` are the round and the bladed opening over three numbers you drew yourself. `ollin_uniform24x3(key)` draws three fine ones from three whole numbers, such as the thread, the frame, and which draw it is.
2. Draw the particles with `drawParticles(buffer, style: .light, maxSize: 1)` inside `withAccumulator(acc, passes:)` under `blendMode(.add)`, naming the largest size the kernel writes so each particle is one vertex.
3. Print with `acc.developed(exposure:ground:)`.

The `Rendering/DepthOfField` example is exactly that pipeline, over nine closed curves. It draws each sample as three particles scattered to slightly different radii, so the bokeh gets chromatic fringes. The [compute reference](../Shaders/Compute.md#camera) covers the kernel side.

<a id="notes"></a>
### Notes

- **A camera is required.** `drawLineSpray` projects through the active `Camera3D`. Without one it draws nothing, and says so once on the console. The focal distance is measured along the view axis. So when the camera's target is what should be sharp, set `focalDistance` to the camera's `radius`.
- **Once a frame.** A spray is drawn once in a frame. A second `drawLineSpray` of the same spray in that frame draws nothing and says so once. For more passes in a frame, raise `passesPerFrame`. A spray is not drawn inside `makeBatch { }` either, since it adds to a running mean every frame. A draw that is refused spends nothing, the sketch's `random()` sequence included.
- **How many points.** A frame scatters at most 16,777,216 points, lines and quads together over all of its passes. A sampling number and `passesPerFrame` are each held to that, and a frame that asks for more draws nothing and says so. The limit keeps one frame's points under a gigabyte, and it costs a picture nothing: the mean adds up the points of every frame, so more frames stand in for more points in one.
- **The camera's depth range.** A sample nearer than the camera's `near` plane or past its `far` plane is not drawn, as nothing else there is. The range is asked of the sample, not of where the lens scatters it. So a blur that crosses either plane loses nothing to it. A point the lens sends behind a perspective camera's eye is still not drawn.
- **The points repeat with the seed.** Each draw spends one of the sketch's random numbers and mixes it with the spray's own count of draws. Under one `randomSeed` a run scatters the same points again, and another seed scatters others. A sketch that reseeds at the top of every `draw()` still gets new points each frame.
- **The scene can change at any point of the frame.** `setLines` and `setQuads` restart the average. Called after the frame's `drawLineSpray`, they take effect at the next draw, which starts the fresh average.
- **Tell the accumulator how many passes.** The mean divides by the number of passes recorded. When a frame draws several passes' worth of samples, say how many, using `passesPerFrame` or `withAccumulator(_:passes:)`. Otherwise the picture reads too bright by that factor.
- **Exposure is a print setting.** It scales the mean after the mean has converged, so changing it does not restart the average. Changing the lens or the camera does.
- **A moving camera in an export.** Every frame of a turning scene restarts the average, so a plain video export is grainy. `--settle N` holds the clock and draws each written frame N times before writing it (see [Settled frames](../Output/Export.md#settled-frames)). For the ring sphere, 40 draws is 200 passes.
- **Not on the web page.** An accumulator keeps state that the recorded page cannot hold, so `--export-web` names it and stops. Export the sketch as video instead.
- **Attribution.** The technique is Anders Hoff's ([inconvergent](https://inconvergent.net/2019/depth-of-field/)). [Blurry](https://github.com/Domenicobrz/Blurry) by Domenico Bruzzese is the reference implementation. It was read for approach, and Ollin's version is written independently. See `ATTRIBUTION.md`.

---

#### <sup>[Accumulation](./Accumulation.md) · [HDR & tone mapping](./HDR.md) · [Compute & GPU particles](../Shaders/Compute.md) · [3D](../3D/3D.md)</sup>
