#### <sup>[Ollin](../../README.md) → [Reference](../README.md) → [3D](./README.md) → `Sweeps and strips`</sup>

---

## Sweeps and strips

A sweep carries a flat shape along a path through space. It is how a molding runs round a picture frame, or a rope follows its coil. A loft carries several shapes along the path, one after another, and blends the surface from each to the next. That is how a bottle runs from a square foot to a round neck. A strip is the ribbon between two lines in space. All three rest on two smaller pieces: a path whose frames never twist, and an even pace along a curve given as a function.

<img src="../Images/Sweeps.jpg" alt="Three objects on a near-black ground: a golden five-pointed star section swept round a trefoil knot, turning one full turn as it goes; a pale blue square section rising round a spiral, tapering toward its top and turning one full turn; and a ribbon looping between two curves, painted through the hues of the rainbow" width="680">

```swift
let anchors = [Vector3(1, 0, 0), Vector3(0, 0.5, 1), Vector3(-1, 0, 0), Vector3(0, -0.5, -1)]
let knot = Curve3D(curveThrough: anchors, closed: true)
drawSweep(Profile.star(points: 5, outerRadius: 0.17, innerRadius: 0.08), along: knot,
          twist: { $0 * .tau })                      // one whole turn round the loop
```

### A path through space

`Curve3D` is an ordered run of 3D points, open or closed, joined by straight segments.

- `Curve3D(points, closed:)` keeps the points you give it.
- `Curve3D(curveThrough:closed:spline:segments:)` threads a smooth Catmull-Rom curve through a few anchors. It is the same curve `Contour(curveThrough:)` draws in the plane. It takes about `segments` straight steps between two anchors, more across a long gap and fewer across a short one, and it passes through every anchor.
- `spline:` takes a `Spline3D`, and `.centripetal` is the same curve paced by the distance between anchors. The default gives every gap the same pace, so where two anchors stand close together between far ones it runs past them and loops back. The centripetal curve never loops or comes to a point inside a gap. Use it for anchors that fall where they fall: clicks, a tracked hand, data.

The path walks the way a contour does. `length` is the distance along the segments, the closing one included on a closed path. `point(at:)` takes a fraction of that length. An open path clamps the fraction to `0...1`, and a closed one wraps it, the same way a closed `Contour` does. So `knot.point(at: time * 0.1)` runs round the loop for good.

Every point also has a **frame**: the `tangent` the path runs along, plus a `normal` and a `binormal` square to it. They stand the way x, y, and z do, with the tangent as z. `frames` holds one per point, and `frame(at:)` gives the frame at any fraction, turning steadily from one point's frame to the next. A frame has two helpers:

- `rotation` is the turn that takes the x, y, and z axes onto normal, binormal, and tangent. Pass it to `rotate(_:)` after `translate(frame.position)`, and whatever you draw next faces along the path.
- `point(_:)` places a 2D point in the frame's plane: x along the normal, y along the binormal.

```swift
// A carriage riding the loop, always facing the way it goes.
let f = knot.frame(at: time * 0.08)
withState {
    translate(f.position)
    rotate(f.rotation)
    drawBox(width: 0.3, height: 0.12, depth: 0.5)    // its depth runs along the path
}
```

**The frames do not twist.** The obvious frame to carry is the curve's own (Frenet) frame, which points where the path bends. It spins about the path wherever the path leaves a plane. It also flips over where the bend changes side. These frames are *rotation-minimizing* instead. Each is carried to the next point by two reflections, the double reflection method (Wang, Jüttler, Zheng, and Liu, 2008). The first reflects across the plane halfway between the two points. The second brings the reflected tangent onto the next tangent. Together they turn the frame exactly as far as the path bends, and never about the path itself. The method is fourth order, so halving the spacing of the points cuts its error sixteenfold. On a helix at 64 points a turn, the frames are within two millionths of a radian of the exact answer.

The first frame stands upright. Its binormal leans toward world up (`+y`), or its normal toward `+x` when the path starts straight up or down. A path heading along `+z` therefore has normal `+x` and binormal `+y`, the axes an extrusion lays its shape out in.

The rule changes over near vertical, so two paths a few degrees apart can start a quarter turn apart. When the start matters, name it. Both initializers take `up:`, the direction the first binormal leans toward, and the rest of the path carries on from there:

```swift
let stem = [Vector3(0, 0, 0), Vector3(0.1, 1, 0), Vector3(0.6, 2, 0.4)]
let rail = Curve3D(curveThrough: stem, up: Vector3(0, 0, -1))   // the shape's top faces away from you
```

A direction along the path itself says nothing about which way is up, so there the path starts by its own rule.

A closed path has one more thing to settle. Carried once round a loop that is not flat, the frames come back turned, by as much as the curve's total torsion. That leftover turn is spread back out evenly along the walked length. The last frame then leads smoothly into the first, and the loop has no seam.

### Sweeping a shape

`Mesh.sweep(_:along:scale:twist:capped:)` lays a 2D `Shape` across the path at every point and joins the copies into a surface. The `[Vector2]` overload takes a closed outline, so the `Profile` helpers drop in, and `drawSweep` is the bare call.

The shape's origin rides on the path. Its x goes along each frame's normal and its y along the binormal. A path running straight along `+z` therefore gives the solid `Mesh.extrude(_:depth:)` gives, with uvs on it.

```swift
let rise = Curve3D(curveThrough: [Vector3(-0.6, -1.1, 0), Vector3(0.5, -0.5, 0.3),
                                  Vector3(-0.2, 0.3, -0.2), Vector3(0.3, 1.1, 0.1)])
let horn = Mesh.sweep(Profile.rectangle(width: 0.55, height: 0.55), along: rise,
                      scale: { 1 - 0.85 * $0 },       // taper to near a point
                      twist: { $0 * .pi })           // half a turn on the way up
```

- **`scale` and `twist`** are read at every point with the fraction of the way along by walked length, `0...1`. `scale` multiplies the shape's size there. `twist` turns it by that many radians about the path, counterclockwise as the path comes toward you. Left out, the shape keeps its size and never turns.
- **Every closed contour becomes a wall**, holes included. The walls face out of the solid whichever way each outline was drawn, read from the shape's own fill rule. An open contour becomes a sheet.
- **Corners keep their edges.** Where an outline turns more than 30°, the wall keeps a hard edge down the whole sweep; a gentler turn is shaded smooth. A square stays square, a hexagon stays faceted, and a circle of a dozen points or more reads round.
- **A path's corner is mitered, like a picture frame's.** Where the path turns more than 30°, the shape is laid in the plane that halves the corner. Both legs keep the shape's full width, and a hard edge runs round the join. A copy that stands close to the corner leans toward that plane, so the inside of the bend never folds over. On a corner that doubles back past about 150° the miter would run out to a spike, so each leg ends square and a flat band joins the two. A gentler turn is shaded smooth, so thread a smooth curve with `Curve3D(curveThrough:)` where no corner is wanted.
- **`capped`** (the default) closes the two ends of an open path with the shape's fill, so the sweep is a closed solid you can cut or print. A `scale` that reaches 0 at an end closes it in a point instead, and one that passes through 0 on the way makes two cones, tip to tip.
- **The mesh carries uvs.** `v` runs along the path, 0 at its start and 1 at its end. `u` runs round each contour by walked length, with 0 and 1 meeting at the contour's first point. A cap maps the shape's bounds. [A picture on one](#pictures) says which way round a picture sits.

On a **closed path** the last copy joins the first. So `scale` should come back to where it started, and `twist` to its start plus a turn the shape looks the same after: a whole turn for any shape, a quarter for a square, a half for a pair of strands that change places. Otherwise the join shows, and the mesh counts as open.

A shape wider than the path's tightest bend folds over itself on the inside of that bend, as a real rope would kink. Keep the shape smaller than the bend, or give the path more room.

`Mesh.tube(along:)` is the circle's case of the same idea, and its rings ride the same frames. It closes the ends of an open path the same way, and `capped: false` leaves them open.

### A surface through several shapes: lofting

A loft is a sweep whose shape changes on the way. `Mesh.loft(_:along:at:smoothed:scale:twist:capped:)` takes several `Shape`s, lays each across the path at its own place, and blends the surface from one to the next. A bottle runs from a square foot through a round belly to a narrow neck. A boat hull is lofted through its ribs. The `[[Vector2]]` overload takes closed outlines, so the `Profile` helpers drop in, and `drawLoft` is the bare call.

<img src="../Images/Loft.jpg" alt="Three objects on a near-black ground: a pale blue bottle rising from a square foot through a round belly to a narrow neck and lip; a golden horn along a bending spine, a six-pointed star at its wide end rounding into a circle as it turns and narrows; and an orange boat hull, open on top, lofted through U-shaped ribs from a sharp bow to a flat stern" width="680">

```swift
let spine = Curve3D([Vector3(0, -1, 0), Vector3(0, 1, 0)])
func round(_ r: Double) -> [Vector2] { Profile.ellipse(radiusX: r, radiusY: r, segments: 40) }
drawLoft([Profile.rectangle(width: 1, height: 1), round(0.7), round(0.2), round(0.26)],
         along: spine, at: [0, 0.35, 0.75, 1])            // a square foot, a belly, a neck, a lip
```

- **`at`** says where each section sits, as a fraction of the path's walked length from 0 to 1, one per section in ascending order. Left out, the sections are spaced evenly from the start to the end, or evenly round a closed path. A section sits exactly where it was asked for, its own corners and all, even between two of the path's points.
- **A station that moves can be let run.** The sections keep their order: one that reaches the station before it is held just past it, and one that leaves the path is held at its end. Several held at one place stand a hundred-millionth of the path apart, so each still has its turn. Two sections that meet make a step, the surface going from one outline to the other in place. An `at` of another count than the sections spaces them evenly, and a note says so.
- **The outlines are matched round their lengths.** Every corner of every section is kept as a point on all of them, so a square stays a square at its station and the circle beside it gets four more points on its sides. Each closed outline's seam is turned to where it sits nearest the section before it, so the skin does not twist on its own. A section that is the one before it, moved or resized, keeps its own first point. A section turned a little from the one before stays with its nearest corners, rather than jumping a whole corner round.
- **`smoothed`** (the default) runs the surface as a smooth curve through three or more sections, however unevenly they are spaced. The stretches that curve get rows of their own, so a path of two points is enough. Off, it runs straight from each section to the next, like planks laid over ribs, and the stations show as soft ridges. Between two sections the blend is straight either way, and a section that is the halfway blend of its neighbors changes nothing.
- **The walls follow the sweep's rules.** A closed contour becomes a wall facing out and an open one a sheet. A corner sharper than 30° on any section keeps a hard edge down the whole loft, which softens where the other sections round it off, so a square foot's edges fade out on the way up to a round neck. `scale` and `twist` are read at the fraction along the path, `v` runs along the path and `u` round each outline by its own walked length, and `capped` closes an open path with the first and last section's fill.
- **Sections are matched contour by contour, in order.** Closed contours pair with closed and open with open, first with first; a contour some section lacks is left out of the loft.
- **On a closed path** the sections run all the way round, and the one placed last blends back into the one placed first, which keeps its seam where it was drawn.

A loft of one shape is that shape's sweep, down to the last byte. A hull wants open outlines. Each rib is a `Contour` with `closed: false`, read from one gunwale down round the keel and up to the other. Lofted with `capped: false`, the boat stays open on top.

### A strip between two lines

`Mesh.strip(between:and:colors:closed:)` is a ribbon between two lines in space: rung `i` joins `first[i]` to `second[i]`, and each rung joins the next with two triangles. It is the surface a moving segment sweeps, a loft between two rails, the band a pair of hands traces through the air. `drawStrip` is the bare call.

- **`colors`**, one per rung, paints both ends of each rung. They are the mesh's vertex colors, so they multiply the `fill`. Any other count is ignored.
- **The uvs** run `u` from 0 at the first rung to 1 at the last, counted by rung rather than by distance, and `v` from 0 on the second line to 1 on the first. Rungs spaced evenly lay a texture evenly.
- **The normals come from the strip itself.** At each end of a rung, the direction its line runs is crossed with the rung, so a ribbon that twists shades with its twist. The front is the side from which the first line runs left to right beneath the second.
- **`closed`** joins the last rung back to the first.
- **Lines of different counts** still make a strip. The line with more points sets the rungs, and each rung meets the other line at the same fraction of its walked length. A line of one point makes a fan.

<a id="pictures"></a>
### A picture on one

All three carry uvs, as the [other solids](3D.md#which-way-round-a-picture-sits) do, so `textured(_:)` puts a picture on them, and a normal map or a height map follows the picture. Seen from the side the normals face, the picture reads as the image does and never as in a mirror. Where its top goes depends on the path.

<img src="../Images/PictureAlongAPath.jpg" alt="Five panels on a dark ground. First the picture, flat: the word OLLIN written twice under an orange top edge. Then a tube swept down its path, the word upright with the orange edge at the top. Then the same tube swept up, the word upside down with the orange edge at the bottom. Then that tube with its uvs given a half turn, the word upright again. Last a gently waving strip handed its lower rail first, both words upright" width="680">

- **A sweep or a loft hangs the picture from the path's start.** `v` counts along the path, so the picture's top edge is at the start and its bottom edge at the end. `u` runs round the section, left to right as you face the wall with the start at the top. A picture stands upright on a path that runs down.
- **On a path that climbs, the picture is upside down.** A bottle lofted from its foot to its neck is the usual case. A half turn of the uvs stands it up:

  ```swift
  let spine = Curve3D([Vector3(0, -1, 0), Vector3(0, 1, 0)])        // foot to neck
  var bottle = Mesh.loft([Profile.rectangle(width: 0.8, height: 0.8),
                          Profile.ellipse(radiusX: 0.2, radiusY: 0.2)], along: spine)
  bottle.uvs = bottle.uvs.map { Vector2(1 - $0.x, 1 - $0.y) }
  ```

- **A cap shows the picture upright from outside**, at both ends. It maps the shape's bounds, with the shape's +y as the picture's top.
- **A strip lays the picture's top edge on its second line.** Hand it the lower line first, running left to right, and the picture reads upright from the strip's front.

### An even pace

A curve written as a function of a parameter, a Lissajous figure or a knot, rarely moves at one speed. As the parameter runs evenly, the curve rushes through some stretches and crawls through others. `Pace` measures the curve once and answers the other way round: which parameter lies a given fraction of the way along.

```swift
func lissajous(_ t: Double) -> Vector2 { Vector2(sin(3 * t), sin(4 * t)) * 300 }
let pace = Pace(byLengthOf: lissajous, period: .tau)

let dot = lissajous(pace.parameter(at: time * 0.05))  // one speed all the way round
```

- **`Pace(byLengthOf:period:)`** paces a closed curve, 2D or 3D, that repeats every `period`. **`Pace(byLengthOf:over:)`** paces the parameter values in a range instead.
- **`parameter(at:)`** is the parameter a fraction of the way along, and **`fraction(at:)`** is the inverse. **`total`** is the whole length, `range` the parameter values it was measured over, and `isPeriodic` whether it wraps.
- **A periodic pace keeps counting.** A fraction past 1 runs into the next lap, and the parameter goes on growing: `parameter(at: f + 1)` is `parameter(at: f) + period`. A loop driven by a clock therefore never jumps. A pace over a range clamps to it.
- **`Pace(byAreaBetween:and:period:)`** (and its `over:` form) paces the strip between two curves by its area instead. A fraction of the period maps to the parameter by which that fraction of the strip has been swept. The area is the strip's own, a ruled surface worked out exactly across each rung, so it stays right where the ribbon twists edge-on.

```swift
// Rungs that each cover the same area of the ribbon, however the curves bend.
func lower(_ t: Double) -> Vector3 { Vector3(cos(t), 0, sin(t)) * (2 + cos(2 * t)) }
func upper(_ t: Double) -> Vector3 { lower(t) * 0.8 + Vector3(0, 0.6, 0) }
let pace = Pace(byAreaBetween: lower, and: upper, period: .tau)
let ts = (0..<180).map { pace.parameter(at: Double($0) / 180) }
drawStrip(between: ts.map(lower), and: ts.map(upper),
          colors: ts.map { Color(hue: $0 / .tau, saturation: 0.6, brightness: 1) }, closed: true)
```

Nothing is sampled for you to keep. The curve is read once, when the pace is made. Its speed is taken at `resolution` places (1,024 by default) and five more inside each stretch, then integrated by Gauss-Legendre quadrature. Each answer is solved from that measure by Newton's method. On a smooth curve, a fraction lands within about a billionth of the whole length of where it belongs. A table would only get it to within its own spacing. The speed comes from differencing, so the function is evaluated a hair either side of each place it is read. A pace over a range never reads past its ends. A curve that stands still paces its parameter evenly.

### What it costs

A count that runs away is held, so a slipped digit never fills the memory. `resampled(spacing:)` and `Curve3D(curveThrough:segments:)` stop at a million points, and a generated solid at four million vertices.

A sweep is one ring of the shape's points for each point of the path. A 200-point path and a smooth 40-point shape make 8,200 vertices, since the seam is laid twice. A corner that keeps a hard edge is laid twice as well, and the two caps add their own. A loft's ring holds every section's points together, and each section's seam is found once by trying 256 starts round it and settling on the best. A stretch that curves between two sections is cut into at least 16 rows. So a loft costs a sweep of a shape that size, plus a few hundred thousand distance reads when it is built. Building a `Curve3D` computes its frames once, and `frame(at:)` then finds its place by binary search. A pace reads its curve about twenty-five thousand times when it is made. An area pace reads each of its two curves about thirty thousand times. In an optimized build that takes about half a millisecond, or a little over one for an area pace. Each `parameter(at:)` after it takes about a tenth of a microsecond. It is still work to do once rather than every frame. Make paths, sweeps, and paces in `setup()`, or again when the numbers that shape them change. Then draw the meshes every frame.

---

See also [3D](3D.md#solid-primitives) for `drawTube`, extrusion, and the other solids, and [Geometry](../Drawing/Geometry.md) for `Shape`, `Contour`, and the `Profile` helpers. The [`SweptKnot`](../../Examples/3D/Geometry/SweptKnot/Sketch.swift) example puts a sweep, a riding frame, and a paced ribbon together, and [`LoftedVessels`](../../Examples/3D/Geometry/LoftedVessels/Sketch.swift) lofts a bottle, a horn, and a hull.
