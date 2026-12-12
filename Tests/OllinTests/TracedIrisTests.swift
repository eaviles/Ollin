import CoreGraphics
import Foundation
import Ollin
import Testing

/// The traced lens against the canvas blur, on the shape a bladed iris gives an
/// out-of-focus light. One sketch is rendered both ways: a small light on the view
/// axis, off the plane of focus, through three blades. The two lenses describe one
/// camera, so the light opens into the same triangle in both: the same size, and
/// pointing the same way. Three blades are the count that tells the most, since a
/// triangle is the least round and has no half-turn symmetry to hide a wrong turn.
@Suite
@MainActor
struct TracedIrisTests {

    /// Behind the focus, a triangle of the round opening's area points a corner at the
    /// picture's right: it reaches 1.555 of the round radius that way and 0.778 to the
    /// left.
    @Test(.enabled(if: Snapshot.hasRaytracing))
    func aLightBehindTheFocusOpensIntoTheSameTriangleTracedAsDrawn() throws {
        let drawn = try IrisShape(drawn: IrisProbe.make(lightDistance: 12))
        let traced = try IrisShape(traced: IrisProbe.make(lightDistance: 12))
        // The drawn picture is what the traced one is held to, so read it first.
        #expect(Double(drawn.right) > Double(drawn.left) * 1.3,
                "the canvas lens reaches \(drawn.right) to the right and \(drawn.left) to the left")
        expectOneShape(drawn, traced)
    }

    /// In front of the focus the picture of the opening is turned half around, in both.
    @Test(.enabled(if: Snapshot.hasRaytracing))
    func aLightInFrontOfTheFocusOpensIntoTheSameTriangleTracedAsDrawn() throws {
        let drawn = try IrisShape(drawn: IrisProbe.make(lightDistance: 4))
        let traced = try IrisShape(traced: IrisProbe.make(lightDistance: 4))
        #expect(Double(drawn.left) > Double(drawn.right) * 1.3,
                "the canvas lens reaches \(drawn.left) to the left and \(drawn.right) to the right")
        expectOneShape(drawn, traced)
    }

    /// The opening turns with the picture. With the camera rolled, what points at the
    /// picture's right is no longer what points at the world's, and the triangle still
    /// points a corner at the picture's right in both.
    @Test(.enabled(if: Snapshot.hasRaytracing))
    func aRolledCameraTurnsTheTriangleWithThePicture() throws {
        let drawn = try IrisShape(drawn: IrisProbe.make(lightDistance: 12, roll: 0.7))
        let traced = try IrisShape(traced: IrisProbe.make(lightDistance: 12, roll: 0.7))
        #expect(Double(drawn.right) > Double(drawn.left) * 1.3,
                "the canvas lens reaches \(drawn.right) to the right and \(drawn.left) to the left")
        expectOneShape(drawn, traced)
    }

    private func expectOneShape(_ drawn: IrisShape, _ traced: IrisShape) {
        #expect(traced.area > 300, "the traced light covers \(traced.area) pixels")
        #expect(abs(traced.right - drawn.right) <= 5 && abs(traced.left - drawn.left) <= 5,
                "traced reaches \(traced.left) left and \(traced.right) right, drawn \(drawn.left) and \(drawn.right)")
        let ratio = Double(traced.area) / Double(max(drawn.area, 1))
        #expect(ratio > 0.85 && ratio < 1.15,
                "the traced light covers \(traced.area) pixels, the drawn one \(drawn.area)")
        let overlap = traced.overlap(with: drawn)
        #expect(overlap >= 0.9, "the two lights share \(overlap) of the pixels either one covers")
    }
}

/// Where a blurred light is at least half as bright as its own middle. Not private:
/// the spray's own bladed light is read through it too (`LineSprayLensTests`).
struct IrisShape {
    let width: Int
    let lit: [Bool]
    /// How far the light reaches along the row through the middle of the picture.
    let left: Int, right: Int
    var area: Int { lit.reduce(0) { $0 + ($1 ? 1 : 0) } }

    @MainActor
    init(drawn sketch: Sketch) throws {
        try self.init(OllinApp.image(of: sketch, frame: 1))
    }

    @MainActor
    init(traced sketch: Sketch) throws {
        OllinApp.pathTracedExport = PathTracing(samplesPerPixel: 384, denoises: false)
        defer { OllinApp.pathTracedExport = nil }
        try self.init(OllinApp.image(of: sketch, frame: 1))
    }

    init(_ image: CGImage) {
        let w = image.width, h = image.height
        let bytes = pixels(of: image)
        // Linear light, then a mean over 7 by 7: a traced pixel holds the handful of
        // its samples that found the light, and the mean is what the shape is read from.
        var light = [Double](repeating: 0, count: w * h)
        for i in 0 ..< w * h {
            let v = Double(bytes[i * 4 + 1]) / 255
            light[i] = v <= 0.04045 ? v / 12.92 : pow((v + 0.055) / 1.055, 2.4)
        }
        var smooth = [Double](repeating: 0, count: w * h)
        for y in 3 ..< h - 3 {
            for x in 3 ..< w - 3 {
                var sum = 0.0
                for dy in -3 ... 3 { for dx in -3 ... 3 { sum += light[(y + dy) * w + x + dx] } }
                smooth[y * w + x] = sum / 49
            }
        }
        let cx = w / 2, cy = h / 2
        let level = smooth[cy * w + cx]
        let lit = smooth.map { $0 > level * 0.5 }
        var left = 0, right = 0
        for d in 0 ..< cx {
            if (-2 ... 2).contains(where: { lit[(cy + $0) * w + cx + d] }) { right = d }
            if (-2 ... 2).contains(where: { lit[(cy + $0) * w + cx - d] }) { left = d }
        }
        width = w; self.lit = lit; self.left = left; self.right = right
    }

    /// The pixels both cover, over the pixels either covers.
    func overlap(with other: IrisShape) -> Double {
        var both = 0, either = 0
        for i in lit.indices {
            if lit[i] && other.lit[i] { both += 1 }
            if lit[i] || other.lit[i] { either += 1 }
        }
        return Double(both) / Double(max(either, 1))
    }
}

/// One small glowing ball on the view axis in a black scene, 256 pixels square. The
/// eye is 6 from the plane of focus and the opening's radius is 1.2, so at 12 from the
/// eye and at 4 the round blur would be 31 pixels in radius (the focal length is 309
/// pixels, and the spread is `1.2 * |1 - 6 / d| * 309 / 6`).
final class IrisProbe: Sketch {
    var lightDistance = 12.0
    /// How far the camera is turned about its own view axis, in radians.
    var roll = 0.0

    static func make(lightDistance: Double, roll: Double = 0) -> IrisProbe {
        let probe = IrisProbe()
        probe.lightDistance = lightDistance
        probe.roll = roll
        return probe
    }

    override var canvasSize: CanvasSize { .square(256) }
    override func draw() {
        background(.black)
        var cam = Camera3D.perspective(eye: Vector3(0, 0, 6), target: .zero,
                                       fieldOfView: .pi / 4, near: 1, far: 30)
        cam.up = Vector3(sin(roll), cos(roll), 0)
        cam.aperture = 1.2
        cam.focusDistance = 6
        cam.apertureBlades = 3
        camera(cam)
        depthOfField(maxBlur: 64)
        let focal = 128 / tan(Double.pi / 8)
        fill(.white)
        withState {
            translate(0, 0, 6 - lightDistance)
            // Six pixels in radius, and bright enough that the blurred light reads
            // well under white: what it spreads over is about thirty times its own area.
            drawMesh(Mesh.sphere(radius: 6 * lightDistance / focal).glowing(8))
        }
    }
}
