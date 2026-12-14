#### <sup>[Ollin](../../README.md) → [Reference](../README.md) → [Generators](./README.md) → `Noise`</sup> The same fields are also a value you can hand to another thread, [`noiseFields`](#noiseFields).

---

## Noise

Perlin `noise` is coherent, which means nearby inputs give nearby outputs. That reads as smooth, organic variation, so `noise` is the smooth counterpart to the uncorrelated [Random](../Generators/Random.md). It lives on the sketch and takes a seed, and the output is contrast-calibrated to fill its range.

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="../../Guide/Images/05-Noise/RandomVsNoise-dark.jpg">
  <img src="../../Guide/Images/05-Noise/RandomVsNoise.jpg" alt="Two framed strips: the top a jagged hash of random heights, the bottom a smooth rolling curve from noise" width="680">
</picture>

### Contents

- [noise](#noise)
- [signedNoise](#signedNoise)
- [Noise with nothing cut off: `clamped:`](#clamped)
- [Looping noise: `loop:`](#loop)
- [fbm / signedFbm](#fbm)
- [Tiling noise: a picture that repeats](#tiling)
- [curlNoise](#curlNoise)
- [simplexNoise / signedSimplexNoise](#simplexNoise)
- [worley](#worley)
- [ridgedFbm / turbulence](#ridgedFbm)
- [warpedFbm](#warpedFbm)
- [gaborNoise](#gaborNoise)
- [Choosing a scale](#scale)
- [noiseSeed](#noiseSeed)
- [seed](#seed)
- [The fields as a value: `noiseFields`](#noiseFields)

### Functions

<a name="noise"></a>

#### noise

```swift
noise(_ x: Double[, _ y: Double[, _ z: Double]]) -> Double
```

1D/2D/3D Perlin noise in `0...1`, contrast-calibrated to fill the range.

```swift
let n = noise(x * 0.01, y * 0.01)        // 0...1, smooth across the canvas
drawCircle(x, y, n * 20)
```

Two facts about every Perlin form here, the looping ones included, follow from how it is built:

- **The field repeats every 256 units on each axis.** The lattice is hashed through a table of 256 entries, so `noise(x)` and `noise(x + 256)` are the same value, and so are two reads 256 apart in `y` or `z`. An offset used to give each copy of something a noise of its own should not be a multiple of 256, and a step whose multiples land on 256 repeats: copies offset by `32 * i` read the same field every eighth copy. A seed of its own per copy has no repeat, and an offset with a fraction (`37.3 * i`) puts the repeat off, here for 2,560 copies. A layered sum repeats with its field when its `lacunarity` is a whole number.
- **The ends of the range are flat.** Contrast-calibrated means the raw field is scaled up and the overshoot clamped, which is what lets it reach 0 and 1. The price is that a share of the field sits exactly on an end: averaged over 200 seeds, 2.0% of `noise(x, y)` is exactly 0 and 2.0% exactly 1. One seed's own share at an end runs from about 1.6 to 2.5%. The looping forms sit on an end more often, 2.9 to 3.7% at each end with one, two, or three coordinates. In three dimensions the share is larger: `noise(x, y, z)` is exactly 0 2.9% of the time and exactly 1 2.9%, with a deviation of 0.261 against 0.245 in two. `noise(x)` only touches an end, at the middle of a cell whose two slopes meet in a peak or in a valley, about one cell in four for each. Its curve turns there and does not run flat. A curve read straight from the 2D or 3D field runs flat at its ends. [`clamped: false`](#clamped) reads the same field with nothing cut off.

A third fact holds for `noise(x)`, `noise(x, y)`, and `noise(x, y, z)`, and not for the looping forms. **The field sits at its middle value at every whole-number point.** Where every coordinate is a whole number, `noise` is exactly 0.5 and `signedNoise` exactly 0, whatever the seed. A grid that reads `noise(i, j)` at its own indices is therefore flat gray. Scale the coordinates first, as in `noise(i * 0.1, j * 0.1)`.

The field slopes alike along x and along y, on average over seeds. One seed's own field can be about 3% steeper one way than the other, by how its table was shuffled. In space the field is about half a percent less steep along z than along x and y.

Every noise on this page answers any coordinate, so a bad number never stops the sketch. A coordinate too large to be a whole number, such as a clock left running for ages, reads a wrapped cell. A coordinate that is not a number has no meaningful value: the gradient noises return an end of their range (NaN when read with `clamped: false`), and `worley` returns NaN.

<a name="signedNoise"></a>

#### signedNoise

```swift
signedNoise(_ x: Double[, _ y: Double[, _ z: Double]]) -> Double
```

The same field in `-1...1`, following the `ofSignedNoise` and OPENRNDR convention. Use it for offsets that swing both ways.

```swift
let dx = signedNoise(time * 0.5) * 40   // drift left and right
drawCircle(width / 2 + dx, height / 2, 30)
```

<a name="clamped"></a>

#### Noise with nothing cut off: `clamped:`

```swift
noise(_ x: Double[, _ y: Double[, _ z: Double]], clamped: Bool) -> Double
signedNoise(_ x: Double[, _ y: Double[, _ z: Double]], clamped: Bool) -> Double
```

The same field, read before the cut. `noise` stretches its field to fill `0...1` and cuts off whatever runs past. That is why about 4 reads in 100 of a 2D field sit exactly on 0 or on 1, and 6 in 100 in 3D. With `clamped: false` nothing is cut off. The value is `noise` itself, bit for bit, wherever `noise` is strictly between its ends. Where `noise` rests on an end, this one keeps going. So a curve drawn from it keeps the peaks and dips that `noise` cuts flat, and a point placed by it goes on past where `noise` would hold it.

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="../../Guide/Images/05-Noise/NoiseUnclamped-dark.jpg">
  <img src="../../Guide/Images/05-Noise/NoiseUnclamped.jpg" alt="Two readings of one row of a noise field between lines marked 1 and 0: in the upper one the curve runs flat along each line for a stretch, marked heavily; in the lower one the same curve passes through both lines and comes back, with no flat stretch" width="680">
</picture>

```swift
// A ridge line that keeps moving where noise(x, y) would run flat.
let row = 3.2, base = height / 2
for x in stride(from: 0.0, to: width, by: 4) {
    let lift = noise(x * 0.01, row, clamped: false)
    let next = noise((x + 4) * 0.01, row, clamped: false)
    drawLine(x, base - lift * 80, x + 4, base - next * 80)
}
```

The price is the range. The field runs past both ends, rarely and not far. Over 800,000 reads of a 2D field, 96 in 100 were inside `0...1`, the least was about -0.5, and the most about 1.5. The signed form runs as far as about -2 and 2. A color or a blend amount has to stay inside `0...1`. For those, halve the value's distance from the middle, which trades the flat ends for a lower contrast:

```swift
let held = 0.5 + (noise(x, y, clamped: false) - 0.5) / 2    // always inside 0...1
```

`clamped: true` is the plain call. A line's field, `noise(x)`, never leaves its range, so for it both answers are the same number. The label is there so one call can be written for every dimension. Every [looping form](#loop) takes the label too, after `radius:`, and a lap still closes. `signedNoise(x, loop: lap, clamped: false)` is the form for a position that should drift all lap and never rest at the end of its swing.

<a name="loop"></a>

#### Looping noise: `loop:`

```swift
noise(loop: Double, radius: Double = 1) -> Double
noise(_ x: Double, loop: Double, radius: Double = 1) -> Double
noise(_ x: Double, _ y: Double, loop: Double, radius: Double = 1) -> Double
noise(_ x: Double, _ y: Double, _ z: Double, loop: Double, radius: Double = 1) -> Double
signedNoise(/* same four forms */) -> Double
```

Noise that loops. As `loop` runs `0...1`, the sample follows a closed circle through the field and lands exactly where it started. A drift driven by `loop:` therefore returns to its starting value every lap, which is what a seamless GIF needs. A growing input never does that, because `noise(x, y, time * 0.1)` walks a straight line through the field and never comes back. Feed `loop:` looping progress instead:

```swift
let lap = loopProgress(over: 6)                      // 0...1, every 6 seconds
let n = noise(x * 0.006, y * 0.006, loop: lap)       // a field that drifts and returns
let sway = signedNoise(x * 0.002, loop: lap) * 40    // a looping offset
```

`radius` is how much of the field one lap covers, so a bigger lap changes more per cycle. The same parameter closes loops in *space* too. Sample around a ring by its angle, and the variation meets itself where the ring closes:

```swift
let bump = noise(2.5, loop: angle / .tau, radius: 0.8)   // seamless around a circle
```

A whole volume loops the same way. `noise(x, y, z, loop:)` is the field a point cloud, a swarm, or a block of boxes reads at its own place in space, and it comes back to where it started every lap:

```swift
let points = (0 ..< 400).map { _ in Vector3(random(-5, 5), random(-5, 5), random(-5, 5)) }
let lap = loopProgress(over: 12)
for p in points {
    let drift = signedNoise(p.x * 0.2, p.y * 0.2, p.z * 0.2, loop: lap)   // a volume that returns
    withState { translate(p + Vector3(0, drift, 0)); drawSphere(radius: 0.05) }
}
```

Under the hood, the loop uses extra noise dimensions: the circle a lap follows takes two axes of its own beside the point's. So the two-coordinate form samples a 4D field and the three-coordinate form a 5D one. That is the standard construction for a looping animation, and nothing is blended between two reads, so the field keeps one character all the way round. The 5D field is scaled to spread like the 3D one: moving a sketch from `noise(x, y, z)` to its looping form keeps its contrast. Exports and snapshots stay deterministic, because `loop` wraps, so `loop: 0` and `loop: 1` are the same sample bit for bit.

The value is stretched to fill its range and clipped where it passes the ends. About 6 to 7 samples in 100 of a looping form, by how many coordinates it takes, therefore sit exactly at an end (`0` or `1`, and `-1` or `1` signed). A texture never shows that. A point placed by it rests at the end of its swing for a stretch each time. For motion there are two ways round it. Read it with [`clamped: false`](#clamped), which is not held at an end and swings past both. Or take the mean of two reads far apart in the field, which stays inside the range: `(signedNoise(x, loop: lap) + signedNoise(x + 100, loop: lap)) / 2`. The mean rests about 3 times in 1,000 and swings about three quarters as far.

<a name="fbm"></a>

#### fbm / signedFbm

```swift
fbm(_ x[, _ y[, _ z]], octaves: Int = 4, gain: Double = 0.5, lacunarity: Double = 2) -> Double
fbm(_ x, _ y[, _ z], loop: Double, radius: Double = 1, octaves: Int = 4, ...) -> Double
signedFbm(/* the same forms */) -> Double
```

Fractal (layered) noise in `0...1`. It sums `octaves` samples of the field, and each octave is `lacunarity`× smaller in feature size and `gain`× lighter in weight. The sum is normalized, so the result stays in the range. One call gives you the shape-plus-detail layering you would otherwise write by hand, such as `noise(x * s) * 0.7 + noise(x * s * 8) * 0.3`. With `octaves: 1` you get exactly `noise`. `octaves` is held to `1...256`, and a `gain` below 0 reads as 0, which leaves only the first layer. The [shader library's `fbm`](../Shaders/ShaderLibrary.md) is the two- and three-coordinate call at its default settings, with the same range, contrast, and feature size, so a look tuned here carries into per-pixel code.

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="../../Guide/Images/05-Noise/NoiseLayers-dark.jpg">
  <img src="../../Guide/Images/05-Noise/NoiseLayers.jpg" alt="Three framed strips: a slow big-scale noise curve labeled shape, a busy small-scale curve labeled detail, and their weighted sum showing gentle terrain with fine texture on top" width="680">
</picture>

```swift
let ridge = fbm(x * 0.004)                            // big moves plus fine grain
let ground = fbm(x * 0.003, y * 0.003, octaves: 5)    // a busier field
let weather = fbm(x * 0.003, y * 0.003, loop: loopProgress(over: 8))
```

`signedFbm` is the same value in `-1...1`. In the looping form, every octave follows its own closed circle, so the layered field loops too.

Each layer past the first reads the field at a place of its own. Layer `k`, counting the first as 0, is moved `k` steps of `(31.416, 47.853, 12.679)` along x, y, and z, after its scaling. The second layer of `fbm(x, y)` is therefore `noise(x * 2 + 31.416, y * 2 + 47.853)`.

The step keeps the layers off each other's lattice. `noise` is exactly 0.5 at every whole-number point, and each layer is twice as fine as the last. Unmoved, every layer would sit on such a point together, and the sum would be 0.5 there whatever the seed. Now only the first layer sits at its middle value there. Over the whole-number points of the plane, `fbm` spreads 0.082 where it spreads 0.149 everywhere. A layer is moved and never turned, so an axis that carries time, or one you stretched, means the same in every layer. Two layers can still read one place at a single point. At the default `lacunarity` the second layer meets the first at `(-31.416, -47.853)`, and no point holds three.

A sum of two coordinates keeps every layer in the plane `z = 0`. So `fbm(x, y)` and `fbm(x, y, 0)` are the same sum at `octaves: 1` and different sums past it, although `noise(x, y)` is always `noise(x, y, 0)`. The looping forms move a layer the same way and leave its circle where it was. The [tiling forms](#tiling) are not moved. [`turbulence` and `ridgedFbm`](#ridgedFbm) layer by the same rule.

At `lacunarity: 1` every layer has the first one's scale and still its own place. A sum of several layers is then an average of the field at several places, flatter than `noise`, and not `noise` itself.

<a name="tiling"></a>

#### Tiling noise: a picture that repeats

```swift
tilingNoise(_ u: Double, _ v: Double, detail: Double = 4) -> Double
signedTilingNoise(_ u: Double, _ v: Double, detail: Double = 4) -> Double
tilingFbm(_ u: Double, _ v: Double, detail: Double = 4, octaves: Int = 4, gain: Double = 0.5, lacunarity: Double = 2) -> Double
signedTilingFbm(/* the same form */) -> Double
```

Noise that tiles. As `u` and `v` each run `0...1`, the sample follows a closed circle in *both* directions, so the field meets itself at every edge. Lay the picture down beside itself and you cannot find the join.

Use it whenever a picture will be repeated, and a projected picture always is. For example, [`triplanarTextured`](../3D/3D.md#triplanar) carries its picture across the whole surface, so a map written the ordinary way draws a line wherever the picture wraps. A normal map shows this most clearly. The two sides of the join light differently, so the line reads as a crease in the surface.

```swift
// filling a 512-square map, one texel at a time
let u = (Double(x) + 0.5) / 512, v = (Double(y) + 0.5) / 512
let shade = Color(white: tilingFbm(u, v, detail: 5, octaves: 5))
```

`detail` is roughly how many features fit across one tile. It is the frequency you would otherwise multiply into the coordinates, so moving a map across is a direct swap. Write `tilingFbm(u, v, detail: 8)` where you had `fbm(u * 8, v * 8)`, and the grain stays the same. Under the hood, both directions use the same 4D construction as the [looping forms](#loop). Those forms spend it on time, and tiling spends it on space twice.

The example is [`Randomness/TilingNoise`](../../Examples/Randomness/TilingNoise/Sketch.swift). It lays one tile down nine times, from `fbm` and from `tilingFbm` side by side.

<a name="curlNoise"></a>

#### curlNoise

```swift
curlNoise(_ x: Double, _ y: Double) -> Vector2
curlNoise(_ p: Vector2) -> Vector2
curlNoise(_ x: Double, _ y: Double, _ z: Double) -> Vector3
curlNoise(_ p: Vector3) -> Vector3
```

A divergence-free flow vector, the curl of the Perlin field. The flow only ever swirls. It never gathers into a sink or drains from a source, so points carried by it stay evenly spread however long they travel, which is what makes it the usual basis for flow fields. Take `.normalized` for the direction alone, and sample on scaled-down coordinates such as `x * 0.003` for broad swirls. See the `FlowField` example.

```swift
var p = center
for _ in 0..<100 {                         // trace a streamline through the field
    let next = p + curlNoise(p * 0.003).normalized * 4
    drawLine(p, next)
    p = next
}
```

The three-coordinate form is the same idea in space. Its potential is three copies of the field, each read at its own offset, and the curl of that is a flow that swirls in every direction. It is the field to bend geometry with, since a shape it pushes bends as if a fluid had passed through it rather than tearing:

```swift
let bent = p + curlNoise(p * 0.5) * 0.3                     // a vertex nudged along the flow
let lean = curlNoise(p * 0.15).normalized * 0.7             // a direction with its own strength
```

The field the flow is made from is `noise` before its cut, the one [`clamped: false`](#clamped) reads. `noise` itself sits flat on an end of its range over about 4 points in 100, and a flow made from that would stand still there. This one has no such patches. It can still rest at a single point, and now and then along a short line through a cell.

Neither form is normalized, and neither is bounded the way `noise` is. The vector is made from the field's slope with respect to the coordinates you pass, which in the plane is that slope turned a quarter turn. Multiplying the coordinates changes how fast the flow turns across the canvas, and the lengths keep the same range. In the plane a vector is about 0.95 long on average and rarely past 2, and in space about 1.6 and rarely past 3.2. Scale it to the distance you mean, or take `.normalized` and scale that. Both forms are worked out in closed form, from the slope of the field itself rather than by sampling the field on either side, so the plane's curl costs about what one read of `noise` does and the one in space about four. The `Rendering/LineSpray` example bends a sphere of rings with the three-coordinate form.

<a name="simplexNoise"></a>

#### simplexNoise / signedSimplexNoise

```swift
simplexNoise(_ x: Double[, _ y: Double[, _ z: Double]]) -> Double
signedSimplexNoise(/* the same forms */) -> Double
```

Another kind of the same idea as `noise`. It is smooth, seeded, contrast-calibrated the same way, and in `0...1`, with the signed form in `-1...1`. The classic field interpolates over a square grid, while simplex sums smooth kernels over triangles, so its grain is more even in every direction. The classic field carries a faint bias along its grid axes that shows in large flat washes, and simplex does not. Simplex also reads slightly crisper at the same scale. Try both. They take the same inputs, so swapping is a one-word edit.

```swift
let n = simplexNoise(x * 0.008, y * 0.008)             // rounder grain than noise()
let sway = signedSimplexNoise(time * 0.4, 7) * 30
```

Both fields take the same seed from `noiseSeed`, and each draws its own slopes from it. Over many seeds, `noise` and `simplexNoise` at the same point do not correlate. That holds close to the corners the two lattices share as well, the origin among them. At such a corner one seed in twelve still hands both fields the same slope by chance. Close to that corner, that seed's two fields move together.

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="../../Guide/Images/05-Noise/NoiseFlavors-dark.jpg">
  <img src="../../Guide/Images/05-Noise/NoiseFlavors.jpg" alt="Six gray field panels from one seed: classic noise, simplex noise, warped fbm, cellular worley, ridged fbm, and turbulence" width="680">
</picture>

The `Randomness/NoiseKinds` example reads four of these off one set of coordinates under one `noiseSeed`. It shows `simplexNoise`, `signedSimplexNoise` split at zero, `worley` with its `feature` and `jitter` parameters, and `turbulence`.

<a name="worley"></a>

#### worley

```swift
worley(_ x: Double, _ y: Double[, _ z: Double],
       feature: WorleyFeature = .nearest, jitter: Double = 1) -> Double
```

Cellular noise. Space is divided into unit cells, each holding one seeded feature point, and the value is the distance to the nearest point. Shading by that value draws organic cells such as stone, foam, cracked earth, and water caustics. The value is near zero at each cell's core and rises toward its walls. It runs roughly `0...1`, occasionally a little above that where cells run sparse. Sample on scaled-down coordinates just like `noise`.

The distances are exact. A cell's point can sit anywhere in it, so now and then the second-nearest point is two cells away (rarely the nearest too), and the search reads that far whenever it could be. A search that stopped at the neighboring cells would show those places as short seams in `.second` and `.border`.

`feature` picks the reading:

- `.nearest` (the default): the classic cell field.
- `.second`: the distance to the *second*-nearest point, which gives a blunter plateau.
- `.border`: the gap between those two distances, which is zero exactly on the walls between cells. Threshold it small for crack and vein line work.

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="../../Guide/Images/05-Noise/CellsFromPoints-dark.jpg">
  <img src="../../Guide/Images/05-Noise/CellsFromPoints.jpg" alt="Two panels of cellular noise: distances shaded so each hidden point sits in a dark core, and the border reading drawing dark walls between the cells" width="680">
</picture>

`jitter` runs the cells from a regular grid at `0` to fully organic at `1`. Drift `z` over time and the 3D form bubbles in place:

```swift
let cell = worley(x * 0.02, y * 0.02)                       // stone-wall shading
let crack = worley(x * 0.02, y * 0.02, feature: .border)    // 0 on the cell walls
if crack < 0.05 { drawPoint(x, y) }                         // trace the cracks
let foam = worley(x * 0.02, y * 0.02, time * 0.3)           // cells that reform
```

For cellular *geometry*, meaning polygonal cells you can stroke, offset, or clip, see [Voronoi](../Drawing/Voronoi.md). `worley` is the per-sample field reading of the same idea.

<a name="ridgedFbm"></a>

#### ridgedFbm / turbulence

```swift
ridgedFbm(_ x[, _ y[, _ z]], octaves: Int = 4, gain: Double = 0.5, lacunarity: Double = 2) -> Double
turbulence(/* the same forms */) -> Double
ridgedFbm(_ x, _ y[, _ z], loop: Double, radius: Double = 1, ...) -> Double
turbulence(_ x, _ y[, _ z], loop: Double, radius: Double = 1, ...) -> Double
```

Two classic reshapings of `fbm`. They take the same parameters, and both return `0...1`:

- **`ridgedFbm`** folds each octave into sharp creases, one minus the absolute value, squared. An octave contributes only where the one below it was strong, so detail gathers on the crest lines instead of filling the valleys. Bright values are the ridges, and this is the standard basis for mountainous terrain. See the `RidgeLines` example.
- **`turbulence`** layers the folded field without that feedback. You get billows with creased seams, the classic basis for clouds, smoke, and marble.

```swift
let peak = ridgedFbm(x * 0.004, 2.5)                  // a mountain skyline
let cloud = turbulence(x * 0.005, y * 0.005)          // billowy, creased
let range = ridgedFbm(x * 0.004, 2.5, loop: loopProgress(over: 10))
```

Both have the 2D and 3D looping forms (see [`loop:`](#loop)), so a drifting landscape, or a cloud's volume, can return to its start every lap.

<a name="warpedFbm"></a>

#### warpedFbm

```swift
warpedFbm(_ x: Double, _ y: Double, warp: Double = 1,
          octaves: Int = 4, gain: Double = 0.5, lacunarity: Double = 2) -> Double
warpedFbm(_ x, _ y, warp: Double = 1, loop: Double, radius: Double = 1, ...) -> Double
```

Domain warping. The fbm field displaces its own sampling coordinates, then displaces them again. That smears the layers into flowing marble and cloud forms that no amount of plain layering produces. `warp` scales the displacement: `0` is exactly `fbm(x, y)`, `1` is the classic strength, and past `1` you get churn. The result is in `0...1`, and it has the same looping form as `fbm`.

```swift
let marble = warpedFbm(x * 0.004, y * 0.004)          // the flowing look, one call
let calm = warpedFbm(x * 0.004, y * 0.004, warp: 0.4)
```

On the GPU, the [shader library](../Shaders/ShaderLibrary.md)'s `warpedFbm(p, warp)` is the same call per pixel. `generate(.noise(scale: 3, warp: 1))` fills a layer with the recipe over value noise, a softer field (see [Effects](../Drawing/Effects.md)). The `DomainWarp` example opens the recipe up over that softer field, so you can color its intermediate displacements.

<a name="gaborNoise"></a>

#### gaborNoise

```swift
gaborNoise(_ x: Double, _ y: Double, wavelength: Double = 32, bandwidth: Double = 0.5,
           angle: Double = 0, spread: Double = .pi, impulses: Int = 32,
           phase: Double = 0, seed: Int = 0) -> Double
GaborNoise(wavelength:bandwidth:angle:spread:impulses:phase:seed:)   // the value type
    .value(_ x, _ y) / .value(at: Vector2) -> Double                 // 0...1
    .signedValue(_ x, _ y) -> Double                                  // -1...1
```

Gabor noise. Every field above is built from the same kind of bump. Its grain runs every way at once, and its scale is a blur of scales. Gabor noise is built from small Gaussian blobs that each carry a cosine wave, scattered at random and summed. That gives you the spectrum to design. One principal `wavelength`, a band of a chosen width around it, and one direction or a range of them.

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="../../Guide/Images/05-Noise/NoiseWithADirection-dark.jpg">
  <img src="../../Guide/Images/05-Noise/NoiseWithADirection.jpg" alt="Three panels of Gabor noise at one wavelength: an even ripple field in every direction, diagonal stripes with the spread at zero, and long interfering waves at a narrow bandwidth" width="680">
</picture>

- `wavelength` is the wave period in pixels. The coordinates are pixels too, not the scaled-down inputs the other fields take.
- `bandwidth` is the width of the band around that wavelength, as a fraction of it. `0.2` is nearly a pure wave and runs long interference patterns; `1` is blobby and close to ordinary noise. The kernel radius is `wavelength / bandwidth`.
- `angle` is the wave direction in radians. `0` oscillates along x, so the stripes stand vertical.
- `spread` is how far each kernel's own direction may wander from `angle`. `0` is one direction, `.pi` (the default) every direction, the isotropic field.
- `impulses` is how many kernels overlap at any point, the quality dial. `32` is smooth; `8` shows the kernels.
- `phase` slides every wave along its own direction and is periodic over 2π. While the wavelength is several pixels the contrast is the same at any phase. Close to the pixel grid, where the kernel is filtered, it still moves with the phase.
- `seed` picks the field. Unlike the others, this one is not pinned by `noiseSeed`: the seed is a parameter so the CPU and GPU forms stay one field.

The result fills `0...1`, three standard deviations mapped onto the range, so a rare peak clips. It is the same field `generate(.gaborNoise(...))` paints (see [Effects](../Drawing/Effects.md)). With the same parameters, `gaborNoise(x, y)` is the value at pixel `(x, y)`. So a sketch can place marks where the GPU painted light. Sampling many points a frame? Build one `GaborNoise` and ask it, so the kernel is set up once. The kernels are filtered for a one-pixel footprint, so a wavelength driven toward two pixels fades to gray instead of aliasing.

```swift
let grain = gaborNoise(x, y, wavelength: 20, angle: .pi / 2, spread: 0.1)   // wood grain
let field = GaborNoise(wavelength: 24, bandwidth: 0.3, seed: 7)            // once, then
let n = field.value(x, y)                                                   // per point
```

The [shader library](../Shaders/ShaderLibrary.md)'s `gaborNoise(p, wavelength, bandwidth, ...)` runs the same field inside a shader of your own. The `GaborNoise` example dots the crests the generator painted.

<a name="scale"></a>

### Choosing a scale

The multiplier on noise's input is a zoom control. It decides how far apart your samples land on the field, and it is the number you will tune most.

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="../../Guide/Images/05-Noise/NoiseZoom-dark.jpg">
  <img src="../../Guide/Images/05-Noise/NoiseZoom.jpg" alt="Three framed panels sampling the same noise field with multipliers 0.004, 0.015, and 0.06, the curve going from one gentle valley to rolling hills to busy wiggles" width="680">
</picture>

- When feeding **pixel coordinates**, multiply by something small, usually `0.001...0.02`. A 1080-pixel canvas times `0.006` spans about six of the field's features. That is big enough to read as shapes and small enough to stay interesting.
- If the output **looks like static**, the multiplier is too big, because successive samples land on unrelated parts of the field. Shrink it until the result glides.
- When feeding **time**, the same rule holds. `noise(time * 0.2)` drifts, and `noise(time * 3)` twitches.
- For **several independent glides from one field**, do not use several noise functions. Sample far-apart rows instead. Both drifts below move at the same speed through unrelated terrain:

```swift
let dx = signedNoise(time * 0.3, 10.3) * 300   // row 10.3
let dy = signedNoise(time * 0.3, 99.7) * 300   // row 99.7, unrelated to row 10.3
```

  Keep a row off the whole numbers, and off the halves. A whole-number row is the lattice's own line, where some gradients have no component along it. There the curve is level from one lattice point to the next in one cell of nine. Half a step off it is one cell in 28: opposite gradients cancel, or the whole cell sits on an end of the range. On any other row it is one cell in about 370.

### Seeding

<a name="noiseSeed"></a>

#### noiseSeed

```swift
noiseSeed(_ seed: Int)
```

Seed every noise field at once: `noise`, `signedNoise`, `curlNoise`, the fbm family, plus `simplexNoise` and `worley`. To reseed `random` as well, see [`seed`](#seed).

```swift
noiseSeed(7)
```

<a name="seed"></a>

#### seed

```swift
seed(_ seed: Int)
```

Seed *both* `noise` and `random` from one value. That locks the whole sketch's randomness, so it reproduces exactly. Use `noiseSeed` or [`randomSeed`](../Generators/Random.md#randomSeed) to reseed only one of them.

```swift
seed(7)   // noise and random both reproducible
```

<a name="noiseFields"></a>

### The fields as a value: `noiseFields`

```swift
noiseFields -> NoiseFields                 // the sketch's fields, seeded as the sketch is
NoiseFields(seed: Int)                     // the same fields, made anywhere
```

Every function on this page is a method of `NoiseFields` too, and `noiseFields` is the sketch's own copy of them. It reads exactly what the sketch reads. `noise(x, y)` on the sketch and `noiseFields.noise(x, y)` are the same number, and `noiseSeed` reaches both. The difference is what you can do with it. A sketch lives on the main thread, so its `noise` can only be called there. `NoiseFields` is a plain value that any thread can read, which is what a heavy job wants:

```swift
let fields = noiseFields                              // take a copy on the main thread
var bent = [Vector3](repeating: .zero, count: points.count)
bent.withUnsafeMutableBufferPointer { out in
    DispatchQueue.concurrentPerform(iterations: points.count) { i in
        let p = points[i]
        out[i] = p + fields.curlNoise(p * 0.5) * 0.3   // every core reads the same field
    }
}
```

The copy is a value, so it keeps the seed it was taken with. Reseed the sketch and a copy taken earlier goes on reading the old field, while `noiseFields` reads the new one. Take the copy inside `draw()` when the seed can change between frames.

A [`Formula`](../Helpers/Formula.md) reads the same value: hand `noiseFields` to its `value(_:noise:)` and the formula's `noise` is the sketch's.

The `Rendering/LineSpray` example's `Drift` parameter bends its thirty-eight thousand lines every frame this way, one core per slice of the scene.
