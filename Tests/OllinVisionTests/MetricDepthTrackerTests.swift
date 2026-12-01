import CoreGraphics
import Foundation
import Testing
import Ollin
import OllinSamplePhotos
@testable import OllinVision

/// The failure paths, the crop geometry, and the resize are always-on; the
/// real-model tests run only where the metric depth package has been put in
/// `Models/DepthPro2/` by hand (it is never fetched, so CI never has it), and
/// refuse themselves elsewhere so a run reports what it skipped.
@Suite struct MetricDepthTrackerTests {

    static let folder = ModelTrackerTests.model("DepthPro2")
    static let modelURL = folder.appendingPathComponent("depthpro2-s_w4.mlpackage")
    static let estimatorURL = folder.appendingPathComponent(MetricDepthTracker.fieldOfViewModelName)
    static var modelIsPresent: Bool { ModelTrackerTests.isFetched(modelURL) }
    static var estimatorIsPresent: Bool { modelIsPresent && ModelTrackerTests.isFetched(estimatorURL) }

    /// A real photograph with distance in it (1600 by 1600, so the model reads
    /// its centered 16:9 band).
    static func street() -> CGImage { SamplePhoto.street.load().currentCGImage() }

    /// `image` drawn to cover a picture of another shape.
    static func resized(_ image: CGImage, width: Int, height: Int) -> CGImage {
        let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                bytesPerRow: width * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        let scale = max(Double(width) / Double(image.width), Double(height) / Double(image.height))
        let w = Double(image.width) * scale, h = Double(image.height) * scale
        context.interpolationQuality = .high
        context.draw(image, in: CGRect(x: (Double(width) - w) / 2, y: (Double(height) - h) / 2,
                                       width: w, height: h))
        return context.makeImage()!
    }

    static func size(_ image: CGImage) -> CGSize { CGSize(width: image.width, height: image.height) }

    // MARK: Always-on

    @Test func missingModelFileSurfacesInsteadOfFailingSilently() async {
        let tracker = MetricDepthTracker(modelAt: URL(fileURLWithPath: "/nowhere/NoSuchMeters.mlpackage"),
                                         fieldOfView: 1)
        let frame = DepthTrackerTests.frame(phase: 0.3)
        await tracker.analyze(frame, size: Self.size(frame))
        await tracker.ensureLoading().value
        #expect(!tracker.isAvailable)
        #expect(tracker.unavailableReason?.contains("NoSuchMeters") == true)
        #expect(!tracker.isLoaded)
        #expect(tracker.map == nil)
        #expect(tracker.frame == nil)
        let rect = Rectangle(x: 0, y: 0, width: 100, height: 100)
        #expect(tracker.meters(at: Vector2(50, 50), in: rect) == nil)
        #expect(tracker.value(at: Vector2(50, 50), in: rect) == 0)
    }

    /// Meters need a lens. A model with no stated field of view and no
    /// estimator beside it says so before it spends the load, and names both
    /// ways out.
    @Test func aModelWithNoLensSaysSo() async throws {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("ollin-metric-depth-\(UUID().uuidString)")
        let model = folder.appendingPathComponent("Depth.mlpackage")
        try FileManager.default.createDirectory(at: model, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }

        let tracker = MetricDepthTracker(modelAt: model)
        await tracker.ensureLoading().value
        #expect(!tracker.isAvailable)
        let reason = try #require(tracker.unavailableReason)
        #expect(reason.contains("fieldOfView:"))
        #expect(reason.contains(MetricDepthTracker.fieldOfViewModelName))
    }

    @Test func inputSizesAreReadFromFunctionNamesSmallestFirst() {
        let sizes = MetricDepthTracker.inputSizes(
            in: ["res_854x480", "res_640x360", "main", "res_x12", "res_1280x720", "res_0x10"])
        #expect(sizes.map(\.width) == [640, 854, 1280])
        #expect(sizes.first == .init(function: "res_640x360", width: 640, height: 360))
        #expect(MetricDepthTracker.inputSizes(in: ["main"]).isEmpty)
    }

    /// The model reads the source's centered crop at its own shape, never a
    /// squashed picture: a source of the same shape is read whole, a taller one
    /// loses bands above and below, a wider one loses its sides.
    @Test func theInputIsACenteredCropNeverASquash() {
        let same = MetricDepthTracker.InputGeometry(sourceWidth: 1280, sourceHeight: 720,
                                                    width: 640, height: 360)
        #expect(same.scale == 0.5)
        #expect(same.crop == CGRect(x: 0, y: 0, width: 1280, height: 720))
        #expect(same.normalizedCrop == CGRect(x: 0, y: 0, width: 1, height: 1))

        let taller = MetricDepthTracker.InputGeometry(sourceWidth: 640, sourceHeight: 480,
                                                      width: 640, height: 360)
        #expect(taller.scale == 1)
        #expect(taller.crop == CGRect(x: 0, y: 60, width: 640, height: 360))
        #expect(taller.normalizedCrop == CGRect(x: 0, y: 0.125, width: 1, height: 0.75))

        let wider = MetricDepthTracker.InputGeometry(sourceWidth: 2560, sourceHeight: 720,
                                                     width: 640, height: 360)
        #expect(wider.scale == 0.5)
        #expect(wider.crop == CGRect(x: 640, y: 0, width: 1280, height: 720))
    }

    /// Meters are the focal length over the picture's width and the model's
    /// inverse depth, all in the model's own pixels: a lens of 1,000 pixels on
    /// a 1280-wide source is 500 on the 640-wide input, so an inverse depth of
    /// 500/640 is one meter and half of that is two.
    @Test func metersComeFromTheFocalLengthOverTheWidth() {
        let geometry = MetricDepthTracker.InputGeometry(sourceWidth: 1280, sourceHeight: 720,
                                                        width: 640, height: 360)
        #expect(geometry.metersScale(focal: 1000) == 500.0 / 640)
        // A taller source keeps its focal length through the crop.
        let taller = MetricDepthTracker.InputGeometry(sourceWidth: 640, sourceHeight: 480,
                                                      width: 640, height: 360)
        #expect(taller.metersScale(focal: 600) == 600.0 / 640)
    }

    /// The model's input is the picture as it stands: red, green, and blue
    /// planes in that order, each row-major from the picture's top-left.
    @Test func theInputPlanesAreTheUprightPictureInRGB() throws {
        let width = 8, height = 4
        let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                bytesPerRow: width * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        // Red on the left half, blue on the right, and a green top row
        // (Core Graphics counts rows from the bottom).
        context.setFillColor(CGColor(srgbRed: 1, green: 0, blue: 0, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: 4, height: 4))
        context.setFillColor(CGColor(srgbRed: 0, green: 0, blue: 1, alpha: 1))
        context.fill(CGRect(x: 4, y: 0, width: 4, height: 4))
        context.setFillColor(CGColor(srgbRed: 0, green: 1, blue: 0, alpha: 1))
        context.fill(CGRect(x: 0, y: 3, width: 8, height: 1))
        let image = context.makeImage()!

        let array = try PlanarInput.array(from: image, placedIn: CGRect(x: 0, y: 0, width: 8, height: 4),
                                          width: width, height: height)
        #expect(array.shape == [1, 3, 4, 8])
        let values = PlanarInput.floats(from: array)
        func plane(_ channel: Int, row: Int, column: Int) -> Float {
            values[(channel * height + row) * width + column]
        }
        // The top row is green all the way across.
        #expect(plane(1, row: 0, column: 1) == 1 && plane(1, row: 0, column: 6) == 1)
        #expect(plane(0, row: 0, column: 1) == 0 && plane(2, row: 0, column: 6) == 0)
        // Below it: red on the left, blue on the right.
        #expect(plane(0, row: 2, column: 1) == 1 && plane(2, row: 2, column: 1) == 0)
        #expect(plane(2, row: 2, column: 6) == 1 && plane(0, row: 2, column: 6) == 0)
        #expect(plane(1, row: 3, column: 3) == 0)
    }

    /// The map keeps the source's shape, so it lines up when drawn into the
    /// frame's own rectangle: the model's plane in the middle, zero around it.
    @Test func theMapIsPaddedToTheSourcesShape() {
        let plane = [UInt8](repeating: 200, count: 8 * 4)
        let same = MetricDepthTracker.padded(plane, width: 8, height: 4, toSourceWidth: 16, sourceHeight: 8)
        #expect(same.width == 8 && same.height == 4 && same.bytes == plane)

        let taller = MetricDepthTracker.padded(plane, width: 8, height: 4, toSourceWidth: 8, sourceHeight: 8)
        #expect(taller.width == 8 && taller.height == 8)
        #expect(taller.bytes[0..<16].allSatisfy { $0 == 0 })
        #expect(taller.bytes[16..<48].allSatisfy { $0 == 200 })
        #expect(taller.bytes[48..<64].allSatisfy { $0 == 0 })

        let wider = MetricDepthTracker.padded(plane, width: 8, height: 4, toSourceWidth: 16, sourceHeight: 4)
        #expect(wider.width == 16 && wider.height == 4)
        for row in 0..<4 {
            #expect(wider.bytes[(row * 16)..<(row * 16 + 4)].allSatisfy { $0 == 0 })
            #expect(wider.bytes[(row * 16 + 4)..<(row * 16 + 12)].allSatisfy { $0 == 200 })
            #expect(wider.bytes[(row * 16 + 12)..<(row * 16 + 16)].allSatisfy { $0 == 0 })
        }
    }

    @Test func theLensSettlesOnTheLowerMiddleEstimate() {
        #expect(MetricDepthTracker.lowerMedian([]) == nil)
        #expect(MetricDepthTracker.lowerMedian([40]) == 40)
        #expect(MetricDepthTracker.lowerMedian([50, 30, 40]) == 40)
        #expect(MetricDepthTracker.lowerMedian([50, 30, 40, 60]) == 40)
    }

    @Test func aCoveredCameraIsNoEvidenceOfALens() {
        let black = CGContext(data: nil, width: 64, height: 36, bitsPerComponent: 8, bytesPerRow: 256,
                              space: CGColorSpace(name: CGColorSpace.sRGB)!,
                              bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        black.setFillColor(CGColor(gray: 0.01, alpha: 1))
        black.fill(CGRect(x: 0, y: 0, width: 64, height: 36))
        #expect(MetricDepthTracker.isBlack(black.makeImage()!))
        #expect(!MetricDepthTracker.isBlack(DepthTrackerTests.frame(phase: 0.3)))
    }

    /// The resize a field-of-view estimate is read through is a triangle
    /// filter as wide as the reduction: a smaller copy averages what it covers.
    /// Halving a row of 0, 255, 0, 255 weighs the three taps under each sample
    /// 0.75, 0.75, 0.25, which is 3/7 of white on the left and 4/7 on the
    /// right; skipping every other pixel would give all black or all white.
    @Test func theResizeAveragesWhatItCovers() {
        func row(_ values: [UInt8]) -> [UInt8] { values.flatMap { [$0, $0, $0, 255] } }
        let halved = TriangleResize.planar(row([0, 255, 0, 255]), width: 4, height: 1,
                                           toWidth: 2, height: 1)
        #expect(halved.count == 6)
        #expect(abs(halved[0] - 3.0 / 7) < 1e-5)
        #expect(abs(halved[1] - 4.0 / 7) < 1e-5)

        // The same size is the same picture, plane by plane.
        let pixels: [UInt8] = [10, 20, 30, 255, 40, 50, 60, 255, 70, 80, 90, 255, 100, 110, 120, 255]
        let same = TriangleResize.planar(pixels, width: 2, height: 2, toWidth: 2, height: 2)
        let expected: [Float] = [10, 40, 70, 100, 20, 50, 80, 110, 30, 60, 90, 120].map { $0 / 255 }
        for (value, want) in zip(same, expected) { #expect(abs(value - want) < 1e-6) }

        // A flat picture stays flat at any size, larger or smaller.
        let flat = [UInt8](repeating: 128, count: 6 * 4 * 4)
        for (w, h) in [(3, 2), (12, 8), (5, 7)] {
            let out = TriangleResize.planar(flat, width: 6, height: 4, toWidth: w, height: h)
            #expect(out.count == 3 * w * h)
            #expect(out.allSatisfy { abs($0 - 128.0 / 255) < 1e-5 })
        }
    }

    // MARK: Real model

    /// The plumbing end to end with a stated lens: the smallest input size is
    /// taken, a frame of color, meters, and intrinsics comes out, the meters
    /// under a point are the frame's own, the map keeps the source's shape, and
    /// a point outside the band the model read has no distance.
    @Test(.enabled(if: modelIsPresent)) func aPhotographReadsInMeters() async throws {
        let fieldOfView = 0.9
        let tracker = MetricDepthTracker(modelAt: Self.modelURL, fieldOfView: fieldOfView)
        await tracker.ensureLoading().value
        try #require(tracker.isLoaded, "\(tracker.unavailableReason ?? "not loaded")")

        let photo = Self.street()                       // 1600 by 1600
        _ = tracker.frame; _ = tracker.map              // arm both
        _ = tracker.valueNormalized(at: Vector2(0.5, 0.5))
        for _ in 0..<3 { await tracker.analyze(photo, size: Self.size(photo)) }
        #expect(tracker.analyzedFrames == 3)
        #expect(abs(try #require(tracker.fieldOfView) - fieldOfView) < 1e-9)

        let frame = try #require(tracker.frame)
        #expect(frame.depthWidth == 640 && frame.depthHeight == 360)
        #expect(frame.depth.count == 640 * 360)
        #expect(frame.color.width == 1600 && frame.color.height == 900)
        // The lens in the model's own pixels: the source's, scaled by 640/1600.
        let focal = 0.5 * 1600 / tan(fieldOfView / 2) * 0.4
        #expect(abs(frame.intrinsics.fx - focal) < 1e-6 && frame.intrinsics.fy == frame.intrinsics.fx)
        #expect(frame.intrinsics.cx == 320 && frame.intrinsics.cy == 180)

        // A street has distance in it: every reading is positive, and most of
        // the band is a real, finite distance of a plausible size.
        let finite = frame.depth.filter { $0.isFinite }
        #expect(frame.depth.allSatisfy { $0 > 0 })
        #expect(finite.count > frame.depth.count / 2)
        let sorted = finite.sorted()
        let median = sorted[sorted.count / 2]
        #expect(median > 0.5 && median < 200, "median \(median) m")

        // The meters under a point are the frame's own, through the crop: the
        // band's center is the photo's center.
        let center = try #require(tracker.metersNormalized(at: Vector2(0.5, 0.5)))
        #expect(abs(center - Double(frame.depth[180 * 640 + 320])) < 1e-4 * center)
        let rect = Rectangle(x: 100, y: 100, width: 800, height: 800)
        #expect(tracker.meters(at: Vector2(500, 500), in: rect) == center)
        // Off the center, where a flipped axis would show: a point a fifth of
        // the way up the band's left quarter is that pixel of the frame.
        let low = try #require(tracker.metersNormalized(at: Vector2(0.25, 0.5 - 0.5625 * 0.3)))
        #expect(abs(low - Double(frame.depth[288 * 640 + 160])) < 1e-4 * low)
        // And the picture is read upright. Right of center, the street runs
        // away downhill below the middle of the photo, well past the paper
        // banners strung across it above the middle; read upside down, the
        // two would trade places.
        let streetEnd = try #require(tracker.metersNormalized(at: Vector2(0.6, 0.35)))
        let banners = try #require(tracker.metersNormalized(at: Vector2(0.6, 0.65)))
        #expect(streetEnd > 1.3 * banners,
                "the far end of the street reads \(streetEnd) m and the banners \(banners) m")
        // The band is the middle 56% of the square photo's height.
        #expect(tracker.metersNormalized(at: Vector2(0.5, 0.95)) == nil)
        #expect(tracker.metersNormalized(at: Vector2(0.5, 0.05)) == nil)
        #expect(tracker.metersNormalized(at: Vector2(0.5, 0.7)) != nil)
        #expect(tracker.valueNormalized(at: Vector2(0.5, 0.95)) == 0)

        let map = try #require(tracker.map)
        #expect(map.width == 640 && map.height == 640)
        let range = try #require(tracker.range)
        #expect(range.lowerBound > 0 && range.upperBound >= range.lowerBound)

        tracker.reset()
        #expect(tracker.analyzedFrames == 0)
        await tracker.analyze(photo, size: Self.size(photo))
        #expect(tracker.analyzedFrames == 1)
        #expect(tracker.isAvailable)
    }

    /// Depth scales with the focal length, exactly: the same picture read
    /// through a lens stated twice as long is twice as far everywhere.
    @Test(.enabled(if: modelIsPresent)) func twiceTheFocalLengthIsTwiceTheDistance() async throws {
        let wide = 1.0
        let long = 2 * atan(tan(wide / 2) / 2)          // twice the focal length
        let photo = Self.resized(Self.street(), width: 640, height: 360)
        var readings: [[Float]] = []
        for fieldOfView in [wide, long] {
            let tracker = MetricDepthTracker(modelAt: Self.modelURL, fieldOfView: fieldOfView)
            await tracker.ensureLoading().value
            try #require(tracker.isLoaded, "\(tracker.unavailableReason ?? "not loaded")")
            _ = tracker.frame
            await tracker.analyze(photo, size: Self.size(photo))
            readings.append(try #require(tracker.frame).depth)
        }
        var worst = 0.0
        for (near, far) in zip(readings[0], readings[1]) where near.isFinite && far.isFinite {
            worst = max(worst, abs(Double(far) / Double(near) - 2))
        }
        #expect(worst < 1e-3, "the ratio strayed from 2 by \(worst)")
    }

    /// A still scene reads the same twice once the model has settled: the
    /// session state carries the frames before, and nothing else. Settling is
    /// the model's own: it keeps a window of four frames at each of its four
    /// stages that read across frames, so a session's first thirteen frames
    /// move by a percent or two each, and from then on a still scene is still.
    @Test(.enabled(if: modelIsPresent)) func aStillSceneReadsTheSameTwice() async throws {
        let tracker = MetricDepthTracker(modelAt: Self.modelURL, fieldOfView: 0.9)
        await tracker.ensureLoading().value
        try #require(tracker.isLoaded, "\(tracker.unavailableReason ?? "not loaded")")
        let photo = Self.resized(Self.street(), width: 640, height: 360)
        _ = tracker.frame
        func worstDifference(_ a: [Float], _ b: [Float]) -> Double {
            var worst = 0.0
            for (x, y) in zip(a, b) where x.isFinite && y.isFinite {
                worst = max(worst, abs(Double(x) - Double(y)) / Double(x))
            }
            return worst
        }
        await tracker.analyze(photo, size: Self.size(photo))
        let first = try #require(tracker.frame).depth
        await tracker.analyze(photo, size: Self.size(photo))
        let second = try #require(tracker.frame).depth
        // The second read has a frame behind it, so it is not the first.
        #expect(worstDifference(first, second) > 1e-3)

        for _ in 2..<13 { await tracker.analyze(photo, size: Self.size(photo)) }
        let settled = try #require(tracker.frame).depth
        await tracker.analyze(photo, size: Self.size(photo))
        let again = try #require(tracker.frame).depth
        let worst = worstDifference(settled, again)
        #expect(worst < 1e-4, "the same frame read differently twice once settled (worst \(worst))")

        // A new session starts over: its first read is the first read again.
        tracker.reset()
        await tracker.analyze(photo, size: Self.size(photo))
        let restarted = try #require(tracker.frame).depth
        #expect(worstDifference(first, restarted) < 1e-4)
    }

    /// A package carries several input sizes: a named one is the one run, and
    /// one it does not carry is refused with the widths it has.
    @Test(.enabled(if: modelIsPresent)) func anInputSizeIsNamedByItsWidth() async throws {
        let larger = MetricDepthTracker(modelAt: Self.modelURL, inputWidth: 854, fieldOfView: 0.9)
        await larger.ensureLoading().value
        try #require(larger.isLoaded, "\(larger.unavailableReason ?? "not loaded")")
        let photo = Self.resized(Self.street(), width: 854, height: 480)
        _ = larger.frame
        await larger.analyze(photo, size: Self.size(photo))
        let frame = try #require(larger.frame)
        #expect(frame.depthWidth == 854 && frame.depthHeight == 480)

        let absent = MetricDepthTracker(modelAt: Self.modelURL, inputWidth: 800, fieldOfView: 0.9)
        await absent.ensureLoading().value
        #expect(!absent.isAvailable && !absent.isLoaded)
        let reason = try #require(absent.unavailableReason)
        #expect(reason.contains("800") && reason.contains("640") && reason.contains("1280"))
    }

    /// With no stated lens the estimator reads it: there is an answer from the
    /// first frame, it holds once sixteen frames are in, a covered camera adds
    /// nothing to it, and a new session estimates it again.
    @Test(.enabled(if: estimatorIsPresent)) func theLensIsEstimatedAndThenHeld() async throws {
        let tracker = MetricDepthTracker(modelAt: Self.modelURL)
        await tracker.ensureLoading().value
        try #require(tracker.isLoaded, "\(tracker.unavailableReason ?? "not loaded")")
        #expect(tracker.fieldOfView == nil)

        // A covered camera: no lens yet, so nothing in meters and no frame read.
        let covered = CGContext(data: nil, width: 640, height: 360, bitsPerComponent: 8, bytesPerRow: 2560,
                                space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        covered.setFillColor(CGColor(gray: 0, alpha: 1))
        covered.fill(CGRect(x: 0, y: 0, width: 640, height: 360))
        let dark = covered.makeImage()!
        await tracker.analyze(dark, size: Self.size(dark))
        #expect(tracker.fieldOfView == nil && tracker.analyzedFrames == 0)

        // The alley was photographed through a wide lens.
        let alley = Self.resized(SamplePhoto.alley.load().currentCGImage(), width: 1280, height: 720)
        await tracker.analyze(alley, size: Self.size(alley))
        let first = try #require(tracker.fieldOfView)
        #expect(first > 0.4 && first < 1.2, "\(first) radians")
        #expect(tracker.metersNormalized(at: Vector2(0.5, 0.3)) != nil)

        for _ in 1..<MetricDepthTracker.fieldOfViewSamples {
            await tracker.analyze(alley, size: Self.size(alley))
        }
        let settled = try #require(tracker.fieldOfView)
        // The same picture sixteen times: the middle estimate is the first.
        #expect(abs(settled - first) < 1e-6)
        // Settled, it holds whatever arrives next: the street, shot through a
        // long lens that stacks the hillside up behind it.
        let street = Self.resized(Self.street(), width: 1280, height: 720)
        await tracker.analyze(street, size: Self.size(street))
        #expect(tracker.fieldOfView == settled)

        // A new session estimates again. The estimator was let go when the
        // lens settled; it comes back, and reads the long lens as far narrower.
        tracker.reset()
        #expect(tracker.fieldOfView == nil)
        await tracker.estimatorReady()
        await tracker.analyze(street, size: Self.size(street))
        let long = try #require(tracker.fieldOfView)
        #expect(long > 0.01 && long < settled / 3, "\(long) radians against \(settled)")
        #expect(tracker.isAvailable)
    }

    /// The lens can be stated while the sketch runs, which is how it is tuned
    /// against a tape measure: the next frame is read through it, twice the
    /// focal length is twice the distance, and `nil` hands it back to the
    /// estimator. A stated lens stays through `reset()`.
    @Test(.enabled(if: estimatorIsPresent)) func theLensCanBeStatedWhileRunning() async throws {
        let tracker = MetricDepthTracker(modelAt: Self.modelURL)
        await tracker.ensureLoading().value
        try #require(tracker.isLoaded, "\(tracker.unavailableReason ?? "not loaded")")
        let alley = Self.resized(SamplePhoto.alley.load().currentCGImage(), width: 1280, height: 720)
        let ground = Vector2(0.5, 0.1)                               // the paving, not the sky
        for _ in 0..<14 { await tracker.analyze(alley, size: Self.size(alley)) }   // settled

        let wide = 1.0
        tracker.fieldOfView = wide
        #expect(tracker.fieldOfView == wide)
        await tracker.analyze(alley, size: Self.size(alley))
        let near = try #require(tracker.metersNormalized(at: ground))
        try #require(near.isFinite, "the probe point has no distance")
        tracker.fieldOfView = 2 * atan(tan(wide / 2) / 2)            // twice the focal length
        await tracker.analyze(alley, size: Self.size(alley))
        let far = try #require(tracker.metersNormalized(at: ground))
        #expect(abs(far / near - 2) < 1e-3, "\(far) against \(near)")

        tracker.reset()
        #expect(tracker.fieldOfView != nil)                          // a stated lens stays

        tracker.fieldOfView = nil
        #expect(tracker.fieldOfView == nil)
        await tracker.estimatorReady()
        await tracker.analyze(alley, size: Self.size(alley))
        let estimated = try #require(tracker.fieldOfView)
        #expect(estimated > 0.4 && estimated < 1.2)
    }

    /// A tracker that stopped for want of a lens starts once one is stated.
    @Test(.enabled(if: modelIsPresent)) func statingALensStartsATrackerThatHadNone() async throws {
        let nowhere = URL(fileURLWithPath: "/nowhere/NoEstimator.mlpackage")
        let tracker = MetricDepthTracker(modelAt: Self.modelURL, fieldOfViewModelAt: nowhere)
        await tracker.ensureLoading().value
        #expect(!tracker.isAvailable && !tracker.isLoaded)

        tracker.fieldOfView = 0.9
        #expect(tracker.isAvailable)
        await tracker.ensureLoading().value
        try #require(tracker.isLoaded, "\(tracker.unavailableReason ?? "not loaded")")
        let photo = Self.resized(Self.street(), width: 640, height: 360)
        await tracker.analyze(photo, size: Self.size(photo))
        #expect(tracker.metersNormalized(at: Vector2(0.5, 0.3)) != nil)
    }
}
