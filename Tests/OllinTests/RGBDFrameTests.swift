import Ollin
import Testing

/// Pure-CPU checks on the core RGBD frame: the back-projection math, the
/// Vision-normalized → depth-grid y-flip, and the hole-robust depth sampling. No
/// Metal (the color image is CPU-authored), so these run everywhere including CI.
@Suite struct RGBDFrameTests {

    /// A frame with a constant `depth` everywhere and centered, square intrinsics,
    /// at `w × h`. The color is a plain white image (only its size matters here).
    private func constantFrame(depth d: Float, w: Int = 8, h: Int = 8,
                               f: Double = 10) -> RGBDFrame {
        RGBDFrame(color: Image(width: w, height: h, color: .white),
                  depth: Array(repeating: d, count: w * h), confidence: nil,
                  depthWidth: w, depthHeight: h,
                  intrinsics: CameraIntrinsics(fx: f, fy: f,
                                               cx: Double(w) / 2, cy: Double(h) / 2,
                                               width: w, height: h))
    }

    @Test func centerUnprojectsOntoTheAxis() {
        // The principal point at metric depth lands on the optical axis: x = y = 0,
        // z = −depth (camera looks down −z).
        let p = constantFrame(depth: 2).unproject(normalizedX: 0.5, y: 0.5)
        #expect(p != nil)
        #expect(abs(p!.x) < 1e-9)
        #expect(abs(p!.y) < 1e-9)
        #expect(abs(p!.z - -2) < 1e-9)
    }

    @Test func upperRightOfImageIsPositiveXAndY() {
        // A point high and to the right in the image (normalized lower-left, so y
        // up) back-projects to +x, +y in the camera's y-up frame.
        let p = constantFrame(depth: 2).unproject(normalizedX: 0.9, y: 0.9)!
        #expect(p.x > 0)
        #expect(p.y > 0)
        #expect(abs(p.z - -2) < 1e-9)
    }

    @Test func normalizedYFlipsToTheDepthRow() {
        // Vision-normalized y is lower-left (up), the depth grid is top-down. So a
        // point near the bottom (y≈0) must read the *last* depth row, and one near
        // the top (y≈1) the *first*. Give each row a distinct depth and sample with
        // no window to pin the mapping exactly.
        let w = 4, h = 4
        var depth = [Float](repeating: 0, count: w * h)
        for row in 0..<h { for col in 0..<w { depth[row * w + col] = Float(row) + 1 } }
        let frame = RGBDFrame(color: Image(width: w, height: h, color: .white),
                              depth: depth, confidence: nil, depthWidth: w, depthHeight: h,
                              intrinsics: CameraIntrinsics(fx: 4, fy: 4, cx: 2, cy: 2,
                                                           width: w, height: h))
        #expect(frame.depth(atNormalizedX: 0.5, y: 0.99, radius: 0) == 1)   // top row
        #expect(frame.depth(atNormalizedX: 0.5, y: 0.01, radius: 0) == 4)   // bottom row
    }

    @Test func aDepthHoleReturnsNil() {
        // All-zero depth is a hole everywhere: no valid sample, so no lift.
        let frame = constantFrame(depth: 0)
        #expect(frame.depth(atNormalizedX: 0.5, y: 0.5, radius: 0) == nil)
        #expect(frame.unproject(normalizedX: 0.5, y: 0.5, radius: 0) == nil)
    }

    @Test func theWindowMedianIgnoresHoles() {
        // The exact pixel is a hole but neighbors are valid: a radius-1 window finds
        // the median of the valid samples rather than failing.
        let w = 4, h = 4
        var depth = [Float](repeating: 3, count: w * h)
        depth[1 * w + 1] = 0                              // hole at (col 1, row 1)
        let frame = RGBDFrame(color: Image(width: w, height: h, color: .white),
                              depth: depth, confidence: nil, depthWidth: w, depthHeight: h,
                              intrinsics: CameraIntrinsics(fx: 4, fy: 4, cx: 2, cy: 2,
                                                           width: w, height: h))
        // Normalized point over (col 1, row 1): y is flipped, so row 1 of 4 ≈ y 0.6.
        #expect(frame.depth(atNormalizedX: 0.3, y: 0.6, radius: 0) == nil)  // the hole
        #expect(frame.depth(atNormalizedX: 0.3, y: 0.6, radius: 1) == 3)    // its valid neighbors
    }

    @Test func pointCloudKeepsOnlyValidSamples() {
        // Five positive depths in a 4×4 grid, the rest holes → five points.
        let w = 4, h = 4
        var depth = [Float](repeating: 0, count: w * h)
        for i in [0, 5, 6, 10, 15] { depth[i] = 1.5 }
        let frame = RGBDFrame(color: Image(width: w, height: h, color: .white),
                              depth: depth, confidence: nil, depthWidth: w, depthHeight: h,
                              intrinsics: CameraIntrinsics(fx: 4, fy: 4, cx: 2, cy: 2,
                                                           width: w, height: h))
        #expect(frame.pointCloud().count == 5)
    }

    /// A lifted sample stands on the line of sight through the middle of its own
    /// pixel, so drawn through the frame's own camera it lands back there. Lifted
    /// through the pixel's corner the whole cloud sits half a pixel off its picture.
    @Test func aLiftedSampleLandsInTheMiddleOfItsPixel() throws {
        let w = 8, h = 6
        let lens = CameraIntrinsics(fx: 9, fy: 9, cx: 3.4, cy: 3.2, width: w, height: h)
        for index in [0, 13, w * h - 1] {
            var depth = [Float](repeating: 0, count: w * h)
            depth[index] = 2
            let frame = RGBDFrame(color: Image(width: w, height: h, color: .white), depth: depth, confidence: nil,
                                  depthWidth: w, depthHeight: h, intrinsics: lens)
            let point = try #require(frame.pointCloud().points.first)
            let place = try #require(Camera3D.intrinsic(lens).canvasPoint(of: point.position, in: Vector2(8, 6)))
            let middle = Vector2(Double(index % w) + 0.5, Double(index / w) + 0.5)
            #expect(place.distance(to: middle) < 1e-6, "sample \(index) landed at \(place), not \(middle)")
        }
    }

    /// A point of the picture is lifted along its own line of sight, not its pixel's.
    @Test func aLiftedPointLandsWhereItWas() throws {
        let frame = constantFrame(depth: 2)
        let camera = Camera3D.intrinsic(frame.intrinsics)
        for point in [Vector2(0.5, 0.5), Vector2(0.31, 0.77), Vector2(0.9, 0.12)] {
            let lifted = try #require(frame.unproject(normalized: point))
            let place = try #require(camera.canvasPoint(of: lifted, in: Vector2(1, 1)))
            #expect(place.distance(to: Vector2(point.x, 1 - point.y)) < 1e-9)
        }
    }

    /// A surface fitted around a sample passes through the middle of it.
    @Test func aSurfaceIsFoundAtThePixelNamed() throws {
        let w = 24, h = 24
        let lens = CameraIntrinsics(fx: 24, fy: 24, cx: 12, cy: 12, width: w, height: h)
        // Two walls a meter apart, meeting at the map's middle column.
        let depth = (0..<(w * h)).map { $0 % w < 12 ? Float(1) : Float(2) }
        let frame = RGBDFrame(color: Image(width: w, height: h, color: .white), depth: depth, confidence: nil,
                              depthWidth: w, depthHeight: h, intrinsics: lens)
        let left = try #require(frame.surface(atColumn: 11.9, row: 12))
        #expect(abs(left.plane.distance(to: Vector3(0, 0, -1))) < 1e-6, "11.9 is in the last column of the near wall")
        let right = try #require(frame.surface(atColumn: 12.1, row: 12))
        #expect(abs(right.plane.distance(to: Vector3(0, 0, -2))) < 1e-6)
    }

    /// A surface fitted to a wall seen at a slant lies in the wall. Lifted through
    /// the corner of each pixel it would stand half a pixel over, which a slanted
    /// wall shows and one facing the camera does not.
    @Test func aSlantedSurfaceLiesInItsWall() throws {
        let w = 40, h = 40
        let lens = CameraIntrinsics(fx: 40, fy: 40, cx: 20, cy: 20, width: w, height: h)
        for n in [Vector3(sin(0.7), 0, cos(0.7)), Vector3(0, sin(0.7), cos(0.7)), Vector3(0.4, -0.5, 0.77).normalized] {
            // The wall p·n = d, met by the ray through the middle of each pixel.
            let d = -2.0
            let depth = (0..<(w * h)).map { index -> Float in
                let x = (Double(index % w) + 0.5 - lens.cx) / lens.fx, y = (lens.cy - Double(index / w) - 0.5) / lens.fy
                return Float(d / (x * n.x + y * n.y - n.z))
            }
            let frame = RGBDFrame(color: Image(width: w, height: h, color: .white), depth: depth, confidence: nil,
                                  depthWidth: w, depthHeight: h, intrinsics: lens)
            let found = try #require(frame.surface(atColumn: 20, row: 20))
            #expect(abs(found.plane.distance(to: n * d)) < 1e-4, "facing \(n), off by \(found.plane.distance(to: n * d))")
        }
    }
}
