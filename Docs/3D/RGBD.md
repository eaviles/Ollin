#### <sup>[Ollin](../../README.md) → [Reference](../README.md) → [3D](./README.md) → `RGBD`</sup>

---

## RGBD frames and depth-lifted pose

An **RGBD frame** is a color image, a depth map, and the intrinsics that tie them together. Every depth source produces that shape. A [Record3D](../3D/Record3D.md) `.r3d` file produces that shape, and so does its live USB stream. A webcam paired with a depth model produces it, and so does [Ollin's own iPhone capture app](../3D/Phone.md). `RGBDFrame` is that shape, written as a single type in the `Ollin` core. Anything that lifts the 2D picture into 3D reads that one type, whatever the depth source is.

Lifting a frame gives you two kinds of output. The first is a **point cloud**, which unprojects every depth pixel (see [3D](../3D/3D.md#clouds)). The second is a **single lifted point**, a tracked joint or a tapped pixel back-projected to its true metric position. That second output makes **depth-lifted pose** possible. A depth-lifted pose is a flat 2D skeleton placed at its real distance in space.

<img src="../../Guide/Images/38-Depth/CloudLift.jpg" alt="The flat frame stood up into a point cloud, viewed from a different angle: the room as scan-line points, with black voids stretching behind the ball and crate, and the original flat frame inset at the top left" width="560">

```swift
import Ollin
import OllinVision     // BodyTracker (the 2D pose)
import OllinRecord3D   // a depth source

final class Pose: Sketch {
    let device = Record3DDevice()
    lazy var bodies = BodyTracker(device)

    override func setup() { device.start(); _ = bodies }

    override func draw() {
        background(Color(white: 0.04))
        guard let frame = device.latestFrame else { return }

        let pose = bodies.bodies.first?.lifted(through: frame)
        camera(.orbiting(target: pose?.center ?? .zero, radius: 2.5, azimuth: time * 0.3))
        drawPointCloud(frame.pointCloud())     // the person, as depth points
        if let pose { drawPointCloud(pose.cloud()) }   // the skeleton, same space
    }
}
```

### Contents

- [The RGBD frame](#frame) - `RGBDFrame`, `CameraIntrinsics`, `DepthConfidence`
- [Lifting one point](#unproject) - `unproject(normalized:)`, `depth(atNormalizedX:y:)`
- [A flat surface from depth](#surface) - `surface(atColumn:row:pose:tolerance:minConfidence:)`, `DepthSurface`
- [Depth-lifted pose](#pose) - `DetectedBody.lifted(through:)`, `LiftedPose`
- [The coordinate convention](#space)
- [Where this fits](#ahead)

<a name="frame"></a>
## The RGBD frame

`RGBDFrame` carries a color [`Image`](../Drawing/Images.md), a metric depth map, and an optional per-pixel confidence map. The depth map is in meters, row-major from the top-left. The frame also carries the [`CameraIntrinsics`](#space) of the depth grid.

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="../../Guide/Images/38-Depth/Anatomy-dark.jpg">
  <img src="../../Guide/Images/38-Depth/Anatomy.jpg" alt="Two panels from the stand-in depth camera: a color image of a small staged room with a coral ball and teal crate, and its depth map, near surfaces bright and far ones dark, with the intrinsics listed below" width="680">
</picture>

```swift
struct RGBDFrame {
    let color: Image              // usually higher-res than the depth map
    let depth: [Float]            // metric meters, row-major, depthWidth × depthHeight
    let confidence: [UInt8]?      // 0/1/2 per pixel, or nil
    let depthWidth, depthHeight: Int
    let intrinsics: CameraIntrinsics   // already scaled to the depth grid

    func pointCloud(minConfidence:depthRange:step:pointSize:) -> PointCloud
    func unproject(normalized: Vector2, radius: Int = 2) -> Vector3?
    func depth(atNormalizedX: Double, y: Double, radius: Int = 2) -> Double?
}
```

You rarely build one by hand, because a depth source hands it to you. [`Record3DRecording.frame(at:)`](../3D/Record3D.md) and [`Record3DDevice.latestFrame`](../3D/Record3D.md#live-usb) both return one. `DepthConfidence` is the `.low`/`.medium`/`.high` grade of a depth sample. `pointCloud(...)` uses that grade as a floor, so it drops the noisy samples below the floor. When a frame has no confidence map, `pointCloud(...)` ignores the floor.

<a name="unproject"></a>
## Lifting one point

`unproject(normalized:)` takes a **Vision-normalized** image point and returns its metric 3D position. It returns `nil` when there is no valid depth at that point. Vision-normalized means `0…1` across the frame, with the origin at the **lower-left** and y up. That is the convention [`Body`](../Vision/Vision.md) and the other trackers report points in.

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="../../Guide/Images/38-Depth/Unproject-dark.jpg">
  <img src="../../Guide/Images/38-Depth/Unproject.jpg" alt="A diagram of unprojection: a lens at the left, an image plane with a marked pixel, and a dashed ray extending out to a 3D point, with the recovered-coordinates formula below" width="680">
</picture>

```swift
if let p = frame.unproject(normalized: Vector2(0.5, 0.5)) {
    // p is in meters, camera space (see below)
}
```

A single depth pixel is often a hole (zero or invalid), especially at a silhouette edge, which is where limbs sit. So the lookup samples a small window of `radius` pixels and takes the **median** of the valid samples in it. The depth comes from that window, and the direction comes from the point you passed, so a point that moves by less than a pixel moves in space too. The median ignores the occasional dropout. Widen `radius` for noisier depth, and narrow it for sharper edges. `depth(atNormalizedX:y:)` returns the metric depth alone, for when you want the distance without the 3D point.

This call works the same way whatever the depth source is. Hand it any 2D image point and any depth source, and you get a 3D position back.

<a name="surface"></a>
## A flat surface from depth

Where the scene is flat, the depth samples there lie on one plane, and the plane can be worked out from them. `surface(atColumn:row:)` starts at one sample of the depth map and fits a plane to its neighbors. It then takes in every sample around them that lies on that plane, fits again, and carries on until nothing more joins. The answer is a `DepthSurface`: the plane the samples agree on, and the outline of the patch they covered.

```swift
let frame = try clip.frame(at: 0)
if let wall = frame.surface(atColumn: 128, row: 96) {
    wall.plane          // Plane3, its origin the patch's middle, facing the camera
    wall.boundary       // [Vector3], the patch's outline, a convex polygon
    wall.width          // Double, meters across the outline, along the plane's x
    wall.height         // Double, meters along the plane's y
    wall.sampleCount    // Int, how many depth samples lie on it
    wall.spread         // Double, how far they stand off it, a root mean square in meters
}
```

`column` and `row` count the depth map's own samples from its top left. The surface comes back in the camera's own space. Hand `pose:` the camera's camera-to-world matrix and it comes back in that world, with the room's up read off it. On a wall, `x` runs to the right of someone facing it and `y` climbs it. So it goes straight to [`withPlane(_:)`](Surfaces.md#withPlane).

```swift
frame.surface(atColumn: 128, row: 96, pose: device.latestPose ?? matrix_identity_float4x4,
              tolerance: 0.02, minConfidence: .medium)
```

**`tolerance`** is how far a sample may stand off the surface and still count as on it, in meters. It holds for a sample up to two meters away and widens in proportion past that, as a depth camera's noise does. The default is 2 cm. **`minConfidence`** leaves the samples the frame is less sure of out of the fit, when the frame carries confidence.

It returns `nil` when the sample has no reading, or when what surrounds it is not flat. A corner where three surfaces meet is not, nor is a plant or a curtain's folds. At an edge between two surfaces it follows the one that holds more of the samples around the point.

**It is one frame's reading.** Thousands of samples on a wall settle the plane to millimeters, and a few dozen on a small face do not. Keep the surface you were handed. Fitted again on every frame, it trembles with the depth's noise. The patch is what the camera saw of the surface from where it stood, cut where something stood in front. A gently curved surface reads as flat for as far as it stays inside the tolerance.

The fit was measured on a rendered room, with 3 mm of noise at a meter. A wall two and a half meters away came back within a centimeter and a degree of the room's own. That is from one frame, on four different frames. For a phone, [`device.surface(under:covering:)`](Surfaces.md#found-from-depth) asks the same question with a point of the canvas.

<a name="pose"></a>
## Depth-lifted pose

`DetectedBody.lifted(through:)` calls `unproject` for every joint. It back-projects each joint of a 2D [`DetectedBody`](../Vision/Vision.md) through a frame's depth and returns a `LiftedPose`, which is the skeleton in metric 3D.

```swift
let pose = body.lifted(through: frame)        // body from a BodyTracker
pose.position(.leftWrist)                       // Vector3? in meters, camera space
pose.bones()                                    // [(Vector3, Vector3)] 3D segments
pose.center                                     // centroid, to aim an orbiting camera
pose.cloud(jointSize: 0.06, color: .yellow)     // the skeleton as a PointCloud
```

`BodyTracker` finds **everyone** in view, so you can lift the whole set at once. `bodies.bodies.lifted(through: frame)` returns one `LiftedPose` per person, all in the frame's own camera space. Because they share that space, several skeletons land at their true relative positions in the same cloud:

```swift
for pose in bodies.bodies.lifted(through: frame) {
    drawPointCloud(pose.cloud(color: .yellow))
}
```

[`BodyTracker3D`](../Vision/Vision.md) *estimates* a skeleton's depth from a single flat image. Depth-lifted pose **reads** the depth instead. With a real depth source, such as an iPhone's LiDAR or TrueDepth camera, the joints sit at their true distance rather than a guessed one. `BodyTracker3D` also follows only the most prominent person, so depth-lifted pose is the route to 3D skeletons for several people at once.

Run the `BodyTracker` on the **same source** as the depth, then lift through the latest frame. That way the 2D poses come from the depth frame's own color image. A joint whose depth was a hole is dropped, in the same way that a low-confidence 2D joint is absent from the source `Body`.

3D mode has no line primitive, so `cloud()` is the way to draw the figure. Each joint becomes a splat, and each bone becomes a line of small splats, in the cloud's own space. The skeleton lands inside the person's depth cloud, and the whole scene orbits as one.

<a name="space"></a>
## The coordinate convention

`CameraIntrinsics` is a pinhole calibration: the focal length `fx`/`fy` and the principal point `cx`/`cy`, in pixels, at a stated resolution. Intrinsics are tied to that resolution. So `scaled(toWidth:height:)` brings the intrinsics of the color frame onto the smaller depth grid. A depth source does this for you.

Everything lifted lands in the camera's **right-handed, y-up space**: +x is right, +y is up, and the camera looks down −z. A point in front of the lens has negative z, so metric depth maps to −z. That is the **same space** [`PointCloud`](../3D/3D.md) and [`Camera3D`](../3D/3D.md#camera) use. So a depth-lifted skeleton drops straight into the person's own cloud, and both draw through one camera.

The **input** to `unproject` is Vision-normalized, with a lower-left origin. The **output** is meters in camera space. The y-flip between the two is handled for you.

<a name="ahead"></a>
## Where this fits

A cloud also reports its own measurements. `centroid` is the mean of its positions, or `nil` when the cloud is empty. `spreadRadius` is the root of the mean squared distance around the centroid. Those are the two numbers you need to frame a camera on the cloud. Ease an orbit target toward `centroid`, at a radius of a few times `spreadRadius`, and the whole cloud stays in view without hand-tuning. Ease rather than snap, because depth flickers a little from frame to frame.

This page covers the core types `RGBDFrame`/`CameraIntrinsics`/`DepthConfidence`, the `unproject`/`pointCloud` calls, and depth-lifted pose (`DetectedBody.lifted` to `LiftedPose`). If a depth source also reports a camera **pose**, three more pieces are available to you. `PointCloud.transformed(by:)` places a camera-space cloud into world space. `WorldCloud` fuses a sweep of pose-placed frames into one accumulated cloud. It corrects the tracker's drift as it goes, so a long sweep stays registered. `ScanGraph` covers the other half of that work. It recognizes a place that was already scanned and straightens the whole scan around it. All three are worked through in [Phone › World fusion](../3D/Phone.md#world-fusion).

From there, [depth compositing](../3D/DepthCompositing.md) puts 2D drawing *inside* a depth scene, so a mark occludes the depth and the depth occludes the mark. Drawing a frame's depth map into a layer also feeds [`.defocus`](../Drawing/Effects.md#combined), which gives depth of field over a live feed.

### See also

- [3D](../3D/3D.md) - the camera and point clouds the lifted geometry draws through
- [Depth compositing](../3D/DepthCompositing.md) - placing 2D drawing inside a depth scene, with occlusion
- [Record3D](../3D/Record3D.md) - the iPhone depth sources that produce RGBD frames
- [Phone](../3D/Phone.md) - Ollin's iOS capture app, another RGBD source, plus world fusion
- [Vision](../Vision/Vision.md) - `BodyTracker`, the 2D pose that this page lifts

### Example

- `Examples/3D/Depth/DepthLiftedPose` - a body skeleton lifted to true 3D from a tethered iPhone, drawn inside its own depth cloud
